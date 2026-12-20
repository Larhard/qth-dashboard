#!/usr/bin/env python3
"""Precompute summit activation zones (SOTA/GMA/HEMA…) from Copernicus GLO-30.

Runs inside the qth-offline-maps Docker image (GDAL, numpy, scipy); see
tool/summit_zones/make_zones.(ps1|sh) and docs/summit-zones.md.

Steps:
  1. programs  every ZoneKind.vertical program of lib/refdata/activation_rules.dart
               (zoneMeters from there), references from assets/refs/<program>.tsv
  2. tiles     references grouped by the 1°×1° DEM tile of their listed point;
               a tile also needs the neighbours its references come close to
  3. process   per tile: download the DEM tiles (or reuse the offline-maps
               cache), extract every zone, write results/<tile>.json, delete
               DEM tiles no longer needed (unless --keep-dem). A tile whose
               result file matches the current inputs is skipped (resumable).
  4. pack      chunks + index.json into assets/zones/, after validation.

    python3 make_zones.py --bbox 14.07,49.0,24.15,54.84      # Poland proof run
    python3 make_zones.py                                    # world
    python3 make_zones.py --estimate                         # tiles + download size only
"""

import argparse
import concurrent.futures as cf
import datetime as dt
import hashlib
import json
import math
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import codec  # noqa: E402

REPO = os.path.abspath(os.path.join(HERE, '..', '..'))
RULES = os.path.join(REPO, 'lib', 'refdata', 'activation_rules.dart')
REFS = os.path.join(REPO, 'assets', 'refs')
OUT = os.path.join(REPO, 'assets', 'zones')

BUCKET = 'https://copernicus-dem-30m.s3.amazonaws.com/'
TILE_KEY = 'Copernicus_DSM_COG_10_{la}_00_{lo}_00_DEM'
USER_AGENT = 'qth-dashboard-summit-zones/1 (open data)'
ATTRIBUTION = ('Activation zones produced using Copernicus WorldDEM-30 © DLR e.V. 2010-2014 and '
               '© Airbus Defence and Space GmbH 2014-2018 provided under COPERNICUS by the '
               'European Union and ESA; all rights reserved')

ALGO_VERSION = 2  # bump when the extraction changes (invalidates cached tile results)
FORMAT = 1        # index/chunk format major version (reader refuses newer)
NODATA = -32767.0


def log(msg):
    print(f'[{dt.datetime.now().strftime("%H:%M:%S")}] {msg}', flush=True)


# ── inputs ───────────────────────────────────────────────────────────────────

def vertical_programs(rules_path=RULES):
    """{program id: zoneMeters} for ZoneKind.vertical entries of the Dart rule table."""
    src = open(rules_path, encoding='utf-8').read()
    out = {}
    for m in re.finditer(r'PoiCategory\.(\w+)\s*:\s*ActivationRule\((.*?)\n\s*\),', src, re.S):
        body = m.group(2)
        if re.search(r'zone:\s*ZoneKind\.vertical\b', body):
            zm = re.search(r'zoneMeters:\s*(\d+)', body)
            if not zm:
                raise SystemExit(f'vertical rule {m.group(1)} without zoneMeters')
            out[m.group(1)] = int(zm.group(1))
    if not out:
        raise SystemExit(f'no vertical programs found in {rules_path}')
    return out


def load_refs(program, refs_dir=REFS):
    """[(ref, lat, lon, alt)] from assets/refs/<program>.tsv; refs upper-cased, deduplicated."""
    path = os.path.join(refs_dir, f'{program}.tsv')
    out, seen = [], set()
    with open(path, encoding='utf-8') as f:
        for line in f:
            if line.startswith('#') or not line.strip():
                continue
            p = line.rstrip('\n').split('\t')
            if len(p) < 4:
                continue
            ref = codec.norm_ref(p[0])
            try:
                lat, lon = float(p[2]), float(p[3])
            except ValueError:
                continue
            if not (-90 <= lat <= 90 and -180 <= lon <= 180) or ref in seen or not ref:
                continue
            try:
                alt = int(float(p[4])) if len(p) > 4 and p[4] else 0
            except ValueError:
                alt = 0
            seen.add(ref)
            out.append((ref, lat, lon, alt))
    return out


def tile_name(ti, tj):
    la = f'N{ti:02d}' if ti >= 0 else f'S{-ti:02d}'
    lo = f'E{tj:03d}' if tj >= 0 else f'W{-tj:03d}'
    return la, lo


