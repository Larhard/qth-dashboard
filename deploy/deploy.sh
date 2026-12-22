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
#   --no-mux           don't share one ssh connection between the two steps
#                      (OpenSSH ControlMaster; on by default where it works)
#   --root DIR         remote root (or env QTH_DEPLOY_ROOT; default /home/qth)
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
#   --verify           with --maps: also check the SHA-256 of the files that
#                      were skipped (uploaded files are always checked)
#   --catalog-only     with --maps: upload only catalog.json (map files live on
#                      GitHub Releases or elsewhere; the recommended small-VPS setup)
#   --prune-maps       with --maps: after publishing, delete offline-MAP files
#                      under <root>/maps/v/ that catalog.json no longer lists
#                      (keeps one map version: for small disks). POI packs
#                      are never touched (their refresh tool retires them).
#   --min-free-mb N    refuse to upload if the server would have less than
#                      N MB free afterwards (default 1024)
#   --dry-run          print what would be done; no connection, nothing changed
#
# ssh connections (= key passphrase prompts without ssh-agent): one per deploy;
# two when pack files are uploaded (the first asks the server which files it
# already has), one again when the ssh connection is shared (see --no-mux).
# Everything goes in one tar stream; the server checks every file's SHA-256
# before anything goes live (deploy/qth-remote.sh apply).
#
# Examples:
#   deploy/deploy.sh --host qth@qth.example.org --web
#   deploy/deploy.sh --host qth@qth.example.org --maps --subdir v/2026-12-20 --verify
#   deploy/deploy.sh --host qth@qth.example.org --maps --catalog-only   # maps on GitHub
set -euo pipefail

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
host="${QTH_DEPLOY_HOST:-}"
port="${QTH_DEPLOY_PORT:-22}"
remote_root="${QTH_DEPLOY_ROOT:-/home/qth}"
identity="${QTH_DEPLOY_IDENTITY:-}"
extra_opts=()
do_web=0; do_maps=0; skip_build=0; verify=0; dry=0; mux=1
base_href="/"; keep=2; prune_maps=0; catalog_only=0; min_free_mb=1024; maps_dir="dist/offline-maps/release"; subdir=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) host="${2:?}"; shift 2 ;;
    --port) port="${2:?}"; shift 2 ;;
    --root) remote_root="${2:?}"; shift 2 ;;
    --identity) identity="${2:?}"; shift 2 ;;
    --ssh-option) extra_opts+=(-o "${2:?}"); shift 2 ;;
    --no-mux) mux=0; shift ;;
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
    -h|--help) sed -n '2,50p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done

[[ -n "$host" ]] || { echo "Missing --host USER@HOST (or QTH_DEPLOY_HOST)." >&2; exit 1; }
[[ $do_web -eq 1 || $do_maps -eq 1 ]] || { echo "Nothing to do: give --web and/or --maps." >&2; exit 1; }
[[ "$keep" =~ ^[1-9][0-9]*$ ]] || { echo "--keep must be a positive number" >&2; exit 1; }
[[ "$min_free_mb" =~ ^[0-9]+$ ]] || { echo "--min-free-mb must be a number" >&2; exit 1; }
[[ "$remote_root" =~ ^/[A-Za-z0-9._/-]*$ && "$remote_root" != *..* ]] ||
  { echo "--root must be an absolute path of letters, digits, . _ - and /" >&2; exit 1; }
subdir="${subdir#/}"; subdir="${subdir%/}"
[[ "$subdir" != *..* && "$subdir" != *" "* ]] || { echo "--subdir must not contain '..' or spaces" >&2; exit 1; }

