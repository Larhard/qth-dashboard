#!/usr/bin/env python3
"""Offline-map region builder — runs INSIDE the qth-offline-maps Docker image.

Called by scripts/offline_maps/make_region.(ps1|sh); see docs/offline-maps.md.

Pipeline (every step is cached and skipped when its output is up to date):
  1. download  Geofabrik OSM extracts (.osm.pbf, md5-verified) and Copernicus
               GLO-30 DEM tiles (AWS open data) into the cache dir
  2. clip      osmium extract (per bbox, buffered) + tags-filter + merge
  3. vectors   ogr2ogr → osm.gpkg in EPSG:3857 (custom osmconf.ini)
               [+ OSM water polygons for the sea, if the region has "sea": true]
  4. terrain   gdalwarp DEM → 3857, gdaldem hillshade, gdal_contour
  5. style     PyQGIS builds the topographic project (style.py) → project.qgz
  6. render    N parallel workers run native:tilesxyzmbtiles, one zoom x metatile-aligned strip per job
  7. package   merge strips into one MBTiles, write metadata, VACUUM, report

Mounts expected: /repo (project root, read-only is fine except --out) and
/cache (download + work cache).
"""

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import json
import math
import os
import shutil
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
GEOFABRIK = 'https://download.geofabrik.de/{path}-latest.osm.pbf'
COP_DEM = ('https://copernicus-dem-30m.s3.amazonaws.com/'
           'Copernicus_DSM_COG_10_{lat}_00_{lon}_00_DEM/Copernicus_DSM_COG_10_{lat}_00_{lon}_00_DEM.tif')
WATER_POLYGONS = 'https://osmdata.openstreetmap.de/download/water-polygons-split-3857.zip'
USER_AGENT = 'qth-dashboard-offline-maps/1 (map tile renderer; open data)'
EARTH_HALF = 20037508.342789244
TERRAIN_VERSION = 2  # bump when the terrain processing changes (invalidates the cache)
CLIP_VERSION = 2     # bump when the OSM clip/merge changes (v2: dedupe object versions)

# OSM objects the style uses (osmium tags-filter expressions). Everything else
# is dropped before the slow GDAL conversion.
TAG_FILTERS = [
    'nwr/natural', 'nwr/landuse', 'nwr/waterway', 'nwr/water', 'nwr/wetland',
    'w/highway', 'nwr/place', 'nwr/building', 'w/railway', 'w/aerialway',
    'r/route=hiking,foot', 'r/type=boundary', 'nwr/boundary=administrative,national_park,protected_area',
    'nwr/leisure=nature_reserve,park,marina', 'n/tourism=alpine_hut,wilderness_hut',
    'nwr/amenity=shelter', 'nwr/man_made=lighthouse,pier,breakwater,groyne,tower',
    'n/mountain_pass',
]


def log(msg):
    print(f'[{dt.datetime.now().strftime("%H:%M:%S")}] {msg}', flush=True)


def run(cmd, **kw):
    log('  $ ' + ' '.join(cmd))
    subprocess.run(cmd, check=True, **kw)


def up_to_date(out, *inputs):
    """out exists and is newer than every existing input."""
    if not os.path.exists(out):
        return False
    t = os.path.getmtime(out)
    return all(not os.path.exists(i) or os.path.getmtime(i) <= t for i in inputs)


# ── downloads ────────────────────────────────────────────────────────────────

