# Park-zone builder image: the offline-map image (osmium + GDAL/OGR python3,
# scripts/offline_maps/Dockerfile) plus a Dart SDK for build_park_zones.dart.
# Built automatically by make_park_zones.(ps1|sh) as qth-park-zones:<version>;
# needs qth-offline-maps:1 (built by scripts/offline_maps/_docker.* on demand).
FROM dart:3.14.4-sdk AS dart

FROM qth-offline-maps:1
COPY --from=dart /usr/lib/dart /usr/lib/dart
ENV PATH=/usr/lib/dart/bin:$PATH \
    DART_SUPPRESS_ANALYTICS=true
