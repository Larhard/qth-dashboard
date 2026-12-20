#!/usr/bin/env python3
"""Quick check of a rendered MBTiles file (runs in the qth-offline-maps image).

Prints the metadata and tile counts per zoom, verifies the tile rows use the
TMS scheme (MBTiles spec), and writes a few preview tiles around a point (or
the centre) to --out as z_x_y.<ext> (XYZ numbering, viewable in any image
viewer), plus one stitched 3x3 mosaic per zoom (PNG) when Pillow/Qt is available.

Usage: inspect_mbtiles.py FILE.mbtiles [--at LAT,LON] [--zooms 12,15] [--out DIR]
"""
import argparse
import math
import os
import sqlite3


def xyz(lat, lon, z):
    n = 1 << z
    x = int((lon + 180) / 360 * n)
    y = int((1 - math.asinh(math.tan(math.radians(lat))) / math.pi) / 2 * n)
    return x, y


def main():
    p = argparse.ArgumentParser()
    p.add_argument('mbtiles')
    p.add_argument('--at', help='LAT,LON for the preview (default: metadata center)')
    p.add_argument('--zooms', help='comma list (default: min, middle, max)')
    p.add_argument('--out', help='directory for preview tiles (default: <file>_preview)')
    a = p.parse_args()

    db = sqlite3.connect(f'file:{a.mbtiles}?mode=ro', uri=True)
    meta = dict(db.execute('SELECT name, value FROM metadata').fetchall())
    print('metadata:')
    for k in sorted(meta):
        print(f'  {k} = {meta[k]}')
    rows = db.execute('SELECT zoom_level, COUNT(*), SUM(LENGTH(tile_data)), MIN(tile_row), MAX(tile_row) '
                      'FROM tiles GROUP BY zoom_level ORDER BY zoom_level').fetchall()
    print('tiles:')
    for z, n, b, rmin, rmax in rows:
        print(f'  z{z:<2} {n:>8} tiles {b / 1e6:9.1f} MB  avg {b / n / 1e3:5.1f} kB  rows {rmin}..{rmax}')
    print(f'file size: {os.path.getsize(a.mbtiles) / 1e6:.1f} MB')

    if a.at:
        lat, lon = (float(v) for v in a.at.split(','))
    else:
        c = meta.get('center', '').split(',')
        lon, lat = float(c[0]), float(c[1])
    zooms = [int(v) for v in a.zooms.split(',')] if a.zooms else \
        sorted({rows[0][0], rows[len(rows) // 2][0], rows[-1][0]})

    # Scheme check: the tile containing (lat, lon) must be found under its TMS row.
    z = rows[-1][0]
    x, y = xyz(lat, lon, z)
    tms = (1 << z) - 1 - y
    hit = db.execute('SELECT 1 FROM tiles WHERE zoom_level=? AND tile_column=? AND tile_row=?', (z, x, tms)).fetchone()
    print(f'TMS row check at z{z}: {"OK" if hit else "NOT FOUND (wrong scheme or point outside the file)"}')

    out = a.out or os.path.splitext(a.mbtiles)[0] + '_preview'
    os.makedirs(out, exist_ok=True)
    ext = 'jpg' if meta.get('format') == 'jpg' else 'png'
    for z in zooms:
        cx, cy = xyz(lat, lon, z)
        tiles = {}
        for dy in (-1, 0, 1):
            for dx in (-1, 0, 1):
                r = db.execute('SELECT tile_data FROM tiles WHERE zoom_level=? AND tile_column=? AND tile_row=?',
                               (z, cx + dx, (1 << z) - 1 - (cy + dy))).fetchone()
                if r:
                    tiles[(dx, dy)] = r[0]
                    with open(os.path.join(out, f'{z}_{cx + dx}_{cy + dy}.{ext}'), 'wb') as f:
                        f.write(r[0])
        mosaic(tiles, os.path.join(out, f'mosaic_z{z}.png'))
        print(f'z{z}: {len(tiles)}/9 tiles around {lat:.4f},{lon:.4f} → {out}')
    db.close()


def mosaic(tiles, path):
    try:
        from qgis.PyQt.QtGui import QImage, QPainter, QColor
    except ImportError:
        return
    img = QImage(768, 768, QImage.Format_RGB32)
    img.fill(QColor('#ff00ff'))  # magenta = missing tile
    p = QPainter(img)
    for (dx, dy), data in tiles.items():
        t = QImage()
        t.loadFromData(data)
        p.drawImage((dx + 1) * 256, (dy + 1) * 256, t)
    p.end()
    img.save(path)


if __name__ == '__main__':
    main()
