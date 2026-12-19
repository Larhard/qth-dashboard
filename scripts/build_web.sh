#!/usr/bin/env bash
# Builds the QTH Planner web app (PC browsers: Windows / Linux) into build/web.
#
# Usage:  ./scripts/build_web.sh [--base-href /path/]
#
# --base-href  needed only when the site is served from a sub-path,
#              e.g. https://example.org/qth/  ->  --base-href /qth/
#
# The output is a static site: copy build/web to any static host.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
base_href="/"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-href) base_href="${2:?--base-href needs a value like /qth/}"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done
[[ "$base_href" == /* && "$base_href" == */ ]] || { echo "--base-href must start and end with /" >&2; exit 1; }

cd "$root"
flutter build web --release -t lib/main_planner.dart --base-href "$base_href"

cat <<MSG

Built: $root/build/web
Serve it locally, then open http://localhost:8080/ :
  python3 -m http.server -d build/web 8080
It is a static site: copy build/web to any static web host (base href: $base_href).
Map tiles come from OpenStreetMap / OpenTopoMap (online, interactive use only).
Reference lists are the ones bundled at build time: rebuild to update them.
MSG
