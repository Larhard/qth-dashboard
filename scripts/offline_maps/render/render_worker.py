#!/usr/bin/env python3
"""Renders one strip of a region into an MBTiles file (one process per strip,
started in parallel by make_region.py).

Usage: render_worker.py PROJECT.qgz W,S,E,N MINZOOM MAXZOOM jpg|png QUALITY BG_COLOR OUT.mbtiles
"""
import sys

sys.path.append('/usr/share/qgis/python/plugins')  # 'processing' plugin

from qgis.core import QgsApplication, QgsProject


def main():
    project, bbox, zmin, zmax, fmt, quality, bg, out = sys.argv[1:9]
    w, s, e, n = (float(v) for v in bbox.split(','))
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
        if not QgsProject.instance().read(project):
            raise SystemExit(f'cannot read {project}')
        processing.run('native:tilesxyzmbtiles', {
            'EXTENT': f'{w},{e},{s},{n} [EPSG:4326]',
            'ZOOM_MIN': int(zmin),
            'ZOOM_MAX': int(zmax),
            'DPI': 96,
            'BACKGROUND_COLOR': bg,
            'ANTIALIAS': True,
            'TILE_FORMAT': 1 if fmt == 'jpg' else 0,
            'QUALITY': int(quality),
            'METATILESIZE': 4,
            'OUTPUT_FILE': out,
        })
    finally:
        app.exitQgis()


if __name__ == '__main__':
    main()