def tile_of(lat, lon):
    return min(int(math.floor(lat)), 89), min(int(math.floor(lon)), 179)


def tile_id(t):
    la, lo = tile_name(*t)
    return f'{la}_{lo}'


def margin_m(a):
    return a.cap_m + a.search_m + 300.0


def neighbours_needed(t, refs, a):
    """Neighbour tiles (di, dj) that references of tile t come within the margin of."""
    ti, tj = t
    need = set()
    for _, _, lat, lon, _ in refs:
        my = margin_m(a) / 110574.0
        mx = margin_m(a) / (111320.0 * max(0.05, math.cos(math.radians(min(abs(lat) + 0.1, 89.9)))))
        di = [0] + ([-1] if lat - ti < my else []) + ([1] if ti + 1 - lat < my else [])
        dj = [0] + ([-1] if lon - tj < mx else []) + ([1] if tj + 1 - lon < mx else [])
        for i in di:
            for j in dj:
                if (i, j) != (0, 0):
                    ni, nj = ti + i, tj + j
                    if -90 <= ni < 90 and -180 <= nj < 180:  # no wrap across ±180 (zone capped there)
                        need.add((ni, nj))
    return need


# ── downloads ────────────────────────────────────────────────────────────────

def http_get(url, dest, retries=5):
    part = dest + '.part'
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, headers={'User-Agent': USER_AGENT})
            with urllib.request.urlopen(req, timeout=120) as r:
                total = int(r.headers.get('Content-Length') or -1)
                n = 0
                with open(part, 'wb') as f:
                    while True:
                        chunk = r.read(1 << 20)
                        if not chunk:
                            break
                        f.write(chunk)
                        n += len(chunk)
            if total >= 0 and n != total:
                raise ConnectionError(f'short read {n}/{total}')
            os.replace(part, dest)
            return n
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            log(f'  HTTP {e.code} for {url} (attempt {attempt + 1})')
        except (urllib.error.URLError, TimeoutError, ConnectionError, OSError) as e:
            log(f'  network error {e} (attempt {attempt + 1})')
        time.sleep(5 * (attempt + 1))
    raise RuntimeError(f'download failed: {url}')


def tile_list(cache):
    path = os.path.join(cache, 'tileList.txt')
    if not os.path.exists(path):
        os.makedirs(cache, exist_ok=True)
        if http_get(BUCKET + 'tileList.txt', path) is None:
            raise SystemExit('tileList.txt not found in the DEM bucket')
    names = set(l.strip() for l in open(path) if l.strip())
    if len(names) < 20000:
        raise SystemExit(f'tileList.txt has only {len(names)} entries; delete {path} and retry')
    return names


class DemStore:
    """DEM tiles on disk: reuse the offline-maps cache (never deleted), else download
    into cache/zones/dem and delete once no queued tile needs them (unless keep)."""

    def __init__(self, cache, available, keep, threads):
        self.shared = os.path.join(os.path.dirname(cache.rstrip('/')), 'dem')
        self.own = os.path.join(cache, 'dem')
        os.makedirs(self.own, exist_ok=True)
        self.available = available
        self.keep = keep
        self.pool = cf.ThreadPoolExecutor(threads)
        self.futures = {}
        self.refs = {}
        self.lock = threading.Lock()
        self.downloaded_bytes = 0
        self.downloaded_tiles = 0
        self.peak_bytes = 0
        self.disk = {}

    def key(self, t):
        la, lo = tile_name(*t)
        return TILE_KEY.format(la=la, lo=lo)

    def exists(self, t):
        return self.key(t) in self.available

    def _fetch(self, t):
        la, lo = tile_name(*t)
        shared = os.path.join(self.shared, f'cop30_{la}_{lo}.tif')
        if os.path.exists(shared):
            return shared
        dest = os.path.join(self.own, f'cop30_{la}_{lo}.tif')
        if not os.path.exists(dest):
            k = self.key(t)
            n = http_get(f'{BUCKET}{k}/{k}.tif', dest)
            if n is None:
                return None
            with self.lock:
                self.downloaded_bytes += n
                self.downloaded_tiles += 1
        with self.lock:  # peak disk of our own downloads (the shared cache is not ours)
            self.disk[t] = os.path.getsize(dest)
            self.peak_bytes = max(self.peak_bytes, sum(self.disk.values()))
        return dest

    def retain(self, t):
        with self.lock:
            self.refs[t] = self.refs.get(t, 0) + 1

    def get(self, t):
        if not self.exists(t):
            return None
        with self.lock:
            fut = self.futures.get(t)
            if fut is None:
                fut = self.futures[t] = self.pool.submit(self._fetch, t)
        return fut.result()

    def release(self, t):
        with self.lock:
            self.refs[t] -= 1
            if self.refs[t] > 0 or self.keep:
                return
            self.futures.pop(t, None)
            self.disk.pop(t, None)
        la, lo = tile_name(*t)
        p = os.path.join(self.own, f'cop30_{la}_{lo}.tif')
        if os.path.exists(p):
            os.remove(p)


