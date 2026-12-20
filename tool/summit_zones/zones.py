"""Summit activation-zone extraction from a DEM grid (numpy/scipy + OGR).

The zone of a vertical-zone reference (SOTA/GMA/HEMA: "within N m vertically
of the summit") is estimated as the connected region (4-connectivity) of DEM
cells with elevation >= summit - N that contains the summit. The DEM summit is
the highest cell within `search_m` of the listed point (listed coordinates are
often a few tens of metres off). The region is searched in a growing window,
capped at `cap_m` from the summit; a region still touching the window then is
flagged `capped` and cut at the window.

The boundary is traced on a 3x bilinearly resampled grid (so the outline is
not a 30 m staircase), polygonised with GDAL, simplified in local metres
(GEOS SimplifyPreserveTopology) and quantised to integer units of 1/scale
degree. Everything is deterministic for the same input.
"""

import math

import numpy as np
from scipy import ndimage

M_PER_DEG_LAT = 110574.0
M_PER_DEG_LON_EQ = 111320.0
ADAPT_TOL = 0.03    # tolerance grows to 3 % of the zone's size (sqrt of area) …
ADAPT_HOLE = 0.002  # … and holes under 0.2 % of the zone's area are dropped
FINE = 3  # resampling factor for the outline (odd: summit cell centre maps to a fine centre)


class Grid:
    """A DEM window: `elev` (float32, NaN = no data) with a north-up geotransform.

    Pixel (r, c) covers lon [x0 + c*dx, x0 + (c+1)*dx), lat (y0 + (r+1)*dy, y0 + r*dy]
    with dy < 0 (GDAL convention).
    """

    def __init__(self, elev, x0, dx, y0, dy):
        self.elev = elev
        self.x0, self.dx, self.y0, self.dy = x0, dx, y0, dy

    def rc(self, lat, lon):
        return int(math.floor((lat - self.y0) / self.dy)), int(math.floor((lon - self.x0) / self.dx))

    def px_m(self, lat):
        return abs(self.dy) * M_PER_DEG_LAT, abs(self.dx) * M_PER_DEG_LON_EQ * math.cos(math.radians(lat))


def find_summit(grid, lat, lon, search_m):
    """Highest cell within search_m of (lat, lon) → (r, c, z, at_edge) or None (no data)."""
    h, w = grid.elev.shape
    r0, c0 = grid.rc(lat, lon)
    my, mx = grid.px_m(lat)
    ry, rx = int(math.ceil(search_m / my)), int(math.ceil(search_m / mx))
    ra, rb = max(0, r0 - ry), min(h, r0 + ry + 1)
    ca, cb = max(0, c0 - rx), min(w, c0 + rx + 1)
    if ra >= rb or ca >= cb:
        return None
    sub = grid.elev[ra:rb, ca:cb]
    rr, cc = np.mgrid[ra:rb, ca:cb]
    dist = np.hypot((rr - r0) * my, (cc - c0) * mx)
    inside = (dist <= search_m) & np.isfinite(sub)
    if not inside.any():
        return None
    vals = np.where(inside, sub, -np.inf)
    k = int(np.argmax(vals))  # first maximum in row-major order: deterministic
    r, c = divmod(k, sub.shape[1])
    at_edge = bool(dist[r, c] > search_m - max(my, mx))
    return ra + r, ca + c, float(sub[r, c]), at_edge


def zone_mask(grid, r, c, z, zone_m, cap_m, lat, start_m=600.0):
    """Connected cells >= z - zone_m around (r, c).

    Returns (mask, ra, ca, capped): a boolean array whose [0, 0] is grid cell
    (ra, ca). `capped` is True when the region reaches the cap (or the edge of
    the grid) and was cut there.
    """
    h, w = grid.elev.shape
    level = z - zone_m
    my, mx = grid.px_m(lat)
    half = min(start_m, cap_m)
    while True:
        hy, hx = int(math.ceil(half / my)), int(math.ceil(half / mx))
        ra, rb = max(0, r - hy), min(h, r + hy + 1)
        ca, cb = max(0, c - hx), min(w, c + hx + 1)
        win = grid.elev[ra:rb, ca:cb]
        above = np.isfinite(win) & (win >= level)
        lab, _ = ndimage.label(above)
        comp = lab == lab[r - ra, c - ca]
        touches = bool(comp[0, :].any() or comp[-1, :].any() or comp[:, 0].any() or comp[:, -1].any())
        if not touches:
            return comp, ra, ca, False
        at_grid_edge = ra == 0 or ca == 0 or rb == h or cb == w
        if half >= cap_m or at_grid_edge:
            return comp, ra, ca, True
        half = min(half * 2, cap_m)


