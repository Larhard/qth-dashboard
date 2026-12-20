#!/usr/bin/env bash
# Precomputes summit activation zones from Copernicus GLO-30 in the
# qth-offline-maps Docker image and writes assets/zones/. See docs/summit-zones.md
# and make_zones.ps1 for the options. `make_zones.sh test` runs the Python tests.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
IMAGE=qth-offline-maps:1
CACHE="${QTH_MAPS_CACHE:-qth-offline-maps-cache}"
if ! docker image inspect "$IMAGE" >/dev/null 2>&1 || [ "${QTH_MAPS_REBUILD:-}" = 1 ]; then
  docker build -t "$IMAGE" "$REPO/scripts/offline_maps"
fi
REPO_MOUNT="$REPO"
if command -v cygpath >/dev/null 2>&1; then REPO_MOUNT="$(cygpath -w "$REPO")"; fi
USER_ARGS=()
if [ "$(uname -s)" = Linux ]; then USER_ARGS=(--user "$(id -u):$(id -g)"); fi
run() {
  MSYS_NO_PATHCONV=1 docker run --rm "${USER_ARGS[@]}" -e HOME=/tmp \
    -v "$REPO_MOUNT:/repo" -v "$CACHE:/cache" -w /repo "$IMAGE" "$@"
}
if [ "${1:-}" = test ]; then
  run python3 -m pytest -q -p no:cacheprovider /repo/tool/summit_zones
else
  run python3 /repo/tool/summit_zones/make_zones.py "$@"
fi
