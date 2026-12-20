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
#   qth-remote.sh disk-free <root>
#       prints the free bytes on the file system of <root>, then the bytes
#       used by <root>/releases + <root>/maps (the deployed data; <root> may
#       be a home directory with other things in it).
#   qth-remote.sh prune-maps <root> [--dry-run]
#       deletes offline-MAP files (*.mbtiles, *.mbtiles.partN) under
#       <root>/maps/v/ that the live catalog.json no longer references, then
#       empty directories. POI packs are left alone (their refresh tool
#       retires them itself, after a grace period).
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
    find "$rel" -type f -name '*.symbols' -delete   # debug symbols: not needed to run
    find "$rel" -type f -size +1k \( -name '*.js' -o -name '*.mjs' -o -name '*.wasm' -o -name '*.json' \
        -o -name '*.tsv' -o -name '*.css' -o -name '*.html' -o -name '*.svg' -o -name '*.otf' \
        -o -name '*.ttf' -o -name 'NOTICES' \) -exec gzip -k -9 -n -f {} +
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
  disk-free)
    root="$1"
    df -B1 --output=avail "$root" | tail -n 1 | tr -d ' '
    du -scb "$root/releases" "$root/maps" 2>/dev/null | tail -n 1 | cut -f1 || true
    ;;
  prune-maps)
    root="$1"; dry="${2:-}"
    cat="$root/maps/catalog.json"
    [[ -s "$cat" ]] || { echo "no $cat: nothing pruned" >&2; exit 0; }
    # Paths the catalogue references, relative to maps/ ("v/<dir>/<file>"):
    # works for relative URLs and for absolute URLs pointing at this server.
    refs="$(grep -o '"url"[[:space:]]*:[[:space:]]*"[^"]*"' "$cat" | sed 's/.*"\([^"]*\)"$/\1/' |
            sed -nE -e 's#^(v/[^?#]*).*$#\1#p' -e 's#^[a-z]+://[^/]+/(.*/)?maps/(v/[^?#]*).*$#\2#p' || true)"
    n=0
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      if ! grep -qxF "$f" <<< "$refs"; then
        if [[ "$dry" == --dry-run ]]; then echo "would delete maps/$f"; else rm -f -- "$root/maps/$f"; echo "deleted maps/$f"; fi
        n=$((n + 1))
      fi
    done < <(cd "$root/maps" && find v -type f \( -name '*.mbtiles' -o -name '*.mbtiles.part*' \) 2>/dev/null | sort)
    [[ "$dry" == --dry-run ]] || find "$root/maps/v" -mindepth 1 -type d -empty -delete 2>/dev/null || true
    echo "prune-maps: $n unreferenced map file(s)"
    ;;
  *)
    echo "unknown command: $cmd" >&2; exit 1 ;;
esac
