#!/usr/bin/env bash
# Cuts a release: bumps the version, builds a release APK, and writes a
# version-stamped copy to dist/.
#
# Usage:  ./scripts/release.sh [major|minor|patch|build]   (default: build)
#
# Output: dist/qth_dashboard-vX.Y.Z+B.apk
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"

# 1. Bump the single source of truth.
bash "$here/bump.sh" "${1:-build}"

# 2. Read back the new version.
line=$(grep -E '^version: ' "$root/pubspec.yaml")
ver=$(echo "$line" | sed -E 's/^version: ([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+).*/\1/')
bld=$(echo "$line" | sed -E 's/^version: ([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+).*/\2/')

# 3. Refresh the bundled ham-radio reference lists (best effort: on failure the
#    previous files are kept and the build continues). SKIP_REFS=1 skips it.
cd "$root"
if [ "${SKIP_REFS:-0}" != "1" ]; then
  # Lists fetched less than 7 days ago are kept; FORCE_REFS=1 fetches all.
  age=(--max-age-days 7); [ "${FORCE_REFS:-0}" = "1" ] && age=()
  dart run tool/fetch_refs.dart ${age[@]+"${age[@]}"} || echo "WARNING: some reference lists failed to update — previous data kept." >&2
fi
# Bundled worldwide playground table (assets/refs/playground.tsv): refresh
# countries older than 80 days, rebuild from the per-country cache. Best effort:
# on failure the previous file is kept. SKIP_PLAYGROUNDS=1 skips it;
# PLAYGROUNDS_CACHE_ONLY=1 rebuilds from the cache offline.
if [ "${SKIP_PLAYGROUNDS:-0}" != "1" ]; then
  if [ "${PLAYGROUNDS_CACHE_ONLY:-0}" = "1" ]; then pg=(--cache-only); else pg=(--max-age-days 80); fi
  dart run tool/fetch_playgrounds.dart --pack world "${pg[@]}" || echo "WARNING: playground data not refreshed — previous file kept." >&2
fi

# 4. Build the release APK and stamp the output filename.
# One sideloadable APK for real phones (ARM only): x86_64 is emulator-only and
# added ~23 MB. Debug builds and `flutter run` still cover emulators.
# Optional default catalogue URL baked into the build (e.g. your VPS): QTH_CATALOG_URL=...
flutter build apk --release --target-platform android-arm,android-arm64 ${QTH_CATALOG_URL:+--dart-define=QTH_CATALOG_URL=$QTH_CATALOG_URL}
mkdir -p dist
cp build/app/outputs/flutter-apk/app-release.apk "dist/qth_dashboard-v${ver}+${bld}.apk"
echo ""
echo "Release ready: dist/qth_dashboard-v${ver}+${bld}.apk"
