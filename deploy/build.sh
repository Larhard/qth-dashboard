#!/usr/bin/env bash
# Builds the QTH Planner (web) into a self-contained deploy bundle. No ssh, no
# network to your server: run it whenever you like, then upload the bundle
# later with deploy/upload.sh (the only step that may ask for your ssh key's
# passphrase). deploy/deploy.sh --web runs both in one go. docs/hosting.md §3.
#
# Usage:
#   deploy/build.sh [--base-href PATH] [--skip-build] [--out-dir DIR] [--keep-bundles N] [--dry-run]
#
#   --base-href PATH    base href (default /)
#   --skip-build        bundle the existing build/web as it is (no flutter build)
#   --out-dir DIR       where bundles go (default dist/deploy; gitignored)
#   --keep-bundles N    bundles kept in --out-dir, newest first (default 3)
#   --dry-run           print the steps; build and write nothing
#
# Steps: scripts/build_web.sh --local-canvaskit; the CSP checks against
# deploy/nginx/qth.conf (CanvasKit location, inline-script hashes; warnings);
# dart tool/web_offline_manifest.dart (refuses a build unusable offline);
# web.tgz (without *.symbols) and its SHA-256.
#
# Output: <out-dir>/web-<UTC yyyymmdd-HHMMSS>/ with web.tgz and bundle.json
# (format, built_utc, commit, dirty, version, base_href, local_canvaskit,
# sha256, tgz_bytes, web_bytes), and <out-dir>/LATEST (the newest bundle's
# directory name). The same format as deploy\build.ps1.
set -euo pipefail

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
base_href="/"; skip_build=0; out_dir="dist/deploy"; keep_bundles=3; dry=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-href) base_href="${2:?}"; shift 2 ;;
    --skip-build) skip_build=1; shift ;;
    --out-dir) out_dir="${2:?}"; shift 2 ;;
    --keep-bundles) keep_bundles="${2:?}"; shift 2 ;;
    --dry-run) dry=1; shift ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done
