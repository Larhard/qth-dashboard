# Offline-map renderer image: QGIS (PyQGIS + qgis_process + GDAL) plus osmium.
# Built automatically by make_region.(ps1|sh) as qth-offline-maps:<IMAGE_VERSION>.
# Base tag is pinned (QGIS 3.44 LTR on Ubuntu 24.04); bump deliberately and
# re-check a sample region after doing so.
FROM qgis/qgis:3.44.16-noble

RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        osmium-tool ca-certificates \
 && rm -rf /var/lib/apt/lists/*

ENV QT_QPA_PLATFORM=offscreen \
    XDG_RUNTIME_DIR=/tmp/runtime \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# Mount point of the cache volume; world-writable so `docker run --user` works
# on Linux (a new named volume inherits these permissions).
RUN mkdir -p /cache && chmod 1777 /cache
