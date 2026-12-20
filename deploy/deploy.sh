#!/usr/bin/env bash
# Deploys the QTH Planner (web) and/or offline map / POI packs to your own
# server over ssh. Server setup and nginx config: docs/hosting.md,
# deploy/nginx/qth.conf.
#
# Usage:
#   deploy/deploy.sh --host USER@HOST [--web] [--maps [DIR]] [options]
#
#   --host USER@HOST   ssh destination (or env QTH_DEPLOY_HOST). Use an ssh key
#                      (ssh-agent / ~/.ssh/config); this script stores no
#                      credentials.
#   --port N           ssh port (or env QTH_DEPLOY_PORT; default 22)
#   --identity FILE    ssh private key file (or env QTH_DEPLOY_IDENTITY)
#   --ssh-option OPT   extra `ssh -o OPT` (repeatable), e.g. StrictHostKeyChecking=accept-new
#   --root DIR         remote root (or env QTH_DEPLOY_ROOT; default /var/www/qth)
#   --web              build the planner and switch <root>/web to it atomically
#   --skip-build       with --web: deploy the existing build/web as it is
#   --base-href PATH   with --web: base href (default /)
#   --keep N           with --web: web releases kept on the server (default 2)
#   --maps [DIR]       upload packs from DIR (default dist/offline-maps/release):
#                      every file except catalog.json and *.package.json goes
#                      to <root>/maps/<subdir>/ (files of the same size already
#                      there are skipped); catalog.json goes LAST, atomically,
#                      to <root>/maps/catalog.json.
#   --subdir PATH      with --maps: remote sub-directory for the pack files,
#                      e.g. v/2026-12-20 (match package_region --base-url)
#   --verify           with --maps: compare SHA-256 of the uploaded files
#   --catalog-only     with --maps: upload only catalog.json (map files live on
#                      GitHub Releases or elsewhere; the recommended small-VPS setup)
#   --prune-maps       with --maps: after publishing, delete offline-MAP files
#                      under <root>/maps/v/ that catalog.json no longer lists
#                      (keeps one map version: for small disks). POI packs
#                      are never touched (their refresh tool retires them).
#   --min-free-mb N    refuse to upload if the server would have less than
#                      N MB free afterwards (default 1024)
#   --dry-run          print what would be done, change nothing
#
# Examples:
#   deploy/deploy.sh --host deploy@qth.example.org --web
#   deploy/deploy.sh --host deploy@qth.example.org --maps --subdir v/2026-12-20 --verify
#   deploy/deploy.sh --host deploy@qth.example.org --maps --catalog-only   # maps on GitHub
set -euo pipefail

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
host="${QTH_DEPLOY_HOST:-}"
port="${QTH_DEPLOY_PORT:-22}"
remote_root="${QTH_DEPLOY_ROOT:-/var/www/qth}"
identity="${QTH_DEPLOY_IDENTITY:-}"
extra_opts=()
do_web=0; do_maps=0; skip_build=0; verify=0; dry=0
base_href="/"; keep=2; prune_maps=0; catalog_only=0; min_free_mb=1024; maps_dir="dist/offline-maps/release"; subdir=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) host="${2:?}"; shift 2 ;;
    --port) port="${2:?}"; shift 2 ;;
    --root) remote_root="${2:?}"; shift 2 ;;
    --identity) identity="${2:?}"; shift 2 ;;
    --ssh-option) extra_opts+=(-o "${2:?}"); shift 2 ;;
    --web) do_web=1; shift ;;
    --skip-build) skip_build=1; shift ;;
    --base-href) base_href="${2:?}"; shift 2 ;;
    --keep) keep="${2:?}"; shift 2 ;;
    --maps) do_maps=1
            if [[ $# -gt 1 && "$2" != --* ]]; then maps_dir="$2"; shift; fi
            shift ;;
    --subdir) subdir="${2:?}"; shift 2 ;;
    --verify) verify=1; shift ;;
    --prune-maps) prune_maps=1; shift ;;
    --catalog-only) catalog_only=1; shift ;;
    --min-free-mb) min_free_mb="${2:?}"; shift 2 ;;
    --dry-run) dry=1; shift ;;
    -h|--help) sed -n '2,45p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done

