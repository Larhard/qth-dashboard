#!/usr/bin/env bash
# Server-side helper for deploy/deploy.sh and deploy/deploy.ps1. Each deploy
# connection installs it (base64 in the ssh command line) as
# <root>/.deploy/qth-remote.sh and runs it; you never run it locally.
# Needs only coreutils, tar, gzip and find (any Linux server). Keep it ASCII.
#
# Called as: qth-remote.sh proto=<N> <command> <args>  (N must equal PROTO
# below; disk-free and prune-maps may also be run by hand without it).
#
#   qth-remote.sh preflight <root>
#       read-only: prints "free <bytes>" (free space on the file system of
#       <root>), then "file <size> <path>" for every file under <root>/maps
#       (so the PC can skip files that are already uploaded).
#   qth-remote.sh apply <root> <need-bytes> <min-free-bytes>
#       refuses (before reading anything) unless <need-bytes> + <min-free-bytes>
#       are free, then reads ONE tar stream on stdin into a staging directory
#       <root>/.deploy/stage.*, checks every file against the SHA-256 in its
#       .qth-deploy/manifest, prepares the web release, and only then puts
#       everything live: map files into <root>/maps/, the <root>/web symlink
#       switched to releases/web-<stamp>/ (newest <keep> kept), catalog.json
#       renamed into place last, then the optional prune. Any failure before
#       that point leaves the live site untouched (only pack files that arrived
#       whole and verified are kept under their final names, so a re-run can
#       skip them); the staging directory is always removed.
#       Manifest lines (one per entry, between "qth-deploy 1" and "end"):
#         web <sha256> <stamp> <keep>    .qth-deploy/web.tgz: the planner build
#         map <sha256> <src> <dest>      file <src> of the stream -> maps/<dest>
#         check <sha256> <dest>          maps/<dest> already on the server: verify
#         catalog <sha256>               catalog.json of the stream -> maps/catalog.json
#         prune-maps                     after publishing (see prune-maps)
#         apk <sha256> <name> <keep>     .qth-deploy/android/<name> -> android/<name>
#                                        (qth-dashboard-<ver>+<code>.apk; newest <keep>
#                                        APKs kept, android/qth-dashboard.apk -> it)
#         apk-page <sha256>              .qth-deploy/android/index.html -> android/index.html
#         apk-latest <sha256>            .qth-deploy/android/latest.json -> android/latest.json
#       Android goes live in the order APK, page, qth-dashboard.apk link,
#       latest.json (last: whoever reads it finds the APK it names).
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