# ── per-tile processing (worker process) ─────────────────────────────────────

def read_grid(main_path, paths, mg_m):
    import numpy as np
    from osgeo import gdal
    import zones
    gdal.UseExceptions()
    ds = gdal.Open(main_path)
    x0, dx, _, y0, _, dy = ds.GetGeoTransform()
    w, h = ds.RasterXSize, ds.RasterYSize
    lat_far = max(abs(y0), abs(y0 + h * dy))
    my = int(math.ceil(mg_m / (abs(dy) * zones.M_PER_DEG_LAT)))
    mx = int(math.ceil(mg_m / (dx * zones.M_PER_DEG_LON_EQ * max(0.05, math.cos(math.radians(min(lat_far, 89.9)))))))
    ds = None
    gx0, gy0 = x0 - mx * dx, y0 - my * dy
    W, H = w + 2 * mx, h + 2 * my
    vrt = gdal.BuildVRT(f'/vsimem/{os.getpid()}.vrt', paths,
                        outputBounds=(gx0, gy0 + H * dy, gx0 + W * dx, gy0),
                        xRes=dx, yRes=abs(dy), resampleAlg='nearest', VRTNodata=NODATA)
    arr = vrt.GetRasterBand(1).ReadAsArray(0, 0, W, H).astype(np.float32)
    nd = vrt.GetRasterBand(1).GetNoDataValue()
    vrt = None
    gdal.Unlink(f'/vsimem/{os.getpid()}.vrt')
    bad = arr <= -1000.0
    if nd is not None:
        bad |= arr == nd
    arr[bad] = np.nan
    return zones.Grid(arr, gx0, dx, gy0, dy)


def process_tile(main_path, paths, refs, params):
    """refs: [(program, ref, lat, lon, zoneM)] → {program: {ref: zone | {'error': …}}}."""
    import zones
    t0 = time.time()
    out = {}
    if main_path is None:
        for prog, ref, *_ in refs:
            out.setdefault(prog, {})[ref] = {'error': 'nodem'}
        return out, 0.0
    grid = read_grid(main_path, paths, params['cap_m'] + params['search_m'] + 300.0)
    for prog, ref, lat, lon, zm in refs:
        try:
            z = zones.extract(grid, lat, lon, zm, search_m=params['search_m'], cap_m=params['cap_m'],
                              tol_m=params['tol_m'], min_hole_m2=params['min_hole_m2'],
                              scale=params['scale'])
        except Exception as e:  # recorded per reference, reported as a failure
            z = {'error': f'{type(e).__name__}: {e}'}
        out.setdefault(prog, {})[ref] = z
    return out, time.time() - t0


def tile_key(refs, params):
    h = hashlib.sha256()
    h.update(json.dumps([ALGO_VERSION, params], sort_keys=True).encode())
    for r in sorted(refs):
        h.update(json.dumps(r).encode())
    return h.hexdigest()


def write_json_atomic(path, obj):
    tmp = path + '.tmp'
    with open(tmp, 'w', encoding='utf-8') as f:
        json.dump(obj, f, separators=(',', ':'), sort_keys=True)
    os.replace(tmp, path)


def load_result(path, key):
    try:
        with open(path, encoding='utf-8') as f:
            obj = json.load(f)
    except (OSError, ValueError):
        return None
    return obj if obj.get('key') == key else None


# ── pack + validate ──────────────────────────────────────────────────────────

def build_files(results, programs, scale):
    """results: {program: {ref: zone}} (zones only) → ({file: bytes}, index programs)."""
    files, idx = {}, {}
    for prog in sorted(programs):
        zs = results.get(prog, {})
        keys = codec.assign_chunks(zs.keys())
        groups = {}
        for ref, k in keys.items():
            groups.setdefault(k, {})[ref] = zs[ref]
        chunks = {}
        for k in sorted(groups):
            name = codec.chunk_file(prog, k)
            data = codec.encode_chunk(scale, groups[k])
            files[name] = data
            chunks[k] = {'f': name, 'n': len(groups[k]), 'b': len(data)}
        idx[prog] = {'zoneMeters': programs[prog], 'count': len(zs), 'chunks': chunks}
    return files, idx


