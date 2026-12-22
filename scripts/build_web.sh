#!/usr/bin/env bash
# Builds the QTH Planner web app (PC browsers: Windows / Linux) into build/web.
#
# Usage:  ./scripts/build_web.sh [--base-href /path/] [--local-canvaskit]
#
# --base-href        needed only when the site is served from a sub-path,
#                    e.g. https://example.org/qth/  ->  --base-href /qth/
# --local-canvaskit  serve CanvasKit (the renderer's WebAssembly) from the site
#                    itself instead of Google's CDN (www.gstatic.com); used by
#                    deploy/deploy.sh and matches deploy/nginx/qth.conf's CSP.
#
# The output is a static site: copy build/web to any static host. It includes
# offline_manifest.json + qth_sw.js (tool/web_offline_manifest.dart) for the
# planner's "Make available offline…" (https only).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
base_href="/"
cdn_args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-href) base_href="${2:?--base-href needs a value like /qth/}"; shift 2 ;;
    --local-canvaskit) cdn_args=(--no-web-resources-cdn); shift ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done
[[ "$base_href" == /* && "$base_href" == */ ]] || { echo "--base-href must start and end with /" >&2; exit 1; }

cd "$root"
# `--base-href=/x/` as ONE argument, excluded from Git Bash's path conversion
# (otherwise MSYS turns "/" into "C:/Program Files/Git/").
MSYS2_ARG_CONV_EXCL='--base-href=' \
  flutter build web --release -t lib/main_planner.dart "--base-href=$base_href" ${cdn_args[@]+"${cdn_args[@]}"}
# Offline mode (docs/hosting.md §3.2): list the build's files and stamp the
# service worker's version. Fails (exit 1) when the build is not usable offline.
dart tool/web_offline_manifest.dart build/web

cat <<MSG

Built: $root/build/web
Serve it locally, then open http://localhost:8080/ :
  python3 -m http.server -d build/web 8080
It is a static site: copy build/web to any static web host (base href: $base_href),
or deploy it to your own server with deploy/deploy.sh (docs/hosting.md).
Map tiles come from OpenStreetMap / OpenTopoMap (online, interactive use only).
Reference lists are the ones bundled at build time: rebuild to update them.
MSG