die() { echo "qth-remote: $*" >&2; exit 1; }
free_bytes() { df -B1 --output=avail "$1" | tail -n 1 | tr -d ' '; }
sha_of() { sha256sum -- "$1" | cut -d' ' -f1; }
# A relative path without '..', spaces or a leading '/' or '.'.
safe_rel() { [[ -n "$1" && "$1" != /* && "$1" != .* && "$1" != *..* && "$1" != *[[:space:]]* ]]; }

prune_maps() {  # $1 = root, $2 = --dry-run or empty
  local root="$1" dry="${2:-}" cat refs n=0 f
  cat="$root/maps/catalog.json"
  [[ -s "$cat" ]] || { echo "no $cat: nothing pruned" >&2; return 0; }
  # Paths the catalogue references, relative to maps/ ("v/<dir>/<file>"):
  # works for relative URLs and for absolute URLs pointing at this server.
  refs="$(grep -o '"url"[[:space:]]*:[[:space:]]*"[^"]*"' "$cat" | sed 's/.*"\([^"]*\)"$/\1/' |
          sed -nE -e 's#^(v/[^?#]*).*$#\1#p' -e 's#^[a-z]+://[^/]+/(.*/)?maps/(v/[^?#]*).*$#\2#p' || true)"
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    if ! grep -qxF "$f" <<< "$refs"; then
      if [[ "$dry" == --dry-run ]]; then echo "would delete maps/$f"; else rm -f -- "$root/maps/$f"; echo "deleted maps/$f"; fi
      n=$((n + 1))
    fi
  done < <(cd "$root/maps" && find v -type f \( -name '*.mbtiles' -o -name '*.mbtiles.part*' \) 2>/dev/null | sort)
  [[ "$dry" == --dry-run ]] || find "$root/maps/v" -mindepth 1 -type d -empty -delete 2>/dev/null || true
  echo "prune-maps: $n unreferenced map file(s)"
}

# Deploy protocol: deploy.sh / deploy.ps1 pass "proto=<N>" first and must
# match PROTO (they install this file on every connection, so a mismatch means
# a half-updated checkout or an old script calling a newer helper). Bump PROTO
# whenever a command or the manifest changes incompatibly.
PROTO=2
case "${1:-}" in
  proto=*)
    want="${1#proto=}"; shift
    [[ "$want" == "$PROTO" ]] ||
      die "helper protocol $PROTO, deploy script expects $want - update your checkout so deploy/deploy.* and deploy/qth-remote.sh match, then re-run the deploy (it reinstalls the helper). Nothing changed on the server."
    ;;
  preflight|apply|activate-web|list-maps|prepare-maps|publish-catalog|sha256)
    die "helper protocol $PROTO, deploy script expects 1 (it called '$1') - update your checkout so deploy/deploy.* and deploy/qth-remote.sh match, then re-run the deploy (it reinstalls the helper). Nothing changed on the server." ;;
esac

cmd="${1:?command}"; shift
case "$cmd" in
  preflight)
    root="$1"
    mkdir -p "$root/maps"
    echo "free $(free_bytes "$root")"
    find "$root/maps" -type f -printf 'file %s %P\n'
    ;;
  apply)
    root="$1"; need="$2"; min_free="$3"
    [[ "$need" =~ ^[0-9]+$ && "$min_free" =~ ^[0-9]+$ ]] || die "apply: bad byte counts"
    mkdir -p "$root/.deploy" "$root/releases" "$root/maps"
    # Staging left behind by a killed deploy (e.g. a server reboot mid-upload).
    find "$root/.deploy" -mindepth 1 -maxdepth 1 -type d -name 'stage.*' -mmin +720 -exec rm -rf -- {} + 2>/dev/null || true
    free="$(free_bytes "$root")"
    echo "Server: $(( free / 1048576 )) MB free; this upload: $(( need / 1048576 )) MB (+ $(( min_free / 1048576 )) MB kept free)."
    if (( free < need + min_free )); then
      echo "Not enough disk space on the server - nothing uploaded, nothing changed. Free space (e.g. prune" >&2
      echo "maps on an earlier run, or delete old maps/v/<date>/ directories) or lower the minimum free space." >&2
      exit 3
    fi
    stage="$(mktemp -d "$root/.deploy/stage.XXXXXX")"
    trap 'rm -rf -- "$stage"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    complete=1
    tar -xf - -C "$stage" --no-same-owner --no-same-permissions || complete=0
    man="$stage/.qth-deploy/manifest"
    [[ -f "$man" && "$(head -n 1 "$man")" == "qth-deploy 1" && "$(tail -n 1 "$man")" == "end" ]] ||
      die "upload incomplete (no complete manifest) - nothing changed on the server"

    # 1. Check every file of the upload (and, on request, files already there).
    web_stamp=""; web_keep=""; catalog=0; prune=0; bad=0; nmap=0; ncheck=0
    apk_name=""; apk_keep=""; apk_page=0; apk_latest=0
    map_src=(); map_dest=(); map_ok=()
    while read -r kind a b c d; do
      want=""; file=""; name=""
      case "$kind" in
        qth-deploy|end) continue ;;
        web)
          [[ "$b" =~ ^[0-9]{8}-[0-9]{6}$ && "$c" =~ ^[1-9][0-9]*$ ]] || die "manifest: bad web line"
          want="$a"; web_stamp="$b"; web_keep="$c"; file="$stage/.qth-deploy/web.tgz"; name="web.tgz" ;;
        map)
          safe_rel "$b" && safe_rel "$c" || die "manifest: bad map path"
          want="$a"; file="$stage/$b"; name="maps/$c"; map_src+=("$b"); map_dest+=("$c"); nmap=$((nmap + 1)) ;;
        check)
          safe_rel "$b" || die "manifest: bad check path"
          want="$a"; file="$root/maps/$b"; name="maps/$b (already on the server)"; ncheck=$((ncheck + 1)) ;;
        catalog)
          want="$a"; file="$stage/catalog.json"; name="catalog.json"; catalog=1 ;;
        prune-maps) prune=1; continue ;;
        apk)
          [[ "$b" =~ ^qth-dashboard-[0-9A-Za-z.]+\+[0-9]+\.apk$ && "$c" =~ ^[1-9][0-9]*$ ]] || die "manifest: bad apk line"
          want="$a"; apk_name="$b"; apk_keep="$c"; file="$stage/.qth-deploy/android/$b"; name="android/$b" ;;
        apk-page)
          want="$a"; file="$stage/.qth-deploy/android/index.html"; name="android/index.html"; apk_page=1 ;;
        apk-latest)
          want="$a"; file="$stage/.qth-deploy/android/latest.json"; name="android/latest.json"; apk_latest=1 ;;
        *) die "manifest: unknown line '$kind'" ;;
      esac
      ok=0
      if [[ -f "$file" && "$(sha_of "$file")" == "$want" ]]; then ok=1
      elif (( complete )); then echo "MISMATCH: $name" >&2; bad=1
      else bad=1
      fi
      [[ "$kind" != map ]] || map_ok+=("$ok")
    done < "$man"
    if (( bad || ! complete )); then
      # Keep the pack files that did arrive whole (checked above) under their
      # final names, so a re-run skips them; they are new files under maps/v/
      # that no live catalogue references yet. Never replaces an existing file.
      trap '' PIPE
      kept=0
      for (( i = 0; i < nmap; i++ )); do
        dest="$root/maps/${map_dest[$i]}"
        if (( map_ok[i] )) && [[ ! -e "$dest" ]]; then
          mkdir -p "$(dirname "$dest")"; chmod a+r "$stage/${map_src[$i]}"; mv "$stage/${map_src[$i]}" "$dest"
          kept=$((kept + 1))
        fi
      done
      (( kept == 0 )) || echo "kept $kept complete pack file(s) for the next run (not published)" >&2 || true
      if (( complete )); then die "SHA-256 check failed - nothing published. Re-run to retry."; fi
      die "upload incomplete or damaged - nothing published. Re-run to retry."
    fi
    what="$nmap uploaded map/POI file(s), $ncheck file(s) already on the server${web_stamp:+, web build}${apk_name:+, Android app}"
    if (( catalog )); then what="$what, catalog.json"; fi
    echo "Checked SHA-256: $what."
    if (( catalog )); then
      [[ -s "$stage/catalog.json" ]] || die "catalog.json is empty - nothing changed on the server"
    fi

    # 2. Prepare the web release inside the staging directory.
    if [[ -n "$web_stamp" ]]; then
      rel="releases/web-$web_stamp"
      [[ ! -e "$root/$rel" ]] || die "$root/$rel already exists - nothing changed on the server"
      mkdir "$stage/web"
      tar -xzf "$stage/.qth-deploy/web.tgz" -C "$stage/web" --no-same-owner --no-same-permissions
      [[ -f "$stage/web/index.html" ]] || die "the web build has no index.html - nothing changed on the server"
      find "$stage/web" -type f -name '*.symbols' -delete   # debug symbols: not needed to run
      # Files that did not change since the live release keep its mtime:
      # nginx's ETag is mtime + size, and every build writes fresh mtimes, so
      # without this each deploy would make browsers download everything
      # again (CanvasKit, the reference lists, the basemap: ~16 MB) instead
      # of a 304. Before gzip below, which copies the mtime to the .gz.
      # (cmp: diffutils, Essential on Debian / Ubuntu; skipped if missing.)
      if [[ -d "$root/web/" ]] && command -v cmp >/dev/null; then
        kept=0
        while IFS= read -r -d '' f; do
          prev="$root/web/$f"
          if [[ -f "$prev" ]] && cmp -s -- "$stage/web/$f" "$prev"; then
            touch -c -m -r "$prev" -- "$stage/web/$f" && kept=$(( kept + 1 ))
          fi
        done < <(cd "$stage/web" && find . -type f -print0)
        echo "web: $kept unchanged files keep their ETag"
      fi
      # Pre-compressed copies for nginx `gzip_static on` (saves CPU per request).
      find "$stage/web" -type f -size +1k \( -name '*.js' -o -name '*.mjs' -o -name '*.wasm' -o -name '*.json' \
          -o -name '*.tsv' -o -name '*.css' -o -name '*.html' -o -name '*.svg' -o -name '*.otf' \
          -o -name '*.ttf' -o -name 'NOTICES' \) -exec gzip -k -9 -n -f {} +
      chmod -R a+rX "$stage/web"
    fi

    # 3. Go live: map files, then the web switch, then the catalogue (last).
    for (( i = 0; i < nmap; i++ )); do
      dest="$root/maps/${map_dest[$i]}"
      mkdir -p "$(dirname "$dest")"
      chmod a+r "$stage/${map_src[$i]}"
      mv -f "$stage/${map_src[$i]}" "$dest"
      echo "map: maps/${map_dest[$i]}"
    done
    if [[ -n "$web_stamp" ]]; then
      mv "$stage/web" "$root/$rel"
      # First deploy over a plain directory: keep it aside.
      if [[ -d "$root/web" && ! -L "$root/web" ]]; then
        mv "$root/web" "$root/web.before-symlink-$web_stamp"
        echo "moved the old $root/web directory to $root/web.before-symlink-$web_stamp"
      fi
      ln -sfn "$rel" "$root/web.next"
      mv -Tf "$root/web.next" "$root/web"
      echo "web: $root/web -> $rel"
      # Prune old releases (names sort by time stamp).
      old="$(find "$root/releases" -mindepth 1 -maxdepth 1 -type d -name 'web-*' | sort | head -n -"$web_keep")"
      if [[ -n "$old" ]]; then
        echo "$old" | while IFS= read -r dir; do rm -rf -- "$dir"; echo "removed old release $dir"; done
      fi
      # Leftover upload of the old two-step deploy.
      rm -f -- "$root"/releases/web-*.tgz
    fi
    if (( catalog )); then
      chmod a+r "$stage/catalog.json"
      mv -f "$stage/catalog.json" "$root/maps/catalog.json"
      echo "catalogue published: $root/maps/catalog.json"
    fi
    if (( prune )); then prune_maps "$root"; fi
    if [[ -n "$apk_name" ]]; then
      (( apk_page && apk_latest )) || die "manifest: an apk without its page / latest.json"
      mkdir -p "$root/android"
      chmod a+r "$stage/.qth-deploy/android/$apk_name" "$stage/.qth-deploy/android/index.html" \
                "$stage/.qth-deploy/android/latest.json"
      mv -f "$stage/.qth-deploy/android/$apk_name" "$root/android/$apk_name"
      mv -f "$stage/.qth-deploy/android/index.html" "$root/android/index.html"
      ln -sfn "$apk_name" "$root/android/qth-dashboard.apk.next"
      mv -Tf "$root/android/qth-dashboard.apk.next" "$root/android/qth-dashboard.apk"
      mv -f "$stage/.qth-deploy/android/latest.json" "$root/android/latest.json"
      echo "android: $root/android/$apk_name (page, latest.json, qth-dashboard.apk link)"
      # Keep the newest <keep> APKs by version code (the +N of the name); the
      # one just published always stays.
      old="$(cd "$root/android" && find . -maxdepth 1 -type f -name 'qth-dashboard-*+*.apk' -printf '%f\n' |
             sort -t+ -k2,2n | head -n -"$apk_keep" | grep -vxF "$apk_name" || true)"
      if [[ -n "$old" ]]; then
        echo "$old" | while IFS= read -r f; do rm -f -- "$root/android/$f"; echo "removed old APK android/$f"; done
      fi
    fi
    ;;
  disk-free)
    root="$1"
    free_bytes "$root"
    du -scb "$root/releases" "$root/maps" 2>/dev/null | tail -n 1 | cut -f1 || true
    ;;
  prune-maps)
    prune_maps "$1" "${2:-}"
    ;;
  *)
    die "unknown command: $cmd" ;;
esac