tmp="$(mktemp -d)"
ctl=""
cleanup() {
  if [[ -n "$ctl" ]]; then
    ssh -o ControlPath="$ctl/%C" -O exit "${ssh_opts[@]}" "$host" >/dev/null 2>&1 || true
    rm -rf "$ctl"
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

ssh_opts=(-p "$port")
if [[ -n "$identity" ]]; then ssh_opts+=(-i "$identity"); fi
if [[ ${#extra_opts[@]} -gt 0 ]]; then ssh_opts+=("${extra_opts[@]}"); fi
# Share one authenticated connection between the two steps of a pack upload
# (one passphrase prompt). Not with Windows' MSYS/Cygwin ssh, where the
# control socket is unreliable; a short /tmp path keeps the socket name
# within the Unix limit (macOS $TMPDIR is long).
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) mux=0 ;; esac
if [[ $mux -eq 1 && $dry -eq 0 ]] && ctl="$(mktemp -d /tmp/qthd.XXXXXX 2>/dev/null)"; then
  ssh_opts+=(-o ControlMaster=auto -o "ControlPath=$ctl/%C" -o ControlPersist=60)
else
  ctl=""
fi

sha256_of() { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -d' ' -f1; }

# Every connection installs the helper (with LF line endings, as base64 in the
# command line, so stdin stays free for the upload) and runs one command.
helper_b64="$(tr -d '\r' < "$root_dir/deploy/qth-remote.sh" | base64 | tr -d '\n')"
helper="$remote_root/.deploy/qth-remote.sh"
remote_cmd() {  # $* = helper command line -> remote shell command
  printf 'umask 022 && mkdir -p %s/.deploy && echo %s | base64 -d > %s.$$ && mv -f %s.$$ %s && exec bash %s proto=2 %s' \
    "$remote_root" "$helper_b64" "$helper" "$helper" "$helper" "$helper" "$*"
}
show_remote() {  # prints a connection without the long helper text
  echo "+ ssh ${ssh_opts[*]} $host '<install $helper> && bash $helper $*'"
}

# ── Web planner (built and checked locally) ─────────────────────────────────
mkdir -p "$tmp/.qth-deploy"
manifest="$tmp/.qth-deploy/manifest"
echo "qth-deploy 1" > "$manifest"
payload=(.qth-deploy/manifest)   # paths under $tmp
need=0                            # bytes the server needs for this deploy
if [[ $do_web -eq 1 ]]; then
  web="$root_dir/build/web"
  if [[ $skip_build -eq 0 ]]; then
    echo "+ $root_dir/scripts/build_web.sh --base-href $base_href --local-canvaskit"
    [[ $dry -eq 1 ]] || "$root_dir/scripts/build_web.sh" --base-href "$base_href" --local-canvaskit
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
  # Offline mode (docs/hosting.md §3.2): offline_manifest.json + the stamped
  # qth_sw.js must describe exactly this build (also after --skip-build or a
  # hand-edited build/web). Idempotent; refuses a build unusable offline.
  echo "+ dart tool/web_offline_manifest.dart $web"
  if [[ $dry -eq 0 ]]; then
    (cd "$root_dir" && dart tool/web_offline_manifest.dart "$web") ||
      { echo "Offline manifest failed (see above): nothing deployed." >&2; exit 1; }
  fi
  stamp="$(date -u +%Y%m%d-%H%M%S)"
  echo "Packing $web ..."
  if [[ $dry -eq 0 ]]; then
    tar -czf "$tmp/.qth-deploy/web.tgz" --exclude='*.symbols' -C "$web" .
    # On the server: the .tgz, the unpacked build and its .gz copies (~1.5x the build).
    need=$(( need + $(wc -c < "$tmp/.qth-deploy/web.tgz") + $(du -sk --exclude='*.symbols' "$web" | cut -f1) * 1536 ))
    echo "web $(sha256_of "$tmp/.qth-deploy/web.tgz") $stamp $keep" >> "$manifest"
  fi
  payload+=(.qth-deploy/web.tgz)
fi

# ── Map / POI packs ──────────────────────────────────────────────────────────
todo=(); catalog=()
if [[ $do_maps -eq 1 ]]; then
  [[ "$maps_dir" == /* ]] || maps_dir="$root_dir/$maps_dir"
  [[ -d "$maps_dir" ]] || { echo "No pack directory $maps_dir" >&2; exit 1; }
  prefix="${subdir:+$subdir/}"

  files=()
  while IFS= read -r f; do
    [[ "$f" != *" "* ]] || { echo "File names with spaces are not supported: $f" >&2; exit 1; }
    [[ "$f" != .* ]] || { echo "Paths starting with '.' are not supported: $f" >&2; exit 1; }
    files+=("$f")
  done < <([[ $catalog_only -eq 1 ]] || { cd "$maps_dir" && find . -type f ! -name catalog.json ! -name '*.package.json' ! -name '.*' |
           sed 's|^\./||' | sort; })

  # Step 1 (only when there are pack files): which files does the server have?
  remote_list=""
  if [[ ${#files[@]} -gt 0 ]]; then
    show_remote preflight "$remote_root"
    if [[ $dry -eq 0 ]]; then
      remote_list="$(ssh "${ssh_opts[@]}" "$host" "$(remote_cmd preflight "$remote_root")")" ||
        { echo "Could not reach the server (nothing changed)." >&2; exit 1; }
    fi
  fi

  total=0
  for f in ${files[@]+"${files[@]}"}; do
    size="$(wc -c < "$maps_dir/$f" | tr -d ' ')"
    if grep -qxF "file $size $prefix$f" <<< "$remote_list"; then
      echo "= $prefix$f (same size on the server, skipped)"
      if [[ $verify -eq 1 && $dry -eq 0 ]]; then echo "check $(sha256_of "$maps_dir/$f") $prefix$f" >> "$manifest"; fi
      continue
    fi
    echo "> $prefix$f ($(( size / 1048576 )) MB)"
    todo+=("$f"); total=$(( total + size ))
    [[ $dry -eq 1 ]] || echo "map $(sha256_of "$maps_dir/$f") $f $prefix$f" >> "$manifest"
  done
  need=$(( need + total ))

  if [[ -f "$maps_dir/catalog.json" ]]; then
    catalog=(catalog.json)
    need=$(( need + $(wc -c < "$maps_dir/catalog.json") ))
    [[ $dry -eq 1 ]] || echo "catalog $(sha256_of "$maps_dir/catalog.json")" >> "$manifest"
  else
    echo "No catalog.json in $maps_dir: pack files uploaded, catalogue unchanged."
  fi
  [[ $prune_maps -eq 0 ]] || echo "prune-maps" >> "$manifest"

  if [[ -n "$remote_list" ]]; then
    free="$(sed -n 's/^free \([0-9]*\)$/\1/p' <<< "$remote_list" | head -n 1)"
    if [[ -n "$free" ]] && (( free < need + min_free_mb * 1048576 )); then
      echo "Server: $(( free / 1048576 )) MB free; this upload: $(( need / 1048576 )) MB (+ ${min_free_mb} MB kept free)." >&2
      echo "Not enough disk space on the server - nothing uploaded. Free space (e.g. --prune-maps on an" >&2
      echo "earlier run, or delete old maps/v/<date>/ directories) or lower --min-free-mb." >&2
      exit 1
    fi
  fi
fi
echo "end" >> "$manifest"

if [[ $do_web -eq 0 && ${#todo[@]} -eq 0 && ${#catalog[@]} -eq 0 && $prune_maps -eq 0 && $verify -eq 0 ]]; then
  echo "Nothing to upload."; exit 0
fi

# Step 2: one tar stream (manifest, web build, pack files, catalog.json last)
# into one ssh connection; the server checks it all, then switches.
tar_args=(-C "$tmp" "${payload[@]}")
[[ ${#todo[@]} -eq 0 && ${#catalog[@]} -eq 0 ]] || tar_args+=(-C "$maps_dir" ${todo[@]+"${todo[@]}"} ${catalog[@]+"${catalog[@]}"})
echo "+ tar -cf - ${tar_args[*]} |"
show_remote apply "$remote_root" "$need" "$(( min_free_mb * 1048576 ))"
if [[ $dry -eq 0 ]]; then
  if ! tar -cf - "${tar_args[@]}" | ssh "${ssh_opts[@]}" "$host" "$(remote_cmd apply "$remote_root" "$need" "$(( min_free_mb * 1048576 ))")"; then
    echo "Deploy failed. Unless the server listed a switch above (web: / catalogue published), the" >&2
    echo "live site is unchanged. Re-run to retry (the upload restarts from the beginning)." >&2
    exit 1
  fi
fi

if [[ ${#catalog[@]} -gt 0 ]]; then
  # Where do the catalogue's files point? (Absolute URLs: the server, GitHub, …)
  echo "catalog.json part URLs point to:"
  grep -o '"url"[[:space:]]*:[[:space:]]*"[^"]*"' "$maps_dir/catalog.json" | sed 's/.*"\([^"]*\)"$/\1/' |
    sed 's|/[^/]*$|/|' | sort | uniq -c | sed 's/^/  /' || true
fi

echo "Done."
[[ $dry -eq 0 ]] || echo "(dry run: nothing was changed)"
