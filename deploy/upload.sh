#!/usr/bin/env bash
# Uploads a web bundle made by deploy/build.sh (or deploy\build.ps1) and/or
# offline map / POI packs to your own server over ssh. Builds nothing.
# Server setup and nginx config: docs/hosting.md, deploy/nginx/qth.conf.
#
# Usage:
#   deploy/upload.sh --host USER@HOST [--web] [--bundle DIR] [--maps [DIR]] [options]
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
#   --web              switch <root>/web to the bundle atomically (the default
#                      when neither --web nor --maps is given)
#   --bundle PATH      with --web: the bundle directory (or its bundle.json /
#                      web.tgz); default: the latest one in --bundle-dir
#   --bundle-dir DIR   where deploy/build.sh puts bundles (default dist/deploy)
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
# ssh connections (= key passphrase prompts without ssh-agent): one; two when
# pack files are uploaded (the first asks the server which files it already
# has), one again when the ssh connection is shared (see --no-mux). All local
# work (reading the bundle, hashing pack files) happens before the first
# connection, so every prompt comes at the start; the rest runs unattended.
# Everything goes in one tar stream; the server checks every file's SHA-256
# before anything goes live (deploy/qth-remote.sh apply).
#
# Examples:
#   deploy/upload.sh --host qth@qth.example.org                 # latest web bundle
#   deploy/upload.sh --host qth@qth.example.org --maps --subdir v/2026-12-20 --verify
#   deploy/upload.sh --host qth@qth.example.org --maps --catalog-only   # maps on GitHub
set -euo pipefail

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
host="${QTH_DEPLOY_HOST:-}"
port="${QTH_DEPLOY_PORT:-22}"
remote_root="${QTH_DEPLOY_ROOT:-/home/qth}"
identity="${QTH_DEPLOY_IDENTITY:-}"
extra_opts=()
do_web=0; do_maps=0; verify=0; dry=0; mux=1
bundle=""; bundle_dir="dist/deploy"
keep=2; prune_maps=0; catalog_only=0; min_free_mb=1024; maps_dir="dist/offline-maps/release"; subdir=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) host="${2:?}"; shift 2 ;;
    --port) port="${2:?}"; shift 2 ;;
    --root) remote_root="${2:?}"; shift 2 ;;
    --identity) identity="${2:?}"; shift 2 ;;
    --ssh-option) extra_opts+=(-o "${2:?}"); shift 2 ;;
    --no-mux) mux=0; shift ;;
    --web) do_web=1; shift ;;
    --bundle) bundle="${2:?}"; shift 2 ;;
    --bundle-dir) bundle_dir="${2:?}"; shift 2 ;;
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
    -h|--help) sed -n '2,54p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done

[[ -n "$host" ]] || { echo "Missing --host USER@HOST (or QTH_DEPLOY_HOST)." >&2; exit 1; }
[[ $do_web -eq 1 || $do_maps -eq 1 ]] || do_web=1
[[ "$keep" =~ ^[1-9][0-9]*$ ]] || { echo "--keep must be a positive number" >&2; exit 1; }
[[ "$min_free_mb" =~ ^[0-9]+$ ]] || { echo "--min-free-mb must be a number" >&2; exit 1; }
[[ "$remote_root" =~ ^/[A-Za-z0-9._/-]*$ && "$remote_root" != *..* ]] ||
  { echo "--root must be an absolute path of letters, digits, . _ - and /" >&2; exit 1; }
subdir="${subdir#/}"; subdir="${subdir%/}"
[[ "$subdir" != *..* && "$subdir" != *" "* ]] || { echo "--subdir must not contain '..' or spaces" >&2; exit 1; }
[[ "$bundle_dir" == /* ]] || bundle_dir="$root_dir/$bundle_dir"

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
json_field() {  # $1 = file, $2 = key (flat, one key per line, as build.* write it)
  sed -n "s/^[[:space:]]*\"$2\":[[:space:]]*\"\{0,1\}\([^\",]*\)\"\{0,1\},\{0,1\}[[:space:]]*\$/\1/p" "$1" | head -n 1
}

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

# SHA-256 of pack files, cached by path + size + mtime in <bundle-dir>/sha256-cache.sh.tsv
# (re-uploads of multi-GB packs then hash nothing). A stale entry cannot
# publish a bad file: the server checks every file against these hashes.
sha_cache="$bundle_dir/sha256-cache.sh.tsv"
mtime_of() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
pack_sha() {  # $1 = absolute path -> prints the SHA-256 (cache in $tmp/cache.new)
  local f="$1" size mt hit
  size="$(wc -c < "$f" | tr -d ' ')"; mt="$(mtime_of "$f")"
  hit="$( [[ -f "$sha_cache" ]] && awk -F'\t' -v s="$size" -v m="$mt" -v p="$f" '$2 == s && $3 == m && $4 == p { print $1; exit }' "$sha_cache" || true)"
  if [[ -z "$hit" ]]; then
    echo "  hashing ${f##*/} ($(( size / 1048576 )) MB)" >&2
    hit="$(sha256_of "$f")"
  fi
  printf '%s\t%s\t%s\t%s\n' "$hit" "$size" "$mt" "$f" >> "$tmp/cache.new"
  echo "$hit"
}

