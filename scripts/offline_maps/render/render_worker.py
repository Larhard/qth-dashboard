#!/usr/bin/env python3
"""Renders a batch of jobs into MBTiles files (one process per worker,
started in parallel by make_region.py; QGIS start-up is paid once per batch).

Usage: render_worker.py BATCH.json
BATCH.json: {"project", "format": "jpg"|"png", "quality", "background",
             "jobs": [{"zoom", "bbox": [W,S,E,N], "out"}]}
"""
import json
import os
import sys

sys.path.append('/usr/share/qgis/python/plugins')  # 'processing' plugin
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from qgis.core import QgsApplication, QgsProject  # noqa: E402


def main():
    with open(sys.argv[1]) as f:
        spec = json.load(f)
    app = QgsApplication([], False)
    app.initQgis()
    import style
    style.configure_qgis()
    try:
        from qgis.analysis import QgsNativeAlgorithms
        import processing
        from processing.core.Processing import Processing
        Processing.initialize()
        QgsApplication.processingRegistry().addProvider(QgsNativeAlgorithms())
        if not QgsProject.instance().read(spec['project']):
            raise SystemExit(f'cannot read {spec["project"]}')
        for job in spec['jobs']:
            w, s, e, n = job['bbox']
            processing.run('native:tilesxyzmbtiles', {
                'EXTENT': f'{w},{e},{s},{n} [EPSG:4326]',
                'ZOOM_MIN': job['zoom'],
                'ZOOM_MAX': job['zoom'],
                'DPI': 96,
                'BACKGROUND_COLOR': spec['background'],
                'ANTIALIAS': True,
                'TILE_FORMAT': 1 if spec['format'] == 'jpg' else 0,
                'QUALITY': int(spec['quality']),
                'METATILESIZE': 4,  # keep in sync with METATILE in make_region.py
                'OUTPUT_FILE': job['out'],
            })
    finally:
        app.exitQgis()


if __name__ == '__main__':
    main()
