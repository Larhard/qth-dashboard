#!/usr/bin/env bash
# Unattended refresh of the POI packs (playgrounds, …) on the server.
# Run by deploy/refresh/qth-refresh.service (systemd timer) or by cron
# (deploy/refresh/qth-refresh.cron); see docs/hosting.md §9.
#
# Reads its settings from /etc/qth-refresh.env (or $QTH_REFRESH_ENV), see
# deploy/refresh/qth-refresh.env.example. Runs as an unprivileged user; it
# only writes to the repo checkout (cache) and to the pack directory.
#
# Exit status: the refresh tool's own (0 = ok, 1 = failed, 2 = see the env
# file / tool docs); 75 = another refresh is still running (skipped).
set -euo pipefail
umask 022

env_file="${QTH_REFRESH_ENV:-/etc/qth-refresh.env}"
# shellcheck disable=SC1090
[[ -r "$env_file" ]] && . "$env_file"

repo="${QTH_REPO:-/opt/qth/qth-dashboard}"          # a git checkout of the project
maps="${QTH_MAPS_DIR:-/var/www/qth/maps}"           # served at https://…/maps/
mode="${QTH_REFRESH_MODE:-docker}"                  # docker | local
image="${QTH_REFRESH_IMAGE:-ghcr.io/cirruslabs/flutter:3.44.0}"
git_pull="${QTH_GIT_PULL:-1}"                       # 1 = git pull --ff-only first
lock="${QTH_REFRESH_LOCK:-$repo/.qth-refresh.lock}"
# The refresh command, run in the repo root. {MAPS} is replaced by the pack
# directory (inside the container: /maps).
# PLACEHOLDER until the POI pack refresh tool (slice S12a) is final — set the
# exact command in the env file.
cmd="${QTH_REFRESH_CMD:-}"
[[ -n "$cmd" ]] || cmd='dart run tool/fetch_playgrounds.dart --pack all-downloadable --publish {MAPS}'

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
    # Needs the Flutter SDK on PATH for this user (the tool imports the app's
    # pure-Dart code, and the project's pubspec depends on Flutter).
    flutter pub get >/dev/null
    ( eval "${cmd//"$placeholder"/$maps}" )
    rc=$?
    ;;
  docker)
    # The user must be in the `docker` group. The repo (incl. its download
    # cache) is mounted read-write, the pack directory at /maps. The Flutter
    # image runs as root (its SDK is root-owned), so everything it wrote is
    # handed back to this user afterwards.
    uid_gid="$(id -u):$(id -g)"
    docker run --rm --pull missing \
      -e PUB_CACHE=/repo/.pub-cache-docker \
      -v "$repo:/repo" -v "$maps:/maps" -w /repo \
      "$image" sh -c "flutter pub get >/dev/null && ${cmd//"$placeholder"//maps}; rc=\$?;
                      chown -R $uid_gid /repo /maps; exit \$rc"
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
