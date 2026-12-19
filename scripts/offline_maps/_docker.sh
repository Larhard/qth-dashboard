#!/usr/bin/env bash
# Shared helper for the offline-map scripts: builds the renderer image when
# needed and runs a command in it with the repo mounted at /repo and the
# download/work cache at /cache. Sourced by make_region.sh / package_region.sh.
set -euo pipefail

IMAGE="qth-offline-maps:1"   # bump together with scripts/offline_maps/Dockerfile
MAPS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$MAPS_DIR/../.." && pwd)"
# Downloads + work files live in a Docker volume by default (fast on every OS;
# SQLite on a Windows bind mount is ~50x slower). Set QTH_MAPS_CACHE to a host
# directory to keep them there instead (fine on Linux).
CACHE_VOLUME="qth-offline-maps-cache"
CACHE_DIR="${QTH_MAPS_CACHE:-}"
[[ -n "$CACHE_DIR" ]] && mkdir -p "$CACHE_DIR"

# Docker on Windows (Git Bash) needs Windows paths and no MSYS path mangling.
host_path() { (cd "$1" && (pwd -W 2>/dev/null || pwd)); }
export MSYS_NO_PATHCONV=1

cache_mount() { if [[ -n "$CACHE_DIR" ]]; then host_path "$CACHE_DIR"; else echo "$CACHE_VOLUME"; fi; }

ensure_image() {
  if [[ "${QTH_MAPS_REBUILD:-0}" == "1" ]] || ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "Building Docker image $IMAGE (first run downloads ~2.6 GB) ..."
    docker build -t "$IMAGE" "$(host_path "$MAPS_DIR")"
  fi
}

docker_run() {
  local user_args=()
  # On Linux run as the calling user so outputs are not owned by root.
  if [[ "$(uname -s)" == "Linux" ]]; then user_args=(--user "$(id -u):$(id -g)"); fi
  docker run --rm "${user_args[@]}" -e HOME=/tmp \
    -v "$(host_path "$REPO_DIR"):/repo" -v "$(cache_mount):/cache" \
    -w /repo "$IMAGE" "$@"
}