def validate(files, idx, results, scale, prev, allow_shrink, expect_programs):
    errs = []
    total = sum(p['count'] for p in idx.values())
    if total == 0:
        errs.append('no zones at all')
    for prog in expect_programs:
        if prog not in idx or idx[prog]['count'] == 0:
            errs.append(f'program {prog} has no zones')
    for prog, p in idx.items():
        for k, c in p['chunks'].items():
            sc, dec = codec.decode_chunk(files[c['f']])
            if sc != scale or len(dec) != c['n']:
                errs.append(f'{c["f"]}: decode mismatch')
                continue
            for ref, z in dec.items():
                src = results[prog][ref]
                if [list(map(tuple, r)) for r in src['rings']] != z['rings'] or src['sLat'] != z['sLat']:
                    errs.append(f'{prog} {ref}: round trip differs')
                    break
    if prev is not None and not allow_shrink:
        old = sum(p.get('count', 0) for p in prev.get('programs', {}).values())
        if total < old * 0.9:
            errs.append(f'output shrank from {old} to {total} zones (>10%); use --allow-shrink if intended')
    return errs


def publish(files, idx, a, prev, report):
    sha = codec.content_hash(files)
    if prev is not None and prev.get('contentSha256') == sha and prev.get('format') == FORMAT:
        log(f'pack: content unchanged (sha {sha[:12]}), version {prev["version"]} kept')
        return prev
    version = (prev.get('version', 0) + 1) if prev else 1
    index = {
        'format': FORMAT, 'version': version, 'generated': dt.date.today().isoformat(),
        'contentSha256': sha, 'scale': a.scale, 'algo': ALGO_VERSION,
        'params': {'searchM': a.search_m, 'capM': a.cap_m, 'simplifyM': a.tol_m},
        'scope': report['scope'], 'source': 'Copernicus DEM GLO-30 (AWS open data)',
        'attribution': ATTRIBUTION, 'programs': idx,
    }
    os.makedirs(a.out, exist_ok=True)
    for name, data in files.items():
        p = os.path.join(a.out, name)
        if os.path.exists(p) and open(p, 'rb').read() == data:
            continue
        with open(p + '.tmp', 'wb') as f:
            f.write(data)
        os.replace(p + '.tmp', p)
    for name in os.listdir(a.out):
        if name.endswith('.bin') and name not in files:
            os.remove(os.path.join(a.out, name))
    tmp = os.path.join(a.out, 'index.json.tmp')
    with open(tmp, 'w', encoding='utf-8', newline='\n') as f:
        json.dump(index, f, indent=1, sort_keys=True, ensure_ascii=False)
        f.write('\n')
    os.replace(tmp, os.path.join(a.out, 'index.json'))
    log(f'pack: wrote {len(files)} chunks + index.json, version {version}')
    return index


# ── main ─────────────────────────────────────────────────────────────────────