def fine_mask(grid, comp, ra, ca, r, c, level):
    """Resample the component's neighbourhood 3x (bilinear) and re-select it.

    Cells of other components are clamped just below `level` first so they can
    not join through the interpolation. Returns (fine, fy0, fx0) where fine[0, 0]
    starts at native edge coordinate (fy0, fx0) (row/col, cell edges at integers).
    """
    rows = np.where(comp.any(axis=1))[0]
    cols = np.where(comp.any(axis=0))[0]
    h, w = comp.shape
    a, b = max(0, rows[0] - 1), min(h, rows[-1] + 2)
    cl, cr = max(0, cols[0] - 1), min(w, cols[-1] + 2)
    win = grid.elev[ra + a:ra + b, ca + cl:ca + cr].astype(np.float64)
    sub = comp[a:b, cl:cr]
    win = np.where(np.isfinite(win), win, level - 1000.0)
    field = np.where(sub, win, np.minimum(win, level - 0.01))
    H, W = field.shape
    k = (np.arange(H * FINE) + 0.5) / FINE - 0.5
    j = (np.arange(W * FINE) + 0.5) / FINE - 0.5
    kk, jj = np.meshgrid(k, j, indexing='ij')
    fine = ndimage.map_coordinates(field, [kk, jj], order=1, mode='nearest')
    above = fine >= level
    lab, _ = ndimage.label(above)
    sr = (r - ra - a) * FINE + FINE // 2
    sc = (c - ca - cl) * FINE + FINE // 2
    out = lab == lab[sr, sc]
    return out, ra + a, ca + cl


def polygonize(mask, x0, dx, y0, dy):
    """Boolean mask → list of rings [[(lon, lat), ...] closed] (outer first) via GDAL."""
    from osgeo import gdal, ogr
    gdal.UseExceptions()
    h, w = mask.shape
    ds = gdal.GetDriverByName('MEM').Create('', w, h, 1, gdal.GDT_Byte)
    ds.SetGeoTransform((x0, dx, 0.0, y0, 0.0, dy))
    band = ds.GetRasterBand(1)
    band.WriteArray(mask.astype(np.uint8))
    vds = ogr.GetDriverByName('Memory').CreateDataSource('')
    lyr = vds.CreateLayer('z', geom_type=ogr.wkbPolygon)
    lyr.CreateField(ogr.FieldDefn('v', ogr.OFTInteger))
    gdal.Polygonize(band, band, lyr, 0, [], callback=None)
    best = None
    for f in lyr:
        g = f.GetGeometryRef()
        a = g.GetArea()
        if best is None or a > best[0]:
            best = (a, g.Clone())
    if best is None:
        return []
    g = best[1]
    return [g.GetGeometryRef(i).GetPoints() for i in range(g.GetGeometryCount())]


def _ring_area(pts):
    s = 0.0
    for i in range(len(pts)):
        x1, y1 = pts[i]
        x2, y2 = pts[(i + 1) % len(pts)]
        s += x1 * y2 - x2 * y1
    return s / 2.0


