#!/usr/bin/env python3
"""Prepares a rendered region for upload (runs in the qth-offline-maps image).

- reads the MBTiles metadata (id, zooms, bounds, format, ...)
- SHA-256 of the whole file
- files larger than --part-size are split into <id>.mbtiles.part1..N
  (GitHub release assets must be < 2 GiB), each hashed
- writes everything into --out-dir plus <id>.package.json, which
  tool/build_map_catalog.dart turns into a catalog.json entry.
"""
import argparse
import hashlib
import json
import os
import shutil
import sqlite3
import sys

GIB = 1 << 30
DEFAULT_PART = int(1.9 * GIB)


def _updated(version):
    """Catalogue date from the MBTiles version: YYYYMMDD (current) or the
    older YYYY.MM.DD form → YYYY-MM-DD."""
    v = version.strip()
    if len(v) == 8 and v.isdigit():
        return f'{v[:4]}-{v[4:6]}-{v[6:]}'
    return v.replace('.', '-')


def read_meta(path):
    db = sqlite3.connect(f'file:{path}?mode=ro', uri=True)
    try:
        meta = dict(db.execute('SELECT name, value FROM metadata').fetchall())
        n = db.execute('SELECT COUNT(*) FROM tiles').fetchone()[0]
    finally:
        db.close()
    for k in ('name', 'format', 'bounds', 'minzoom', 'maxzoom'):
        if not meta.get(k):
            raise SystemExit(f'{path}: metadata "{k}" missing — was it made by make_region?')
    if n == 0:
        raise SystemExit(f'{path}: no tiles')
    meta['_tiles'] = n
    return meta


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('mbtiles')
    p.add_argument('--out-dir', default='/repo/dist/offline-maps/release')
    p.add_argument('--id', help='region id (default: metadata id or file name)')
    p.add_argument('--part-size', type=int, default=DEFAULT_PART, help='bytes per part (default 1.9 GiB)')
    a = p.parse_args()
    if a.part_size < 1 << 20 or a.part_size >= 2 * GIB:
        raise SystemExit('--part-size must be between 1 MiB and 2 GiB')

    meta = read_meta(a.mbtiles)
    rid = a.id or meta.get('id') or os.path.basename(a.mbtiles).removesuffix('.mbtiles')
    size = os.path.getsize(a.mbtiles)
    os.makedirs(a.out_dir, exist_ok=True)
    # Old parts of this region would otherwise linger and be uploaded.
    for f in os.listdir(a.out_dir):
        if f == f'{rid}.mbtiles' or f.startswith(f'{rid}.mbtiles.part'):
            os.remove(os.path.join(a.out_dir, f))

    whole = hashlib.sha256()
    parts = []
    split = size > a.part_size
    with open(a.mbtiles, 'rb') as src:
        idx = 0
        while True:
            name = f'{rid}.mbtiles.part{idx + 1}' if split else f'{rid}.mbtiles'
            h = hashlib.sha256()
            written = 0
            limit = a.part_size if split else size
            with open(os.path.join(a.out_dir, name), 'wb') as dst:
                while written < limit:
                    chunk = src.read(min(8 << 20, limit - written))
                    if not chunk:
                        break
                    dst.write(chunk)
                    h.update(chunk)
                    whole.update(chunk)
                    written += len(chunk)
            if written == 0:
                os.remove(os.path.join(a.out_dir, name))
                break
            parts.append({'name': name, 'bytes': written, 'sha256': h.hexdigest()})
            print(f'  {name}: {written} bytes sha256 {h.hexdigest()}')
            idx += 1
            if not split:
                break
    assert sum(pt['bytes'] for pt in parts) == size

    pkg = {
        'id': rid,
        'name': meta['name'],
        'description': meta.get('description', ''),
        'attribution': meta.get('attribution', ''),
        'format': meta['format'],
        'bounds': [float(v) for v in meta['bounds'].split(',')],
        'minZoom': int(meta['minzoom']),
        'maxZoom': int(meta['maxzoom']),
        'updated': _updated(meta.get('version', '')),
        'tiles': meta['_tiles'],
        'bytes': size,
        'sha256': whole.hexdigest(),
        'parts': parts,
    }
    out = os.path.join(a.out_dir, f'{rid}.package.json')
    with open(out, 'w', encoding='utf-8') as f:
        json.dump(pkg, f, indent=2, ensure_ascii=False)
        f.write('\n')
    print(f'{rid}: {size} bytes in {len(parts)} part(s), sha256 {pkg["sha256"]} → {out}')


if __name__ == '__main__':
    sys.exit(main())