def parse_args(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--bbox', help='W,S,E,N: only references whose listed point is inside')
    p.add_argument('--programs', help='comma list (default: every vertical program)')
    p.add_argument('--cache', default='/cache/zones')
    p.add_argument('--out', default=OUT)
    p.add_argument('--workers', type=int, default=max(1, (os.cpu_count() or 2) - 1))
    p.add_argument('--downloads', type=int, default=3, help='parallel DEM downloads')
    p.add_argument('--keep-dem', action='store_true', help='do not delete downloaded DEM tiles')
    p.add_argument('--search-m', type=float, default=150.0)
    p.add_argument('--cap-m', type=float, default=3000.0)
    p.add_argument('--tol-m', type=float, default=12.0)
    p.add_argument('--min-hole-m2', type=float, default=2000.0)
    p.add_argument('--scale', type=int, default=100000, help='quantisation units per degree')
    p.add_argument('--estimate', action='store_true', help='count tiles and download size only')
    p.add_argument('--no-pack', action='store_true', help='process only, do not write assets')
    p.add_argument('--allow-shrink', action='store_true')
    p.add_argument('--limit-tiles', type=int, default=0, help='debug: process the first N tiles only')
    return p.parse_args(argv)


def collect(a):
    programs = vertical_programs()
    if a.programs:
        want = a.programs.split(',')
        programs = {k: v for k, v in programs.items() if k in want}
    bbox = [float(v) for v in a.bbox.split(',')] if a.bbox else None
    by_tile = {}
    listed = {}
    for prog, zm in sorted(programs.items()):
        n = 0
        for ref, lat, lon, alt in load_refs(prog):
            if bbox and not (bbox[0] <= lon <= bbox[2] and bbox[1] <= lat <= bbox[3]):
                continue
            by_tile.setdefault(tile_of(lat, lon), []).append((prog, ref, lat, lon, zm))
            listed[(prog, ref)] = alt
            n += 1
        log(f'{prog}: {n} references (zone {zm} m)')
    return programs, by_tile, listed


def head_size(store, t):
    k = store.key(t)
    req = urllib.request.Request(f'{BUCKET}{k}/{k}.tif', method='HEAD', headers={'User-Agent': USER_AGENT})
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return int(r.headers.get('Content-Length') or 0)
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
        except (urllib.error.URLError, TimeoutError, ConnectionError, OSError):
            time.sleep(2)
    return None


def estimate(a, by_tile, store):
    need = set()
    sea = 0
    for t, refs in by_tile.items():
        if store.exists(t):
            need.add(t)
        else:
            sea += 1
        need |= {n for n in neighbours_needed(t, refs, a) if store.exists(n)}
    sizes_path = os.path.join(a.cache, 'sizes.json')
    sizes = json.load(open(sizes_path)) if os.path.exists(sizes_path) else {}
    todo = [t for t in need if tile_id(t) not in sizes]
    log(f'estimate: HEAD {len(todo)} tiles …')
    with cf.ThreadPoolExecutor(16) as ex:
        for t, s in zip(todo, ex.map(lambda t: head_size(store, t), todo)):
            sizes[tile_id(t)] = s
    write_json_atomic(sizes_path, sizes)
    total = sum(sizes.get(tile_id(t)) or 0 for t in need)
    n_refs = sum(len(r) for r in by_tile.values())
    log(f'estimate: {n_refs} references in {len(by_tile)} tiles ({sea} with no DEM), '
        f'{len(need)} DEM tiles needed incl. neighbours, {total / 1e9:.1f} GB to download')
    return {'refs': n_refs, 'tiles': len(by_tile), 'seaTiles': sea, 'demTiles': len(need), 'bytes': total}


def main(argv=None):
    a = parse_args(argv)
    os.makedirs(os.path.join(a.cache, 'results'), exist_ok=True)
    programs, by_tile, listed = collect(a)
    store = DemStore(a.cache, tile_list(a.cache), a.keep_dem, a.downloads)
    if a.estimate:
        estimate(a, by_tile, store)
        return 0
    params = {'search_m': a.search_m, 'cap_m': a.cap_m, 'tol_m': a.tol_m,
              'min_hole_m2': a.min_hole_m2, 'scale': a.scale}
    order = sorted(by_tile, key=lambda t: (-t[0], t[1]))
    if a.limit_tiles:
        order = order[:a.limit_tiles]
    todo, keys, needs = [], {}, {}
    for t in order:
        refs = by_tile[t]
        keys[t] = tile_key(refs, params)
        if load_result(os.path.join(a.cache, 'results', f'{tile_id(t)}.json'), keys[t]) is None:
            todo.append(t)
            needs[t] = [t] + sorted(n for n in neighbours_needed(t, refs, a) if store.exists(n))
            for d in needs[t]:
                store.retain(d)
    log(f'{len(order)} tiles, {len(order) - len(todo)} cached, {len(todo)} to process '
        f'({a.workers} workers, {a.downloads} downloads)')

    t_start = time.time()
    done = [0]
    times = []
    lock = threading.Lock()
    ppool = cf.ProcessPoolExecutor(a.workers)

    def run(t):
        t0 = time.time()
        try:
            paths = {d: store.get(d) for d in needs[t]}
            t_dl = time.time() - t0
            main_path = paths[t]
            avail = [p for p in paths.values() if p]
            res, t_proc = ppool.submit(process_tile, main_path, avail, by_tile[t], params).result()
            write_json_atomic(os.path.join(a.cache, 'results', f'{tile_id(t)}.json'),
                              {'key': keys[t], 'tile': tile_id(t), 'results': res,
                               'seconds': round(t_proc, 2), 'refs': len(by_tile[t])})
        finally:  # a failed tile must not pin its DEM tiles on disk
            for d in needs[t]:
                store.release(d)
        with lock:
            done[0] += 1
            times.append((t_dl, t_proc, len(by_tile[t])))
            el = time.time() - t_start
            eta = el / done[0] * (len(todo) - done[0])
            log(f'{tile_id(t)}: {len(by_tile[t])} refs, wait {t_dl:.1f}s, process {t_proc:.1f}s '
                f'[{done[0]}/{len(todo)}, {store.downloaded_bytes / 1e9:.2f} GB, ETA {eta / 60:.0f} min]')

    failed = []
    with cf.ThreadPoolExecutor(a.workers + a.downloads) as runners:
        futs = {runners.submit(run, t): t for t in todo}
        for f in cf.as_completed(futs):
            try:
                f.result()
            except Exception as e:
                failed.append((tile_id(futs[f]), repr(e)))
                log(f'tile {tile_id(futs[f])} FAILED: {e!r}')
    ppool.shutdown()
    if failed:
        log(f'{len(failed)} tiles failed; re-run to retry them. Not packing.')
        return 2

    # gather
    results, stats = {}, {'nodem': [], 'nodata': [], 'error': [], 'capped': 0, 'searchEdge': 0,
                          'altDiff': 0, 'altKnown': 0, 'zones': 0}
    for t in order:
        obj = load_result(os.path.join(a.cache, 'results', f'{tile_id(t)}.json'), keys[t])
        for prog, refs in obj['results'].items():
            for ref, z in refs.items():
                if 'error' in z:
                    kind = z['error'] if z['error'] in ('nodem', 'nodata') else 'error'
                    stats[kind].append(f'{prog} {ref}' + ('' if kind != 'error' else f' {z["error"]}'))
                    continue
                results.setdefault(prog, {})[ref] = z
                stats['zones'] += 1
                stats['capped'] += z['flags'] & 1
                stats['searchEdge'] += (z['flags'] >> 1) & 1
                alt = listed.get((prog, ref), 0)
                if alt > 0:
                    stats['altKnown'] += 1
                    if abs(z['demAlt'] - alt) > programs[prog]:
                        stats['altDiff'] += 1
    report = {'scope': a.bbox or 'world', 'tiles': len(order), 'processed': len(todo),
              'downloadedTiles': store.downloaded_tiles, 'downloadedBytes': store.downloaded_bytes,
              'peakDemBytes': store.peak_bytes, 'seconds': round(time.time() - t_start, 1),
              'meanProcessSeconds': round(sum(x[1] for x in times) / len(times), 2) if times else None,
              'zones': stats['zones'], 'capped': stats['capped'], 'searchEdge': stats['searchEdge'],
              'altKnown': stats['altKnown'], 'altDiffOverZone': stats['altDiff'],
              'nodem': len(stats['nodem']), 'nodata': len(stats['nodata']), 'errors': len(stats['error'])}
    write_json_atomic(os.path.join(a.cache, 'report.json'), dict(report, failures=stats['nodem'] + stats['nodata'] + stats['error']))
    if stats['error']:
        log('errors: ' + '; '.join(stats['error'][:20]))
    if a.no_pack:
        log(json.dumps(report))
        return 0

    files, idx = build_files(results, programs, a.scale)
    prev_path = os.path.join(a.out, 'index.json')
    prev = json.load(open(prev_path, encoding='utf-8')) if os.path.exists(prev_path) else None
    expect = [p for p in programs if any(p == r[0] for refs in by_tile.values() for r in refs)]
    errs = validate(files, idx, results, a.scale, prev, a.allow_shrink, expect)
    if errs:
        for e in errs[:30]:
            log(f'VALIDATION: {e}')
        return 3
    index = publish(files, idx, a, prev, report)
    report['outputBytes'] = sum(len(b) for b in files.values())
    report['chunks'] = len(files)
    report['largestChunk'] = max(len(b) for b in files.values())
    report['perProgram'] = {p: {'zones': v['count'], 'chunks': len(v['chunks']),
                                'bytes': sum(c['b'] for c in v['chunks'].values())} for p, v in idx.items()}
    report['version'] = index['version']
    write_json_atomic(os.path.join(a.cache, 'report.json'), dict(report, failures=stats['nodem'] + stats['nodata'] + stats['error']))
    log('report: ' + json.dumps(report, indent=1))
    return 0


if __name__ == '__main__':
    sys.exit(main())
