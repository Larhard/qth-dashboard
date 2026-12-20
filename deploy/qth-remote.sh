#!/usr/bin/env bash
# Server-side helper for deploy/deploy.sh and deploy/deploy.ps1. Both copy it
# to <root>/.deploy/ on the VPS and run it over ssh; you never run it locally.
# Needs only coreutils, tar, gzip and find (any Linux server).
#
#   qth-remote.sh activate-web <root> <stamp> <keep>
#       unpack <root>/releases/web-<stamp>.tgz into <root>/releases/web-<stamp>/,
#       pre-compress text files (.gz next to them, for nginx gzip_static), then
#       switch the <root>/web symlink to it atomically and keep the newest
#       <keep> releases.
#   qth-remote.sh list-maps <root>
#       prints "<size> <path>" for every file under <root>/maps (for skipping
#       files that are already uploaded).
#   qth-remote.sh prepare-maps <root> <dir>...
#       creates <root>/maps/<dir> for each relative dir.
#   qth-remote.sh publish-catalog <root>
#       moves the uploaded <root>/maps/.catalog.json.upload to
#       <root>/maps/catalog.json atomically (the last step of a pack upload).
#   qth-remote.sh sha256 <root> <relative path>...
#       prints "<sha256>  <path>" for files under <root>/maps.
set -euo pipefail
umask 022

cmd="${1:?command}"; shift
case "$cmd" in
  activate-web)
    root="$1"; stamp="$2"; keep="$3"
    rel="$root/releases/web-$stamp"
    [[ -f "$rel.tgz" ]] || { echo "missing $rel.tgz" >&2; exit 1; }
    mkdir -p "$rel"
    tar -xzf "$rel.tgz" -C "$rel"
    rm -f "$rel.tgz"
    [[ -f "$rel/index.html" ]] || { echo "release has no index.html" >&2; exit 1; }
    chmod -R a+rX "$rel"
    # Pre-compressed copies for nginx `gzip_static on` (saves CPU per request).
    find "$rel" -type f -size +1k \( -name '*.js' -o -name '*.mjs' -o -name '*.wasm' -o -name '*.json' \
        -o -name '*.tsv' -o -name '*.css' -o -name '*.html' -o -name '*.svg' -o -name '*.otf' \
        -o -name '*.ttf' -o -name '*.symbols' -o -name 'NOTICES' \) -exec gzip -k -9 -n -f {} +
    # First deploy over a plain directory: keep it aside.
    if [[ -d "$root/web" && ! -L "$root/web" ]]; then
      mv "$root/web" "$root/web.before-symlink-$stamp"
      echo "moved the old $root/web directory to $root/web.before-symlink-$stamp"
    fi
    ln -sfn "releases/web-$stamp" "$root/web.next"
    mv -Tf "$root/web.next" "$root/web"
    echo "web: $root/web -> releases/web-$stamp"
    # Prune old releases (names sort by time stamp).
    old="$(find "$root/releases" -mindepth 1 -maxdepth 1 -type d -name 'web-*' | sort | head -n -"$keep")"
    if [[ -n "$old" ]]; then
      echo "$old" | while IFS= read -r d; do rm -rf -- "$d"; echo "removed old release $d"; done
    fi
    ;;
  list-maps)
    root="$1"
    mkdir -p "$root/maps"
    find "$root/maps" -type f -printf '%s %P\n'
    ;;
  prepare-maps)
    root="$1"; shift
    for d in "$@"; do mkdir -p "$root/maps/$d"; done
    ;;
  publish-catalog)
    root="$1"
    f="$root/maps/.catalog.json.upload"
    [[ -s "$f" ]] || { echo "missing $f" >&2; exit 1; }
    chmod a+r "$f"
    mv -f "$f" "$root/maps/catalog.json"
    echo "catalogue published: $root/maps/catalog.json"
    ;;
  sha256)
    root="$1"; shift
    cd "$root/maps"
    sha256sum -- "$@"
    ;;
  *)
    echo "unknown command: $cmd" >&2; exit 1 ;;
esac
