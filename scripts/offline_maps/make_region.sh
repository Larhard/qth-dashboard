#!/usr/bin/env bash
# Renders an offline-map region to a raster MBTiles file using Docker only
# (QGIS + GDAL + osmium inside the qth-offline-maps image). See docs/offline-maps.md.
#
# Usage:
#   ./scripts/offline_maps/make_region.sh pl-mountains              # region id from regions.json
#   ./scripts/offline_maps/make_region.sh 19.90,49.20,20.04,49.29 --minzoom 10 --maxzoom 15 \
#         --extracts europe/poland/malopolskie,europe/slovakia --id my-area
#   ./scripts/offline_maps/make_region.sh pl-country --estimate      # tile count only
# Options (passed to render/make_region.py): --minzoom N --maxzoom N --format jpg|png
#   --out dist/offline-maps/x.mbtiles --threads N --refresh --sea --estimate
# Env: QTH_MAPS_CACHE (host cache dir; default: Docker volume qth-offline-maps-cache),
#      QTH_MAPS_REBUILD=1 (rebuild the image).
# Output defaults to dist/offline-maps/<id>.mbtiles. Re-running reuses cached downloads and steps.
set -euo pipefail
source "$(dirname "$0")/_docker.sh"

if [[ $# -lt 1 || "$1" == "-h" || "$1" == "--help" ]]; then
  sed -n "2,16p" "$0"; exit 1
fi
target="$1"; shift
if [[ "$target" =~ ^-?[0-9.]+,-?[0-9.]+,-?[0-9.]+,-?[0-9.]+$ ]]; then sel=(--bbox "$target"); else sel=(--region "$target"); fi

args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) # make a host path relative to the repo usable inside the container
      args+=(--out "/repo/${2#./}"); shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done

ensure_image
start=$(date +%s)
docker_run python3 /repo/scripts/offline_maps/render/make_region.py "${sel[@]}" "${args[@]}"
echo "Total wall time: $(( $(date +%s) - start )) s"