mkdir -p "$tmp/.qth-deploy"
manifest="$tmp/.qth-deploy/manifest"
echo "qth-deploy 1" > "$manifest"
payload=(.qth-deploy/manifest)   # paths under $tmp
need=0                            # bytes the server needs for this deploy

# ── Web bundle (from deploy/build.*) ────────────────────────────────────────
if [[ $do_web -eq 1 ]]; then
  if [[ -n "$bundle" ]]; then
    [[ "$bundle" == /* ]] || bundle="$PWD/$bundle"
    [[ ! -f "$bundle" ]] || bundle="$(dirname "$bundle")"
  elif [[ -f "$bundle_dir/LATEST" ]]; then
    bundle="$bundle_dir/$(tr -d '\r\n' < "$bundle_dir/LATEST")"
  fi
  if [[ -z "$bundle" || ! -f "$bundle/bundle.json" ]]; then
    if [[ $dry -eq 1 ]]; then
      echo "Web bundle: (none yet; the build step makes one)"
    else
      echo "No web bundle at ${bundle:-$bundle_dir}. Build one first: deploy/build.sh" >&2; exit 1
    fi
  else
    bj="$bundle/bundle.json"
    [[ "$(json_field "$bj" kind)" == qth-web && "$(json_field "$bj" format)" == 1 ]] ||
      { echo "$bundle is not a QTH web bundle (format 1)." >&2; exit 1; }
    [[ -f "$bundle/web.tgz" ]] || { echo "$bundle/web.tgz is missing." >&2; exit 1; }
    tgz_bytes="$(json_field "$bj" tgz_bytes)"; web_bytes="$(json_field "$bj" web_bytes)"
    [[ "$tgz_bytes" =~ ^[0-9]+$ && "$web_bytes" =~ ^[0-9]+$ ]] || { echo "$bj: bad sizes" >&2; exit 1; }
    [[ "$(wc -c < "$bundle/web.tgz" | tr -d ' ')" == "$tgz_bytes" ]] ||
      { echo "$bundle/web.tgz does not match its bundle.json (size): build again." >&2; exit 1; }
    commit="$(json_field "$bj" commit)"; built="$(json_field "$bj" built_utc)"
    age=""
    if b_s="$(date -u -d "$built" +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ "$built" +%s 2>/dev/null)"; then
      a=$(( $(date -u +%s) - b_s ))
      if (( a >= 172800 )); then age=" ($(( a / 86400 )) days ago)"
      elif (( a >= 5400 )); then age=" ($(( a / 3600 )) hours ago)"
      else age=" ($(( a / 60 )) min ago)"; fi
    fi
    dirty_text=""; [[ "$(json_field "$bj" dirty)" != true ]] || dirty_text=" + uncommitted changes"
    echo "Web bundle: $bundle"
    echo "  version $(json_field "$bj" version), commit $commit$dirty_text, built $built$age, base href $(json_field "$bj" base_href), web.tgz $(( tgz_bytes / 1048576 )) MB"
    head_commit="$(git -C "$root_dir" rev-parse --short=12 HEAD 2>/dev/null || true)"
    if [[ -n "$head_commit" && "$commit" != unknown && "$head_commit" != "$commit" ]]; then
      echo "WARNING: the bundle was built from $commit; the checkout is now at $head_commit." >&2
    fi
    [[ "$(json_field "$bj" local_canvaskit)" != false ]] ||
      echo "WARNING: this bundle loads CanvasKit from www.gstatic.com, which deploy/nginx/qth.conf's CSP blocks." >&2
    # On the server: the .tgz, the unpacked build and its .gz copies (~1.5x the build).
    need=$(( need + tgz_bytes + web_bytes * 3 / 2 ))
    [[ $dry -eq 1 ]] || cp "$bundle/web.tgz" "$tmp/.qth-deploy/web.tgz"
    # The release name is the upload time, so the same bundle can be uploaded again.
    echo "web $(json_field "$bj" sha256) $(date -u +%Y%m%d-%H%M%S) $keep" >> "$manifest"
  fi
  payload+=(.qth-deploy/web.tgz)
fi

# ── Map / POI packs: everything local first ─────────────────────────────────
todo=(); catalog=(); files=(); shas=()   # shas[i]: SHA-256 of files[i] (bash 3 has no maps)
if [[ $do_maps -eq 1 ]]; then
  [[ "$maps_dir" == /* ]] || maps_dir="$root_dir/$maps_dir"
  [[ -d "$maps_dir" ]] || { echo "No pack directory $maps_dir" >&2; exit 1; }
  maps_dir="$(cd "$maps_dir" && pwd)"
  prefix="${subdir:+$subdir/}"
  while IFS= read -r f; do
    [[ "$f" != *" "* ]] || { echo "File names with spaces are not supported: $f" >&2; exit 1; }
    [[ "$f" != .* ]] || { echo "Paths starting with '.' are not supported: $f" >&2; exit 1; }
    files+=("$f")
  done < <([[ $catalog_only -eq 1 ]] || { cd "$maps_dir" && find . -type f ! -name catalog.json ! -name '*.package.json' ! -name '.*' |
           sed 's|^\./||' | sort; })
  # Hash every pack file now, before any ssh connection, so the connections
  # (and their passphrase prompts) follow each other directly.
  if [[ ${#files[@]} -gt 0 && $dry -eq 0 ]]; then
    echo "SHA-256 of ${#files[@]} pack file(s) (cached in $sha_cache) ..."
    : > "$tmp/cache.new"
    for f in "${files[@]}"; do shas+=("$(pack_sha "$maps_dir/$f")"); done
    { mkdir -p "$bundle_dir" && cp "$tmp/cache.new" "$sha_cache"; } 2>/dev/null ||
      echo "WARNING: could not write $sha_cache (only a cache)" >&2
  fi
fi

# ── ssh-agent (read-only check), then the connections ───────────────────────
connections=1; [[ ${#files[@]} -eq 0 || -n "$ctl" ]] || connections=2
if [[ $dry -eq 0 ]]; then
  agent=0; ssh-add -l >/dev/null 2>&1 || agent=$?
  case "$agent" in
    0) echo "ssh-agent holds a key: no passphrase prompt expected ($connections ssh connection(s))." ;;
    1) echo "ssh-agent is running but holds no key: a key with a passphrase asks for it on each of the $connections" \
            "ssh connection(s). To be asked never, run once: ssh-add" ;;
    *) echo "ssh-agent is not running: a key with a passphrase asks for it on each of the $connections ssh" \
            "connection(s). To be asked never (docs/hosting.md §3.1): eval \"\$(ssh-agent)\"; ssh-add" ;;
  esac
  echo "Connecting to $host ($connections ssh connection(s)) ..."
fi

if [[ $do_maps -eq 1 ]]; then
  # Step 1 (only when there are pack files): which files does the server have?
  remote_list=""
  if [[ ${#files[@]} -gt 0 ]]; then
    show_remote preflight "$remote_root"
    if [[ $dry -eq 0 ]]; then
      remote_list="$(ssh "${ssh_opts[@]}" "$host" "$(remote_cmd preflight "$remote_root")")" ||
        { echo "Could not reach the server (nothing changed)." >&2; exit 1; }
    fi
  fi

  total=0; i=-1
  for f in ${files[@]+"${files[@]}"}; do
    i=$(( i + 1 ))
    size="$(wc -c < "$maps_dir/$f" | tr -d ' ')"
    if grep -qxF "file $size $prefix$f" <<< "$remote_list"; then
      echo "= $prefix$f (same size on the server, skipped)"
      if [[ $verify -eq 1 && $dry -eq 0 ]]; then echo "check ${shas[$i]} $prefix$f" >> "$manifest"; fi
      continue
    fi
    echo "> $prefix$f ($(( size / 1048576 )) MB)"
    todo+=("$f"); total=$(( total + size ))
    [[ $dry -eq 1 ]] || echo "map ${shas[$i]} $f $prefix$f" >> "$manifest"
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
    echo "Upload failed. Unless the server listed a switch above (web: / catalogue published), the" >&2
    echo "live site is unchanged. Re-run to retry (the upload restarts from the beginning)." >&2
    [[ ${#files[@]} -eq 0 ]] ||
      echo "A MISMATCH twice for the same file: delete $sha_cache (cached hashes) and re-run." >&2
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