def download(url, dest, refresh=False, optional=False):
    """Resumable download to dest. Returns False for an optional 404."""
    if os.path.exists(dest) and not refresh:
        return True
    if os.path.exists(dest + '.missing') and not refresh:
        return False
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    part = dest + '.part'
    for attempt in range(5):
        have = os.path.getsize(part) if os.path.exists(part) else 0
        req = urllib.request.Request(url, headers={'User-Agent': USER_AGENT})
        if have:
            req.add_header('Range', f'bytes={have}-')
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                if have and r.status != 206:
                    have = 0  # server ignored Range → start over
                total = int(r.headers.get('Content-Length') or 0) + have
                log(f'  downloading {url} ({total / 1e6:.0f} MB, have {have / 1e6:.0f} MB)')
                with open(part, 'ab' if have else 'wb') as f:
                    last = time.time()
                    while True:
                        chunk = r.read(1 << 20)
                        if not chunk:
                            break
                        f.write(chunk)
                        have += len(chunk)
                        if time.time() - last > 15:
                            log(f'    {have / 1e6:.0f}/{total / 1e6:.0f} MB')
                            last = time.time()
            os.replace(part, dest)
            return True
        except urllib.error.HTTPError as e:
            if e.code == 404 and optional:
                open(dest + '.missing', 'w').close()
                return False
            if e.code == 416:  # range past the end: the part is complete
                os.replace(part, dest)
                return True
            log(f'  HTTP {e.code} for {url} (attempt {attempt + 1})')
        except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
            log(f'  network error {e} (attempt {attempt + 1})')
        time.sleep(5 * (attempt + 1))
    raise SystemExit(f'download failed: {url}')


def md5_of(path):
    h = hashlib.md5()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 22), b''):
            h.update(chunk)
    return h.hexdigest()


def fetch_extract(path, cache, refresh):
    url = GEOFABRIK.format(path=path)
    dest = os.path.join(cache, 'osm', path.replace('/', '_') + '-latest.osm.pbf')
    fresh = refresh or not os.path.exists(dest)
    download(url, dest, refresh=refresh)
    if fresh:  # verify against Geofabrik's published md5
        md5_file = dest + '.md5'
        download(url + '.md5', md5_file, refresh=True)
        want = open(md5_file).read().split()[0]
        got = md5_of(dest)
        if want != got:
            os.remove(dest)
            raise SystemExit(f'md5 mismatch for {path}: {got} != {want} (deleted; re-run)')
        log(f'  {os.path.basename(dest)} md5 OK')
    return dest


def dem_tile_names(bbox):
    w, s, e, n = bbox
    for lat in range(math.floor(s), math.ceil(n)):
        for lon in range(math.floor(w), math.ceil(e)):
            la = f'N{lat:02d}' if lat >= 0 else f'S{-lat:02d}'
            lo = f'E{lon:03d}' if lon >= 0 else f'W{-lon:03d}'
            yield la, lo


def fetch_dem(bboxes, cache, refresh):
    files = []
    for la, lo in sorted({t for b in bboxes for t in dem_tile_names(b)}):
        dest = os.path.join(cache, 'dem', f'cop30_{la}_{lo}.tif')
        if download(COP_DEM.format(lat=la, lon=lo), dest, refresh=refresh, optional=True):
            files.append(dest)
        else:
            log(f'  no DEM tile {la} {lo} (sea / not published) — skipped')
    return files


# ── geometry helpers ─────────────────────────────────────────────────────────

def to3857(lon, lat):
    x = lon * EARTH_HALF / 180
    y = math.log(math.tan((90 + lat) * math.pi / 360)) * EARTH_HALF / math.pi
    return x, y


def buffered(b, d):
    return [b[0] - d, b[1] - d, b[2] + d, b[3] + d]


def tile_x(lon, z):
    return (lon + 180) / 360 * (1 << z)


def tile_lon(x, z):
    return x / (1 << z) * 360 - 180


def tile_y(lat, z):
    r = math.radians(lat)
    return (1 - math.asinh(math.tan(r)) / math.pi) / 2 * (1 << z)


def count_tiles(bboxes, zmin, zmax):
    seen = set()
    for z in range(zmin, zmax + 1):
        for w, s, e, n in bboxes:
            for x in range(int(tile_x(w, z)), int(math.ceil(tile_x(e, z)))):
                for y in range(int(tile_y(n, z)), int(math.ceil(tile_y(s, z)))):
                    seen.add((z, x, y))
    return len(seen)