def simplify_quantise(rings, slat, slon, tol_m, min_hole_m2, scale):
    """Rings in lon/lat → simplified, quantised rings [[(lat_u, lon_u), ...]] (open).

    Outer ring CCW, holes CW (in lon=x, lat=y), each starting at its smallest
    (lat, lon) point. Holes smaller than min_hole_m2 are dropped.
    """
    from osgeo import ogr
    kx = M_PER_DEG_LON_EQ * math.cos(math.radians(slat))
    ky = M_PER_DEG_LAT

    def to_m(ring):
        return [((p[0] - slon) * kx, (p[1] - slat) * ky) for p in ring]

    poly = ogr.Geometry(ogr.wkbPolygon)
    for ring in rings:
        lr = ogr.Geometry(ogr.wkbLinearRing)
        for x, y in to_m(ring):
            lr.AddPoint_2D(x, y)
        lr.CloseRings()
        poly.AddGeometry(lr)
    # Large zones (low hills, plateaus) are drawn at low zoom: a coarser outline
    # (up to 4x the tolerance) and only holes that matter keep them small.
    outer_m2 = abs(_ring_area(to_m(rings[0])))
    tol_m = min(max(tol_m, ADAPT_TOL * math.sqrt(outer_m2)), 4 * tol_m)
    min_hole_m2 = max(min_hole_m2, ADAPT_HOLE * outer_m2)
    simp = poly.SimplifyPreserveTopology(tol_m)
    if simp is None or simp.IsEmpty():
        simp = poly
    if simp.GetGeometryType() != ogr.wkbPolygon:  # MultiPolygon: keep the largest
        parts = [simp.GetGeometryRef(i) for i in range(simp.GetGeometryCount())]
        simp = max(parts, key=lambda p: p.GetArea())
    out = []
    for i in range(simp.GetGeometryCount()):
        pts = [(x, y) for x, y in (p[:2] for p in simp.GetGeometryRef(i).GetPoints())]
        if len(pts) > 1 and pts[0] == pts[-1]:
            pts = pts[:-1]
        area = _ring_area(pts)
        if i > 0 and abs(area) < min_hole_m2:
            continue
        q = []
        for x, y in pts:
            lat = slat + y / ky
            lon = slon + x / kx
            p = (math.floor(lat * scale + 0.5), math.floor(lon * scale + 0.5))
            if not q or q[-1] != p:
                q.append(p)
        while len(q) > 1 and q[0] == q[-1]:
            q.pop()
        if len(q) < 3:
            if i == 0:
                return None
            continue
        # orientation in (x=lon, y=lat)
        a = _ring_area([(p[1], p[0]) for p in q])
        if a == 0:
            if i == 0:
                return None
            continue
        want_ccw = i == 0
        if (a > 0) != want_ccw:
            q.reverse()
        m = min(range(len(q)), key=lambda t: q[t])
        out.append(q[m:] + q[:m])
    return out or None


def extract(grid, lat, lon, zone_m, *, search_m=150.0, cap_m=3000.0, tol_m=12.0,
            min_hole_m2=2000.0, scale=100000):
    """Full pipeline for one reference. Returns a result dict or {'error': ...}."""
    s = find_summit(grid, lat, lon, search_m)
    if s is None:
        return {'error': 'nodata'}
    r, c, z, at_edge = s
    comp, ra, ca, capped = zone_mask(grid, r, c, z, zone_m, cap_m, lat)
    level = z - zone_m
    fine, fr, fc = fine_mask(grid, comp, ra, ca, r, c, level)
    fdx, fdy = grid.dx / FINE, grid.dy / FINE
    x0 = grid.x0 + fc * grid.dx
    y0 = grid.y0 + fr * grid.dy
    rings = polygonize(fine, x0, fdx, y0, fdy)
    slat = grid.y0 + (r + 0.5) * grid.dy
    slon = grid.x0 + (c + 0.5) * grid.dx
    q = simplify_quantise(rings, slat, slon, tol_m, min_hole_m2, scale) if rings else None
    s_lat_u = math.floor(slat * scale + 0.5)
    s_lon_u = math.floor(slon * scale + 0.5)
    if q is None:  # degenerate (single sharp cell): a box of one native cell
        hy, hx = abs(grid.dy) / 2 * scale, grid.dx / 2 * scale
        q = [[(math.floor(s_lat_u - hy), math.floor(s_lon_u - hx)),
              (math.floor(s_lat_u - hy), math.floor(s_lon_u + hx)),
              (math.floor(s_lat_u + hy), math.floor(s_lon_u + hx)),
              (math.floor(s_lat_u + hy), math.floor(s_lon_u - hx))]]
    flags = (1 if capped else 0) | (2 if at_edge else 0)
    return {'flags': flags, 'demAlt': int(math.floor(z + 0.5)), 'sLat': s_lat_u, 'sLon': s_lon_u,
            'rings': [[list(p) for p in ring] for ring in q]}