[[ "$base_href" == /* && "$base_href" == */ ]] || { echo "--base-href must start and end with /" >&2; exit 1; }
[[ "$keep_bundles" =~ ^[1-9][0-9]*$ ]] || { echo "--keep-bundles must be a positive number" >&2; exit 1; }
[[ "$out_dir" == /* ]] || out_dir="$root_dir/$out_dir"
web="$root_dir/build/web"
sha256_of() { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -d' ' -f1; }

# ── 1. Build ─────────────────────────────────────────────────────────────────
if [[ $skip_build -eq 0 ]]; then
  echo "+ $root_dir/scripts/build_web.sh --base-href $base_href --local-canvaskit"
  [[ $dry -eq 1 ]] || bash "$root_dir/scripts/build_web.sh" --base-href "$base_href" --local-canvaskit
fi
[[ $dry -eq 1 || -f "$web/index.html" ]] || { echo "No build at $web (run without --skip-build)." >&2; exit 1; }

# ── 2. Checks against the server's CSP (warnings) ───────────────────────────
local_canvaskit=true
if [[ -f "$web/index.html" ]]; then
  if grep -q 'gstatic.com/flutter-canvaskit' "$web/flutter_bootstrap.js" 2>/dev/null &&
     ! grep -q '"useLocalCanvasKit":true' "$web/flutter_bootstrap.js"; then
    local_canvaskit=false
    echo "WARNING: this build loads CanvasKit from www.gstatic.com, which deploy/nginx/qth.conf's CSP" >&2
    echo "         blocks. Rebuild with scripts/build_web.sh --local-canvaskit (drop --skip-build)." >&2
  fi
  # Every inline <script> of index.html must be allowed by a CSP hash.
  perl -MDigest::SHA=sha256_base64 -0777 -ne \
    'while (/<script>(.*?)<\/script>/sg) { my $h = sha256_base64($1); $h .= "=" x ((4 - length($h) % 4) % 4); print "$h\n"; }' \
    "$web/index.html" | while IFS= read -r h; do
      if ! grep -qF "'sha256-$h'" "$root_dir/deploy/nginx/qth.conf"; then
        echo "WARNING: index.html has an inline script whose hash is not in deploy/nginx/qth.conf's" >&2
        echo "         Content-Security-Policy: add 'sha256-$h' to script-src (on the server too)." >&2
      fi
    done
fi

# ── 3. Offline mode ──────────────────────────────────────────────────────────
# offline_manifest.json + the stamped qth_sw.js must describe exactly this
# build (also after --skip-build or a hand-edited build/web; docs/hosting.md
# §3.2). Idempotent; refuses a build unusable offline.
echo "+ dart tool/web_offline_manifest.dart $web"
if [[ $dry -eq 0 ]]; then
  (cd "$root_dir" && dart tool/web_offline_manifest.dart "$web") ||
    { echo "Offline manifest failed (see above): no bundle written." >&2; exit 1; }
fi

# ── 4. Pack ──────────────────────────────────────────────────────────────────
ts="$(date -u +%Y%m%d-%H%M%S)"
built="${ts:0:4}-${ts:4:2}-${ts:6:2}T${ts:9:2}:${ts:11:2}:${ts:13:2}Z"
name="web-$ts"
dir="$out_dir/$name"
echo "Packing $web -> $dir/web.tgz"
if [[ $dry -eq 1 ]]; then echo "(dry run: nothing was built or written)"; exit 0; fi
[[ ! -e "$dir" ]] || { echo "$dir already exists (two builds in the same second?): run again." >&2; exit 1; }
part="$dir.part"
rm -rf "$part"; mkdir -p "$part"
trap 'rm -rf "$part"' EXIT
tar -czf "$part/web.tgz" --exclude='*.symbols' -C "$web" .
web_bytes="$(find "$web" -type f ! -name '*.symbols' -exec wc -c {} + | awk '$2 != "total" { s += $1 } END { print s + 0 }')"
(( web_bytes > 0 )) || { echo "build/web is empty." >&2; exit 1; }
tgz_bytes="$(wc -c < "$part/web.tgz" | tr -d ' ')"
commit="$(git -C "$root_dir" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
dirty=null
if st="$(git -C "$root_dir" status --porcelain --untracked-files=no 2>/dev/null)"; then
  if [[ -n "$st" ]]; then dirty=true; else dirty=false; fi
fi
version="$(sed -n 's/^version:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$root_dir/pubspec.yaml" | head -n 1)"
sha="$(sha256_of "$part/web.tgz")"
cat > "$part/bundle.json" <<JSON
{
    "format": 1,
    "kind": "qth-web",
    "built_utc": "$built",
    "commit": "$commit",
    "dirty": $dirty,
    "version": "${version:-unknown}",
    "base_href": "$base_href",
    "local_canvaskit": $local_canvaskit,
    "sha256": "$sha",
    "tgz_bytes": $tgz_bytes,
    "web_bytes": $web_bytes
}
JSON
mv "$part" "$dir"
trap - EXIT
echo "$name" > "$out_dir/LATEST"

# Older bundles (names sort by time); unfinished *.part directories too.
rm -rf "$out_dir"/web-*.part
find "$out_dir" -mindepth 1 -maxdepth 1 -type d -name 'web-[0-9]*' ! -name '*.part' | sort -r |
  tail -n +"$(( keep_bundles + 1 ))" | while IFS= read -r old; do rm -rf -- "$old"; echo "removed old bundle ${old##*/}"; done

echo
echo "Bundle: $dir"
echo "  version ${version:-unknown}, commit $commit$([[ $dirty == true ]] && echo ' (with uncommitted changes)'), web.tgz $(( tgz_bytes / 1048576 )) MB, sha256 $sha"
echo "Upload it when you are ready (the only step that uses ssh):"
echo "  deploy/upload.sh --host USER@HOST            # takes the latest bundle"
echo "  deploy/upload.sh --host USER@HOST --bundle $dir"