METATILE = 4  # tiles per metatile side (labels are placed per metatile)


def render_jobs(bboxes, zmin, zmax, k):
    """Split the render into (zoom, W,S,E,N, tile estimate) jobs.

    Every job covers ONE zoom level and a vertical strip whose edges lie on
    the metatile grid of that zoom, so QGIS always renders whole metatiles.
    (A strip cut through a metatile makes a narrow metatile, and labels near
    its edge are dropped: e.g. a town name missing at z12.) Strips are inset
    by a hair so neighbours never claim the same tile.
    """
    total = count_tiles(bboxes, zmin, zmax)
    target = max(200, total // (k * 4))  # ~4 jobs per worker for load balance
    eps = 1e-7
    jobs = []
    for z in range(zmin, zmax + 1):
        for w, s, e, n in bboxes:
            x0, x1 = int(tile_x(w, z)), int(math.ceil(tile_x(e, z)))
            rows = int(math.ceil(tile_y(s, z))) - int(tile_y(n, z))
            m0, m1 = x0 // METATILE, (x1 + METATILE - 1) // METATILE
            per_meta_col = METATILE * rows
            chunk = max(1, target // max(1, per_meta_col))
            for m in range(m0, m1, chunk):
                a_x, b_x = m * METATILE, min(m1, m + chunk) * METATILE
                lw = max(w, tile_lon(a_x, z) + eps)
                le = min(e, tile_lon(b_x, z) - eps)
                if lw >= le:
                    continue
                tiles = (min(x1, b_x) - max(x0, a_x)) * rows
                jobs.append((z, [lw, s, le, n], tiles))
    return jobs


def balance(jobs, k):
    """Longest-processing-time-first assignment of jobs to k workers."""
    bins = [[0, []] for _ in range(k)]
    for job in sorted(jobs, key=lambda j: -j[2]):
        bins.sort(key=lambda b: b[0])
        bins[0][0] += job[2]
        bins[0][1].append(job)
    return [b[1] for b in bins if b[1]]


# ── pipeline steps ───────────────────────────────────────────────────────────

def clip_osm(extracts, bboxes, work, buffer_deg, max_zoom):
    out = os.path.join(work, 'region.osm.pbf')
    # Buildings are drawn from z14 only; dropping them for overview files
    # (whole Poland ≈ 15 M buildings) saves most of the conversion time.
    filters = [f for f in TAG_FILTERS if max_zoom >= 14 or f != 'nwr/building']
    key = json.dumps([bboxes, buffer_deg, filters, CLIP_VERSION])
    if up_to_date(out, *extracts) and os.path.exists(out + '.bbox') and open(out + '.bbox').read() == key:
        log('clip: up to date')
        return out
    log('clip: osmium extract + tags-filter')
    # Drop the stamp first: an interrupted rebuild must never look up to date.
    for stale in (out + '.bbox', out):
        if os.path.exists(stale):
            os.remove(stale)
    parts = []
    for i, src in enumerate(extracts):
        for j, b in enumerate(bboxes):
            bb = buffered(b, buffer_deg)
            cut = os.path.join(work, f'cut_{i}_{j}.osm.pbf')
            run(['osmium', 'extract', '--overwrite', '-s', 'smart', '-S', 'types=multipolygon,boundary', '-b', ','.join(f'{v:.5f}' for v in bb),
                 '-o', cut, src])
            filt = os.path.join(work, f'filt_{i}_{j}.osm.pbf')
            run(['osmium', 'tags-filter', '--overwrite', '-o', filt, cut] + filters)
            os.remove(cut)
            parts.append(filt)
    if len(parts) == 1:
        os.replace(parts[0], out)
    else:
        # Extracts downloaded on different days can hold different versions
        # of the same border object. `merge` keeps both, which GDAL rejects
        # ("Non increasing node id") — that silently produced a map with no
        # lines/areas. time-filter keeps only the newest version of each object.
        merged = os.path.join(work, 'merged.osm.pbf')
        run(['osmium', 'merge', '--overwrite', '-o', merged] + parts)
        run(['osmium', 'time-filter', '--overwrite', '-o', out, merged])
        for p in parts + [merged]:
            os.remove(p)
    multi = subprocess.run(['osmium', 'fileinfo', '-e', '-g', 'data.multiple_versions', out],
                           capture_output=True, text=True, check=True).stdout.strip()
    if multi != 'no':
        raise SystemExit(f'{out} still has multiple versions of objects ({multi!r})')
    open(out + '.bbox', 'w').write(key)
    return out


# Layers the style needs; a GeoPackage missing any of them is rejected.
REQUIRED_LAYERS = ('points', 'lines', 'multipolygons')


def gpkg_counts(path, layers):
    """Feature count per layer (0 for a missing layer)."""
    db = sqlite3.connect(f'file:{path}?mode=ro', uri=True)
    try:
        out = {}
        for layer in layers:
            try:
                out[layer] = db.execute(f'SELECT COUNT(*) FROM "{layer}"').fetchone()[0]
            except sqlite3.OperationalError:
                out[layer] = 0
        return out
    finally:
        db.close()


def validate_osm_gpkg(path):
    """Fail loudly instead of rendering a map with silently missing layers."""
    counts = gpkg_counts(path, REQUIRED_LAYERS + ('multilinestrings',))
    log('  layers: ' + ', '.join(f'{k} {v}' for k, v in counts.items()))
    empty = [k for k in REQUIRED_LAYERS if counts[k] == 0]
    if empty:
        raise SystemExit(f'{path}: layer(s) {empty} are EMPTY — the OSM conversion failed. '
                         f'Delete the file (or run with --refresh) after fixing the cause.')
    if counts['multilinestrings'] == 0:
        log('  WARNING: no route relations (hiking trails) in this area')
    return counts


def osm_to_gpkg(pbf, work):
    out = os.path.join(work, 'osm.gpkg')
    if up_to_date(out, pbf, os.path.join(HERE, 'osmconf.ini')):
        log('vectors: up to date')
        validate_osm_gpkg(out)
        return out
    log('vectors: ogr2ogr OSM → GeoPackage (EPSG:3857)')
    tmp = out + '.tmp.gpkg'
    if os.path.exists(tmp):
        os.remove(tmp)
    env = dict(os.environ, OSM_CONFIG_FILE=os.path.join(HERE, 'osmconf.ini'), OSM_MAX_TMPFILE_SIZE='2000')
    # No -skipfailures: with transaction groups it can silently drop whole
    # batches of features. A real failure must stop the run.
    cmd = ['ogr2ogr', '-q', '-f', 'GPKG', '-t_srs', 'EPSG:3857', '-gt', '65536', tmp, pbf,
           'points', 'lines', 'multipolygons', 'multilinestrings']
    log('  $ ' + ' '.join(cmd))
    r = subprocess.run(cmd, env=env, stderr=subprocess.PIPE, text=True)
    lines = [l for l in r.stderr.splitlines() if l.strip()]
    errors = [l for l in lines if l.startswith('ERROR')]
    warnings = [l for l in lines if not l.startswith('ERROR')]
    if warnings:  # broken OSM rings etc. are normal at this scale; summarise
        log(f'  ogr2ogr: {len(warnings)} warning line(s), e.g. {warnings[0][:120]}')
    if r.returncode != 0 or errors:
        raise SystemExit('ogr2ogr failed (output discarded):\n' + '\n'.join((errors or lines)[-20:]))
    validate_osm_gpkg(tmp)
    os.replace(tmp, out)
    return out


def sea_to_gpkg(bboxes, cache, work, buffer_deg, refresh):
    out = os.path.join(work, 'sea.gpkg')
    if os.path.exists(out) and not refresh:
        log('sea: up to date')
        return out
    zip_path = os.path.join(cache, 'water', 'water-polygons-split-3857.zip')
    download(WATER_POLYGONS, zip_path, refresh=refresh)
    log('sea: clipping OSM water polygons')
    tmp = out + '.tmp.gpkg'
    if os.path.exists(tmp):
        os.remove(tmp)
    src = f'/vsizip/{zip_path}/water-polygons-split-3857/water_polygons.shp'
    for i, b in enumerate(bboxes):
        bb = buffered(b, buffer_deg)
        x0, y0 = to3857(bb[0], bb[1])
        x1, y1 = to3857(bb[2], bb[3])
        run(['ogr2ogr', '-f', 'GPKG'] + (['-update', '-append'] if i else []) +
            ['-nln', 'sea', '-nlt', 'MULTIPOLYGON', '-spat', str(x0), str(y0), str(x1), str(y1),
             '-clipsrc', 'spat_extent', tmp, src])
    os.replace(tmp, out)
    return out


def terrain(dem_files, bboxes, work, res_m, interval, buffer_deg):
    """Per-bbox DEM in 3857 → hillshade + contours. Returns (hillshade_vrt, contours_gpkg)."""
    if not dem_files:
        return None, None
    key = json.dumps([bboxes, res_m, interval, buffer_deg, sorted(dem_files), TERRAIN_VERSION])
    stamp = os.path.join(work, 'terrain.key')
    hs_vrt = os.path.join(work, 'hillshade.vrt')
    contours = os.path.join(work, 'contours.gpkg')
    if os.path.exists(stamp) and open(stamp).read() == key and os.path.exists(hs_vrt):
        log('terrain: up to date')
        return hs_vrt, contours
    log('terrain: DEM → hillshade + contours')
    if os.path.exists(stamp):  # an interrupted rebuild must never look up to date
        os.remove(stamp)
    src_vrt = os.path.join(work, 'dem_src.vrt')
    run(['gdalbuildvrt', '-overwrite', src_vrt] + dem_files)
    hillshades = []
    if os.path.exists(contours):
        os.remove(contours)
    for i, b in enumerate(bboxes):
        bb = buffered(b, buffer_deg)
        x0, y0 = to3857(bb[0], bb[1])
        x1, y1 = to3857(bb[2], bb[3])
        lat_mid = (bb[1] + bb[3]) / 2
        stretch = 1 / math.cos(math.radians(lat_mid))  # 3857 metres per ground metre
        tr = res_m * stretch
        dem = os.path.join(work, f'dem3857_{i}.tif')
        run(['gdalwarp', '-overwrite', '-q', '-t_srs', 'EPSG:3857', '-te', str(x0), str(y0), str(x1), str(y1),
             '-tr', str(tr), str(tr), '-r', 'cubicspline', '-multi', '-wo', 'NUM_THREADS=ALL_CPUS',
             '-co', 'COMPRESS=DEFLATE', '-co', 'TILED=YES', '-co', 'PREDICTOR=3', src_vrt, dem])
        hs = os.path.join(work, f'hillshade_{i}.tif')
        # Shade a 2x cubic-spline upsampled DEM: with the raw ~30 m grid the
        # z14–15 tiles show blocky pixels. z compensates the Mercator stretch
        # so slopes keep their real steepness.
        fine = os.path.join(work, f'dem_fine_{i}.tif')
        run(['gdalwarp', '-overwrite', '-q', '-tr', str(tr / 2), str(tr / 2), '-r', 'cubicspline',
             '-multi', '-wo', 'NUM_THREADS=ALL_CPUS', '-co', 'COMPRESS=DEFLATE', '-co', 'TILED=YES',
             '-co', 'PREDICTOR=3', '-co', 'BIGTIFF=IF_SAFER', dem, fine])
        run(['gdaldem', 'hillshade', '-q', '-multidirectional', '-compute_edges', '-z', f'{stretch * 1.3:.3f}',
             '-co', 'COMPRESS=DEFLATE', '-co', 'TILED=YES', '-co', 'BIGTIFF=IF_SAFER', fine, hs])
        os.remove(fine)
        run(['gdaladdo', '-q', '-r', 'average', hs, '2', '4', '8', '16', '32'])
        hillshades.append(hs)
        # Contours from a lightly smoothed DEM (Copernicus is a surface model:
        # forests/buildings make raw 30 m contours jagged).
        smooth = os.path.join(work, f'dem_smooth_{i}.tif')
        run(['gdalwarp', '-overwrite', '-q', '-tr', str(tr * 2), str(tr * 2), '-r', 'average',
             '-co', 'COMPRESS=DEFLATE', '-co', 'TILED=YES', dem, smooth])
        part = contours if i == 0 else f'{contours}.{i}.gpkg'
        run(['gdal_contour', '-q', '-a', 'elev', '-i', str(interval), '-f', 'GPKG', '-nln', 'contours',
             smooth, part])
        if i:
            run(['ogr2ogr', '-update', '-append', '-nln', 'contours', contours, part])
            os.remove(part)
        os.remove(smooth)
    run(['gdalbuildvrt', '-overwrite', hs_vrt] + hillshades)
    open(stamp, 'w').write(key)
    return hs_vrt, contours


def render(cfg, sources, work, out, threads):
    import style  # PyQGIS; imported late so data steps don't need a display
    from qgis.core import QgsApplication
    project = os.path.join(work, 'project.qgz')
    log('style: building QGIS project')
    app = QgsApplication([], False)
    app.initQgis()
    style.configure_qgis()
    style.build_project(project, sources, cfg)
    k = max(1, threads)
    jobs = render_jobs(cfg['bboxes'], cfg['minZoom'], cfg['maxZoom'], k)
    batches = balance(jobs, k)
    log(f'render: {len(jobs)} job(s) (one zoom × metatile-aligned strip each) on {len(batches)} worker(s), '
        f'z{cfg["minZoom"]}–{cfg["maxZoom"]}')
    t0 = time.time()

    def work_batch(bi):
        spec_path = os.path.join(work, f'batch_{bi}.json')
        outs = []
        spec = []
        for ji, (z, st, _) in enumerate(batches[bi]):
            path = os.path.join(work, f'part_{bi}_{ji}.mbtiles')
            if os.path.exists(path):
                os.remove(path)
            outs.append(path)
            spec.append({'zoom': z, 'bbox': st, 'out': path})
        with open(spec_path, 'w') as f:
            json.dump({'project': project, 'format': cfg['format'], 'quality': cfg['jpegQuality'],
                       'background': style.BACKGROUND, 'jobs': spec}, f)
        r = subprocess.run([sys.executable, os.path.join(HERE, 'render_worker.py'), spec_path],
                           capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f'worker {bi} failed:\n{r.stdout[-3000:]}\n{r.stderr[-3000:]}')
        os.remove(spec_path)
        return [p for p in outs if os.path.exists(p)]

    paths = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(batches)) as ex:
        futures = [ex.submit(work_batch, i) for i in range(len(batches))]
        for done, fut in enumerate(concurrent.futures.as_completed(futures), 1):
            paths.extend(fut.result())
            log(f'  worker {done}/{len(batches)} done ({time.time() - t0:.0f} s)')
    merge_mbtiles(paths, out)
    return time.time() - t0


def merge_mbtiles(paths, out):
    tmp = out + '.tmp'
    if os.path.exists(tmp):
        os.remove(tmp)
    shutil.copyfile(paths[0], tmp)
    db = sqlite3.connect(tmp)
    db.execute('CREATE UNIQUE INDEX IF NOT EXISTS tile_index ON tiles (zoom_level, tile_column, tile_row)')
    for p in paths[1:]:
        db.execute('ATTACH DATABASE ? AS src', (p,))
        db.execute('INSERT OR IGNORE INTO tiles SELECT zoom_level, tile_column, tile_row, tile_data FROM src.tiles')
        db.commit()
        db.execute('DETACH DATABASE src')
    db.commit()
    db.close()
    for p in paths:
        os.remove(p)
    os.replace(tmp, out)


def write_metadata(path, cfg, today):
    db = sqlite3.connect(path)
    bounds = [min(b[0] for b in cfg['bboxes']), min(b[1] for b in cfg['bboxes']),
              max(b[2] for b in cfg['bboxes']), max(b[3] for b in cfg['bboxes'])]
    cz = min(cfg['maxZoom'], max(cfg['minZoom'], 10))
    meta = {
        'name': cfg['name'],
        'format': cfg['format'],
        'bounds': ','.join(f'{v:.6f}' for v in bounds),
        'center': f'{(bounds[0] + bounds[2]) / 2:.6f},{(bounds[1] + bounds[3]) / 2:.6f},{cz}',
        'minzoom': str(cfg['minZoom']),
        'maxzoom': str(cfg['maxZoom']),
        'attribution': cfg['attribution'],
        'description': cfg.get('description', ''),
        'type': 'baselayer',
        # MBTiles `version` must be a plain number (package:mbtiles parses it
        # as a double; '2026.12.20' made our maps unopenable): YYYYMMDD.
        'version': today.replace('-', ''),
        'scheme': 'tms',
        'id': cfg['id'],
    }
    db.execute('CREATE TABLE IF NOT EXISTS metadata (name TEXT, value TEXT)')
    db.execute('DELETE FROM metadata')
    db.executemany('INSERT INTO metadata (name, value) VALUES (?, ?)', meta.items())
    db.commit()
    db.execute('VACUUM')
    db.close()


def report(path, elapsed):
    db = sqlite3.connect(path)
    rows = db.execute('SELECT zoom_level, COUNT(*), SUM(LENGTH(tile_data)) FROM tiles GROUP BY zoom_level '
                      'ORDER BY zoom_level').fetchall()
    db.close()
    total_n = sum(r[1] for r in rows)
    log('report:')
    for z, n, b in rows:
        log(f'  z{z:<2} {n:>8} tiles {b / 1e6:9.1f} MB  avg {b / n / 1e3:5.1f} kB')
    size = os.path.getsize(path)
    log(f'  total {total_n} tiles, file {size / 1e6:.1f} MB, '
        f'render {elapsed:.0f} s ({total_n / max(elapsed, 1e-3):.1f} tiles/s)')


# ── main ─────────────────────────────────────────────────────────────────────

def load_config(a):
    with open(a.regions, encoding='utf-8') as f:
        data = json.load(f)
    cfg = dict(data.get('defaults', {}))
    if a.region:
        match = [r for r in data['regions'] if r['id'] == a.region]
        if not match:
            raise SystemExit(f'unknown region {a.region!r}; known: {[r["id"] for r in data["regions"]]}')
        cfg.update(match[0])
    else:
        bbox = [float(v) for v in a.bbox.split(',')]
        if len(bbox) != 4 or bbox[0] >= bbox[2] or bbox[1] >= bbox[3]:
            raise SystemExit('--bbox must be W,S,E,N')
        cfg.update({'id': a.id or 'custom', 'name': a.name or f'Custom area {a.bbox}', 'bboxes': [bbox],
                    'description': 'Custom area', 'extracts': a.extracts.split(','), 'sea': a.sea,
                    'contourInterval': 10, 'demResolution': 30, 'minZoom': 10, 'maxZoom': 15})
    for k in ('minZoom', 'maxZoom'):
        v = getattr(a, k.lower())
        if v is not None:
            cfg[k] = v
    if a.format:
        cfg['format'] = a.format
    if not (0 <= cfg['minZoom'] <= cfg['maxZoom'] <= 18):
        raise SystemExit('bad zoom range')
    cfg.setdefault('jpegQuality', 80)
    cfg.setdefault('bufferDeg', 0.05)
    return cfg


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument('--region', help='region id from regions.json')
    g.add_argument('--bbox', help='custom area W,S,E,N (degrees)')
    p.add_argument('--id', help='id for a --bbox area')
    p.add_argument('--name', help='name for a --bbox area')
    p.add_argument('--extracts', default='europe/poland', help='Geofabrik extracts for --bbox (comma list)')
    p.add_argument('--sea', action='store_true', help='render the sea (for --bbox areas on a coast)')
    p.add_argument('--minzoom', type=int)
    p.add_argument('--maxzoom', type=int)
    p.add_argument('--format', choices=['jpg', 'png'])
    p.add_argument('--out', help='output .mbtiles (default /repo/dist/offline-maps/<id>.mbtiles)')
    p.add_argument('--regions', default='/repo/scripts/offline_maps/regions.json')
    p.add_argument('--cache', default='/cache')
    p.add_argument('--threads', type=int, default=os.cpu_count() or 4)
    p.add_argument('--refresh', action='store_true', help='re-download OSM/DEM data even if cached')
    p.add_argument('--estimate', action='store_true', help='print the tile count and exit')
    a = p.parse_args()

    cfg = load_config(a)
    n_tiles = count_tiles(cfg['bboxes'], cfg['minZoom'], cfg['maxZoom'])
    log(f'region {cfg["id"]}: {len(cfg["bboxes"])} bbox(es), z{cfg["minZoom"]}–{cfg["maxZoom"]}, '
        f'{n_tiles} tiles, format {cfg["format"]}')
    if a.estimate:
        return
    out = a.out or f'/repo/dist/offline-maps/{cfg["id"]}.mbtiles'
    os.makedirs(os.path.dirname(out), exist_ok=True)
    work = os.path.join(a.cache, 'work', cfg['id'])
    os.makedirs(work, exist_ok=True)
    timings = {}
    t = time.time()

    log('download: OSM extracts')
    extracts = [fetch_extract(x, a.cache, a.refresh) for x in cfg['extracts']]
    log('download: DEM tiles')
    dem = fetch_dem([buffered(b, cfg['bufferDeg']) for b in cfg['bboxes']], a.cache, a.refresh)
    timings['download'] = time.time() - t

    t = time.time()
    pbf = clip_osm(extracts, cfg['bboxes'], work, cfg['bufferDeg'], cfg['maxZoom'])
    gpkg = osm_to_gpkg(pbf, work)
    sea = sea_to_gpkg(cfg['bboxes'], a.cache, work, cfg['bufferDeg'], a.refresh) if cfg.get('sea') else None
    timings['vectors'] = time.time() - t

    t = time.time()
    hs, contours = terrain(dem, cfg['bboxes'], work, cfg['demResolution'], cfg['contourInterval'],
                           cfg['bufferDeg'])
    timings['terrain'] = time.time() - t

    if contours and gpkg_counts(contours, ('contours',))['contours'] == 0:
        raise SystemExit(f'{contours}: no contour lines — terrain step failed')
    if sea and gpkg_counts(sea, ('sea',))['sea'] == 0:
        raise SystemExit(f'{sea}: no sea polygons — sea step failed')
    sources = {'osm': gpkg, 'sea': sea, 'hillshade': hs, 'contours': contours,
               'contourInterval': cfg['contourInterval']}
    # Assemble in the work dir (fast container filesystem), copy out once:
    # SQLite on a Windows bind mount is very slow.
    built = os.path.join(work, f'{cfg["id"]}.mbtiles')
    timings['render'] = render(cfg, sources, work, built, a.threads)
    write_metadata(built, cfg, dt.date.today().isoformat())
    report(built, timings['render'])
    shutil.copyfile(built, out + '.tmp')
    os.replace(out + '.tmp', out)
    os.remove(built)
    log('timings: ' + ', '.join(f'{k} {v:.0f} s' for k, v in timings.items()))
    log(f'done → {out}')


if __name__ == '__main__':
    main()
