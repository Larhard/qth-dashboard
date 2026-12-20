#!/usr/bin/env bash
# Unattended refresh of the POI packs (playgrounds, …) on the server.
# Run by deploy/refresh/qth-refresh.service (systemd timer) or by cron
# (deploy/refresh/qth-refresh.cron); see docs/hosting.md §9 and §11.
#
# Reads its settings from /etc/qth-refresh.env (or $QTH_REFRESH_ENV), see
# deploy/refresh/qth-refresh.env.example. Runs as the unprivileged owner of
# the root (default user qth, root /home/qth); it only writes to the repo
# checkout (download cache .playgrounds_cache inside it), the pack directory
# and Dart's caches in $HOME.
#
# Exit status:
#   0  every pack built and published
#   1  partial: some packs failed, the others were published; failed ones
#      keep their previous files and catalogue entries (the tool's own code)
#   2  failed: nothing published (tool error, bad usage)
#   3  refused: disk budget exceeded or too little free space — nothing ran,
#      the published data is unchanged
#   75 another refresh is still running (skipped; not an error)
set -euo pipefail
umask 022

env_file="${QTH_REFRESH_ENV:-/etc/qth-refresh.env}"
# shellcheck disable=SC1090
if [[ -r "$env_file" ]]; then . "$env_file"; fi

root="${QTH_ROOT:-/home/qth}"                       # the installation's one root
user="${QTH_USER:-}"                                # expected user (checked if set)
repo="${QTH_REPO:-$root/qth-dashboard}"             # a git checkout of the project
maps="${QTH_MAPS_DIR:-$root/maps}"                  # served at https://…/maps/
mode="${QTH_REFRESH_MODE:-local}"                   # local (Dart SDK) | docker (dart:stable)
image="${QTH_REFRESH_IMAGE:-dart:stable}"
git_pull="${QTH_GIT_PULL:-1}"                       # 1 = git pull --ff-only first
lock="${QTH_REFRESH_LOCK:-$repo/.qth-refresh.lock}"
min_free_mb="${QTH_MIN_FREE_MB:-1024}"              # refuse if less is free on the pack file system
budget_mb="${QTH_BUDGET_MB:-8192}"                  # refuse if our trees use more than this
budget_paths="${QTH_BUDGET_PATHS:-$root}"           # what counts against the budget (the whole root)
dart_opts="${QTH_DART_OPTS:---old_gen_heap_size=512}"    # Dart VM heap cap (MB): GC harder instead of growing
docker_limits="${QTH_DOCKER_LIMITS:---memory 768m --cpus 0.5}"   # docker mode only (systemd caps don't reach it)
# The refresh command, run in the repo root with `dart` = the Dart SDK.
# Default = the POI tool's command (docs/playgrounds.md); override with
# QTH_REFRESH_CMD in the env file.
# {MAPS} is replaced by the pack directory (inside the container: /maps).
# Overpass only: the Geofabrik fallback downloads whole country extracts (GBs).
cmd="${QTH_REFRESH_CMD:-}"
[[ -n "$cmd" ]] || cmd='dart tool/fetch_playgrounds.dart --pack all --source overpass --publish-dir {MAPS} --max-age-days 80 --keep-days 14 --min-free-disk 1G'
placeholder='{MAPS}'

log() { echo "[qth-refresh $(date -u +%FT%TZ)] $*"; }

# One run at a time (the tool has its own lock too; this also covers git pull).
exec 9>"$lock"
if ! flock -n 9; then
  log "another refresh is still running — skipped"
  exit 75
fi

if [[ -n "$user" && "$(id -un)" != "$user" ]]; then
  log "running as $(id -un), but QTH_USER=$user owns $root — run it as $user"; exit 2
fi
[[ -d "$repo/.git" ]] || { log "no git checkout at $repo (QTH_REPO)"; exit 2; }
[[ -d "$maps" && -w "$maps" ]] || { log "pack directory $maps missing or not writable by $(id -un)"; exit 2; }

# Disk budget: never fill a shared server. Checked before anything is written.
free_mb=$(( $(df -Pk "$maps" | awk 'NR==2 {print $4}') / 1024 ))
# shellcheck disable=SC2086
used_mb=$(( $(du -sck $budget_paths 2>/dev/null | tail -n 1 | cut -f1) / 1024 ))
log "disk: ${free_mb} MB free (minimum ${min_free_mb}), our trees use ${used_mb} MB (budget ${budget_mb})"
if (( free_mb < min_free_mb )); then
  log "REFUSED: less than ${min_free_mb} MB free — published data unchanged"; exit 3
fi
if (( used_mb > budget_mb )); then
  log "REFUSED: over the ${budget_mb} MB budget — published data unchanged"; exit 3
fi

cd "$repo"
if [[ "$git_pull" == 1 ]]; then
  log "git pull --ff-only"
  git pull --ff-only --quiet
fi
log "commit $(git rev-parse --short HEAD), mode $mode"

# `dart` + VM options in front of the tool's script.
run_cmd="${cmd//"$placeholder"/__MAPS__}"
run_cmd="${run_cmd/#dart /dart $dart_opts }"

start=$(date +%s)
set +e
case "$mode" in
  local)
    # Needs the Dart SDK (apt package `dart`, ≈ 0.5 GB) on this user's PATH.
    ( eval "${run_cmd//__MAPS__/$maps}" )
    rc=$?
    ;;
  docker)
    # dart:stable (≈ 0.8 GB image, pulled once). The user needs the `docker`
    # group. Runs as this user, so files stay owned by it.
    # shellcheck disable=SC2086
    docker run --rm --pull missing $docker_limits --user "$(id -u):$(id -g)" -e HOME=/tmp \
      -v "$repo:/repo" -v "$maps:/maps" -w /repo \
      "$image" sh -c "${run_cmd//__MAPS__//maps}"
    rc=$?
    ;;
  *)
    log "unknown QTH_REFRESH_MODE=$mode (local | docker)"; rc=2 ;;
esac
set -e

log "finished with exit status $rc after $(( $(date +%s) - start )) s"
if [[ -f "$maps/catalog.json" ]]; then
  log "catalog.json: $(stat -c '%s bytes, modified %y' "$maps/catalog.json")"
fi
exit "$rc"
