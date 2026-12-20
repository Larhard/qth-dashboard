#!/usr/bin/env bash
# Unattended refresh of the POI packs (playgrounds, …) on the server.
# Run by deploy/refresh/qth-refresh.service (systemd timer) or by cron
# (deploy/refresh/qth-refresh.cron); see docs/hosting.md §9.
#
# Reads its settings from /etc/qth-refresh.env (or $QTH_REFRESH_ENV), see
# deploy/refresh/qth-refresh.env.example. Runs as an unprivileged user; it
# only writes to the repo checkout (cache) and to the pack directory.
#
# Exit status: the refresh tool's own — 0 = every pack built and published;
# 1 = partial (some packs failed; they keep their previous published files);
# 2 = failed (nothing built / publish failed / bad options); 75 = another
# refresh is still running (skipped). See docs/playgrounds.md.
set -euo pipefail
umask 022

env_file="${QTH_REFRESH_ENV:-/etc/qth-refresh.env}"
# shellcheck disable=SC1090
[[ -r "$env_file" ]] && . "$env_file"

repo="${QTH_REPO:-/opt/qth/qth-dashboard}"          # a git checkout of the project
maps="${QTH_MAPS_DIR:-/var/www/qth/maps}"           # served at https://…/maps/
mode="${QTH_REFRESH_MODE:-docker}"                  # docker | local
image="${QTH_REFRESH_IMAGE:-dart:stable}"
git_pull="${QTH_GIT_PULL:-1}"                       # 1 = git pull --ff-only first
lock="${QTH_REFRESH_LOCK:-$repo/.qth-refresh.lock}"
# The refresh command, run in the repo root. {MAPS} is replaced by the pack
# directory (inside the container: /maps). The tool needs only the Dart SDK
# (no Flutter, no `pub get`); see docs/playgrounds.md for its options.
cmd="${QTH_REFRESH_CMD:-}"
[[ -n "$cmd" ]] || cmd='dart tool/fetch_playgrounds.dart --pack all --publish-dir {MAPS} --max-age-days 80 --keep-days 14'

placeholder='{MAPS}'

log() { echo "[qth-refresh $(date -u +%FT%TZ)] $*"; }

# One run at a time (the tool has its own lock too; this also covers git pull).
exec 9>"$lock"
if ! flock -n 9; then
  log "another refresh is still running — skipped"
  exit 75
fi

[[ -d "$repo/.git" ]] || { log "no git checkout at $repo (QTH_REPO)"; exit 1; }
[[ -d "$maps" && -w "$maps" ]] || { log "pack directory $maps missing or not writable by $(id -un)"; exit 1; }
cd "$repo"

if [[ "$git_pull" == 1 ]]; then
  log "git pull --ff-only"
  git pull --ff-only --quiet
fi
log "commit $(git rev-parse --short HEAD), mode $mode"

start=$(date +%s)
set +e
case "$mode" in
  local)
    # Needs the Dart SDK on PATH for this user; with `osmium` (osmium-tool)
    # on PATH too, countries Overpass won't serve fall back to Geofabrik.
    ( eval "${cmd//"$placeholder"/$maps}" )
    rc=$?
    ;;
  docker)
    # The user must be in the `docker` group. The repo (incl. its download
    # cache) is mounted read-write, the pack directory at /maps. Runs as this
    # user, so the files it writes stay theirs. The plain Dart image has no
    # osmium: the playground data then comes from Overpass only.
    docker run --rm --pull missing \
      --user "$(id -u):$(id -g)" -e HOME=/tmp \
      -v "$repo:/repo" -v "$maps:/maps" -w /repo \
      "$image" sh -c "${cmd//"$placeholder"//maps}"
    rc=$?
    ;;
  *)
    log "unknown QTH_REFRESH_MODE=$mode (docker | local)"; rc=1 ;;
esac
set -e

log "finished with exit status $rc after $(( $(date +%s) - start )) s"
if [[ -f "$maps/catalog.json" ]]; then
  log "catalog.json: $(stat -c '%s bytes, modified %y' "$maps/catalog.json")"
fi
exit "$rc"