[[ -n "$host" ]] || { echo "Missing --host USER@HOST (or QTH_DEPLOY_HOST)." >&2; exit 1; }
[[ $do_web -eq 1 || $do_maps -eq 1 ]] || { echo "Nothing to do: give --web and/or --maps." >&2; exit 1; }
[[ "$keep" =~ ^[1-9][0-9]*$ ]] || { echo "--keep must be a positive number" >&2; exit 1; }
[[ "$min_free_mb" =~ ^[0-9]+$ ]] || { echo "--min-free-mb must be a number" >&2; exit 1; }
[[ "$remote_root" == /* && "$remote_root" != *" "* ]] || { echo "--root must be an absolute path without spaces" >&2; exit 1; }
subdir="${subdir#/}"; subdir="${subdir%/}"
[[ "$subdir" != *..* && "$subdir" != *" "* ]] || { echo "--subdir must not contain '..' or spaces" >&2; exit 1; }

ssh_opts=(-p "$port")
scp_opts=(-P "$port" -q)
if [[ -n "$identity" ]]; then ssh_opts+=(-i "$identity"); scp_opts+=(-i "$identity"); fi
if [[ ${#extra_opts[@]} -gt 0 ]]; then ssh_opts+=("${extra_opts[@]}"); scp_opts+=("${extra_opts[@]}"); fi

run() {  # prints the command; runs it unless --dry-run
  echo "+ $*"
  [[ $dry -eq 1 ]] || "$@"
}
check_space() {  # $1 = bytes about to be uploaded; aborts if the server would get too full
  [[ $dry -eq 0 && $1 -gt 0 ]] || return 0
  local free
  free="$(ssh "${ssh_opts[@]}" "$host" bash "$remote_root/.deploy/qth-remote.sh" disk-free "$remote_root" | head -n 1)"
  local need=$(( $1 + min_free_mb * 1024 * 1024 ))
  echo "Server: $(( free / 1048576 )) MB free; this upload: $(( $1 / 1048576 )) MB (+ ${min_free_mb} MB kept free)."
  if (( free < need )); then
    echo "Not enough disk space on the server — nothing uploaded. Free space (e.g. --prune-maps on an" >&2
    echo "earlier run, or delete old maps/v/<date>/ directories) or lower --min-free-mb." >&2
    exit 1
  fi
}
remote() {  # remote helper call
  run ssh "${ssh_opts[@]}" "$host" bash "$remote_root/.deploy/qth-remote.sh" "$@"
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# The helper is copied with LF line endings (a Windows checkout may have CRLF).
tr -d '\r' < "$root_dir/deploy/qth-remote.sh" > "$tmp/qth-remote.sh"
run ssh "${ssh_opts[@]}" "$host" "mkdir -p '$remote_root/.deploy' '$remote_root/releases' '$remote_root/maps'"
run scp "${scp_opts[@]}" "$tmp/qth-remote.sh" "$host:$remote_root/.deploy/qth-remote.sh"

# ── Web planner ──────────────────────────────────────────────────────────────
if [[ $do_web -eq 1 ]]; then
  web="$root_dir/build/web"
  if [[ $skip_build -eq 0 ]]; then
    run "$root_dir/scripts/build_web.sh" --base-href "$base_href" --local-canvaskit
  fi
  if [[ $dry -eq 0 || -f "$web/index.html" ]]; then
    [[ -f "$web/index.html" ]] || { echo "No build at $web (run without --skip-build)." >&2; exit 1; }
    if grep -q 'gstatic.com/flutter-canvaskit' "$web/flutter_bootstrap.js" 2>/dev/null &&
       ! grep -q '"useLocalCanvasKit":true' "$web/flutter_bootstrap.js"; then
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
  stamp="$(date -u +%Y%m%d-%H%M%S)"
  echo "Packing $web ..."
  [[ $dry -eq 1 ]] || tar -czf "$tmp/web.tgz" --exclude='*.symbols' -C "$web" .
  # Unpacked size plus the .gz copies: roughly 1.5x the build.
  [[ $dry -eq 1 ]] || check_space $(( $(du -sk --exclude='*.symbols' "$web" | cut -f1) * 1536 ))
  run scp "${scp_opts[@]}" "$tmp/web.tgz" "$host:$remote_root/releases/web-$stamp.tgz"
  remote activate-web "$remote_root" "$stamp" "$keep"
fi

# ── Map / POI packs ──────────────────────────────────────────────────────────
if [[ $do_maps -eq 1 ]]; then
  [[ "$maps_dir" == /* ]] || maps_dir="$root_dir/$maps_dir"
  [[ -d "$maps_dir" ]] || { echo "No pack directory $maps_dir" >&2; exit 1; }
  dest="$remote_root/maps${subdir:+/$subdir}"
  prefix="${subdir:+$subdir/}"

  # Remote sizes: "<size> <path relative to maps/>".
  remote_list=""
  if [[ $dry -eq 0 ]]; then
    remote_list="$(ssh "${ssh_opts[@]}" "$host" bash "$remote_root/.deploy/qth-remote.sh" list-maps "$remote_root")"
  fi

  files=()
  while IFS= read -r f; do
    [[ "$f" != *" "* ]] || { echo "File names with spaces are not supported: $f" >&2; exit 1; }
    files+=("$f")
  done < <([[ $catalog_only -eq 1 ]] || { cd "$maps_dir" && find . -type f ! -name catalog.json ! -name '*.package.json' ! -name '.*' |
           sed 's|^\./||' | sort; })
  dirs=()
  for f in "${files[@]}"; do d="$(dirname "$f")"; [[ "$d" == . ]] || dirs+=("$prefix$d"); done
  [[ -z "$subdir" ]] || dirs+=("$subdir")
  [[ ${#dirs[@]} -eq 0 ]] || remote prepare-maps "$remote_root" "${dirs[@]}"

  todo=(); total=0
  for f in "${files[@]}"; do
    size="$(wc -c < "$maps_dir/$f" | tr -d ' ')"
    if grep -qxF "$size $prefix$f" <<< "$remote_list"; then
      echo "= $prefix$f (same size on the server, skipped)"
      continue
    fi
    todo+=("$f"); total=$(( total + size ))
  done
  check_space "$total"
  for f in ${todo[@]+"${todo[@]}"}; do
    run scp "${scp_opts[@]}" "$maps_dir/$f" "$host:$dest/$f"
  done

  if [[ $verify -eq 1 && ${#files[@]} -gt 0 ]]; then
    echo "Verifying SHA-256 on the server ..."
    rel=(); for f in "${files[@]}"; do rel+=("$prefix$f"); done
    if [[ $dry -eq 0 ]]; then
      theirs="$(ssh "${ssh_opts[@]}" "$host" bash "$remote_root/.deploy/qth-remote.sh" sha256 "$remote_root" "${rel[@]}")"
      bad=0
      for f in "${files[@]}"; do
        ours="$( (sha256sum "$maps_dir/$f" 2>/dev/null || shasum -a 256 "$maps_dir/$f") | cut -d' ' -f1)"
        if ! grep -qxF "$ours  $prefix$f" <<< "$theirs"; then echo "MISMATCH: $prefix$f" >&2; bad=1; fi
      done
      [[ $bad -eq 0 ]] || { echo "Upload damaged — catalog.json NOT published. Re-run to retry." >&2; exit 1; }
      echo "All ${#files[@]} files match."
    fi
  fi

  if [[ -f "$maps_dir/catalog.json" ]]; then
    run scp "${scp_opts[@]}" "$maps_dir/catalog.json" "$host:$remote_root/maps/.catalog.json.upload"
    remote publish-catalog "$remote_root"
    # Where do the catalogue's files point? (Absolute URLs: the server, GitHub, …)
    echo "catalog.json part URLs point to:"
    grep -o '"url"[[:space:]]*:[[:space:]]*"[^"]*"' "$maps_dir/catalog.json" | sed 's/.*"\([^"]*\)"$/\1/' |
      sed 's|/[^/]*$|/|' | sort | uniq -c | sed 's/^/  /'
  else
    echo "No catalog.json in $maps_dir: pack files uploaded, catalogue unchanged."
  fi
  if [[ $prune_maps -eq 1 ]]; then
    remote prune-maps "$remote_root"
  fi
fi

echo "Done."
[[ $dry -eq 0 ]] || echo "(dry run: nothing was changed)"
