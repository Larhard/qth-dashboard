#!/usr/bin/env bash
# Deploys the QTH Planner (web) and/or offline map / POI packs to your own
# server over ssh, in one go: deploy/build.sh (no ssh), then deploy/upload.sh
# (all ssh at the end). Run the two yourself to build now and upload later,
# e.g. when your ssh key asks for a passphrase and you don't want to wait for
# the build (docs/hosting.md §3). Server setup and nginx config:
# docs/hosting.md, deploy/nginx/qth.conf.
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
# They all come after the build, one right after the other.
# Everything goes in one tar stream; the server checks every file's SHA-256
# before anything goes live (deploy/qth-remote.sh apply).
#
# Examples:
#   deploy/deploy.sh --host qth@qth.example.org --web
#   deploy/deploy.sh --host qth@qth.example.org --maps --subdir v/2026-12-20 --verify
#   deploy/deploy.sh --host qth@qth.example.org --maps --catalog-only   # maps on GitHub
#   # the same as --web, in two steps:
#   deploy/build.sh
#   deploy/upload.sh --host qth@qth.example.org
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
host="${QTH_DEPLOY_HOST:-}"
remote_root="${QTH_DEPLOY_ROOT:-/home/qth}"
do_web=0; do_maps=0; skip_build=0; dry=0; base_href="/"
build_args=(); upload_args=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) host="${2:?}"; shift 2 ;;
    --root) remote_root="${2:?}"; shift 2 ;;
    --port|--identity|--ssh-option|--keep|--subdir|--min-free-mb)
            upload_args+=("$1" "${2:?}"); shift 2 ;;
    --no-mux|--verify|--prune-maps|--catalog-only) upload_args+=("$1"); shift ;;
    --web) do_web=1; shift ;;
    --skip-build) skip_build=1; shift ;;
    --base-href) base_href="${2:?}"; shift 2 ;;
    --maps) do_maps=1; upload_args+=(--maps)
            if [[ $# -gt 1 && "$2" != --* ]]; then upload_args+=("$2"); shift; fi
            shift ;;
    --dry-run) dry=1; shift ;;
    -h|--help) sed -n '2,57p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done

# Checked here too, so a mistake fails before a build of several minutes.
[[ -n "$host" ]] || { echo "Missing --host USER@HOST (or QTH_DEPLOY_HOST)." >&2; exit 1; }
[[ $do_web -eq 1 || $do_maps -eq 1 ]] || { echo "Nothing to do: give --web and/or --maps." >&2; exit 1; }
[[ "$remote_root" =~ ^/[A-Za-z0-9._/-]*$ && "$remote_root" != *..* ]] ||
  { echo "--root must be an absolute path of letters, digits, . _ - and /" >&2; exit 1; }
command -v ssh >/dev/null || { echo "ssh not found." >&2; exit 1; }
upload_args+=(--host "$host" --root "$remote_root")
if [[ $dry -eq 1 ]]; then build_args+=(--dry-run); upload_args+=(--dry-run); fi

# 1. Build (no ssh): a bundle under dist/deploy/.
if [[ $do_web -eq 1 ]]; then
  [[ $skip_build -eq 0 ]] || build_args+=(--skip-build)
  bash "$here/build.sh" --base-href "$base_href" ${build_args[@]+"${build_args[@]}"} ||
    { echo "Build failed: nothing uploaded." >&2; exit 1; }
  out="$(cd "$here/.." && pwd)/dist/deploy"
  if [[ $dry -eq 1 ]]; then
    upload_args+=(--web --bundle "$out/dry-run")   # not there: upload shows "none yet"
  else
    upload_args+=(--web --bundle "$out/$(tr -d '\r\n' < "$out/LATEST")")
  fi
  echo
fi

# 2. Upload (all ssh happens here).
exec bash "$here/upload.sh" "${upload_args[@]}"
