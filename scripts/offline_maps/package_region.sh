#!/usr/bin/env bash
# Prepares a rendered region for publishing: splits files > 1.9 GiB into parts,
# computes SHA-256 per part and for the whole file, copies everything to
# dist/offline-maps/release/ and adds/updates the region in catalog.json there
# (via tool/build_map_catalog.dart). Docker only; uses a local `dart` if present.
#
# Usage:
#   ./scripts/offline_maps/package_region.sh pl-mountains        # dist/offline-maps/pl-mountains.mbtiles
#   ./scripts/offline_maps/package_region.sh dist/offline-maps/my-area.mbtiles \
#         [--base-url https://github.com/Larhard/qth-dashboard/releases/download/offline-maps] \
#         [--part-size BYTES]
# Then upload dist/offline-maps/release/* — see docs/offline-maps.md ("Publish").
set -euo pipefail
source "$(dirname "$0")/_docker.sh"
DART_IMAGE="dart:3.14.4-sdk"

if [[ $# -lt 1 || "$1" == "-h" || "$1" == "--help" ]]; then sed -n '2,13p' "$0"; exit 1; fi
src="$1"; shift
[[ "$src" == *.mbtiles ]] || src="dist/offline-maps/$src.mbtiles"
src="${src#./}"
[[ -f "$REPO_DIR/$src" ]] || { echo "not found: $src (paths are relative to the repo root)"; exit 1; }

base_url=()
py_args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-url) base_url=(--base-url "$2"); shift 2 ;;
    --part-size) py_args+=(--part-size "$2"); shift 2 ;;
    *) echo "unknown option $1"; exit 1 ;;
  esac
done
out="dist/offline-maps/release"

ensure_image
docker_run python3 /repo/scripts/offline_maps/render/package_region.py "/repo/$src" --out-dir "/repo/$out" "${py_args[@]}"
id="$(basename "$src" .mbtiles)"
pkg="$out/$id.package.json"

cat_args=(--package "$pkg" --catalog "$out/catalog.json" --regions scripts/offline_maps/regions.json "${base_url[@]}")
if command -v dart >/dev/null 2>&1; then
  (cd "$REPO_DIR" && dart tool/build_map_catalog.dart "${cat_args[@]}")
else
  user_args=(); [[ "$(uname -s)" == "Linux" ]] && user_args=(--user "$(id -u):$(id -g)")
  docker run --rm "${user_args[@]}" -e HOME=/tmp -v "$(host_path "$REPO_DIR"):/repo" -w /repo "$DART_IMAGE" \
    dart tool/build_map_catalog.dart "${cat_args[@]}"
fi
echo "Ready to upload: $out/ (catalog.json + $id.mbtiles[.partN])"
