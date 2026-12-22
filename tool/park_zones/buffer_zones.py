#!/usr/bin/env python3
"""Lake bands for tool/park_zones/build_park_zones.dart: grows each water body
by its zone width (water ∪ band within N m of the shore) with GEOS via
GDAL/OGR, in a local azimuthal-equidistant projection (metres).

Input / output: JSON lines. In:  {"i": 0, "m": 200, "p": [[outer, hole, …], …]}
Out: {"i": 0, "p": [[outer, hole, …], …]}; rings are flat [lat, lon, lat, lon, …],
open or closed. Islands farther than m from the shore stay holes.

Usage: python3 buffer_zones.py IN.jsonl OUT.jsonl   (deterministic)
"""
import json
import sys

from osgeo import ogr, osr

ogr.UseExceptions()
osr.UseExceptions()

WGS84 = osr.SpatialReference()
WGS84.ImportFromEPSG(4326)
WGS84.SetAxisMappingStrategy(osr.OAMS_TRADITIONAL_GIS_ORDER)


def ring_of(flat):
    r = ogr.Geometry(ogr.wkbLinearRing)
    for k in range(0, len(flat) - 1, 2):
        r.AddPoint_2D(flat[k + 1], flat[k])
    if len(flat) >= 2:
        r.AddPoint_2D(flat[1], flat[0])  # close (a repeated point is harmless)
    return r


def flat_of(ring):
    out = []
    pts = ring.GetPoints() or []
    if len(pts) > 1 and pts[0] == pts[-1]:
        pts = pts[:-1]
    for x, y in pts:
        out.append(round(y, 7))
        out.append(round(x, 7))
    return out


def grow(polys, meters):
    mp = ogr.Geometry(ogr.wkbMultiPolygon)
    lats, lons = [], []
    for p in polys:
        poly = ogr.Geometry(ogr.wkbPolygon)
        for flat in p:
            if len(flat) >= 6:
                poly.AddGeometry(ring_of(flat))
                lats += flat[0::2]
                lons += flat[1::2]
        if poly.GetGeometryCount():
            mp.AddGeometry(poly)
    if not lats:
        return []
    lat0 = (min(lats) + max(lats)) / 2
    lon0 = (min(lons) + max(lons)) / 2
    local = osr.SpatialReference()
    local.ImportFromProj4(f'+proj=aeqd +lat_0={lat0:.6f} +lon_0={lon0:.6f} +datum=WGS84 +units=m +no_defs')
    local.SetAxisMappingStrategy(osr.OAMS_TRADITIONAL_GIS_ORDER)
    mp.AssignSpatialReference(WGS84)
    mp.TransformTo(local)
    if not mp.IsValid():
        mp = mp.MakeValid()
    g = mp.Buffer(meters, 8)
    g.TransformTo(WGS84)
    out = []
    parts = [g] if g.GetGeometryType() in (ogr.wkbPolygon, ogr.wkbPolygon25D) else [
        g.GetGeometryRef(k) for k in range(g.GetGeometryCount())]
    for poly in parts:
        if poly is None or poly.GetGeometryType() not in (ogr.wkbPolygon, ogr.wkbPolygon25D):
            continue
        rings = [flat_of(poly.GetGeometryRef(k)) for k in range(poly.GetGeometryCount())]
        rings = [r for r in rings if len(r) >= 6]
        if rings:
            out.append(rings)
    return out


def main(src, dst):
    with open(src, encoding='utf-8') as fi, open(dst + '.tmp', 'w', encoding='utf-8') as fo:
        for line in fi:
            if not line.strip():
                continue
            j = json.loads(line)
            fo.write(json.dumps({'i': j['i'], 'p': grow(j['p'], float(j['m']))}, separators=(',', ':')) + '\n')
    import os
    os.replace(dst + '.tmp', dst)


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('usage: buffer_zones.py IN.jsonl OUT.jsonl')
    main(sys.argv[1], sys.argv[2])
