#!/usr/bin/env bash
# Renders the server config files (nginx site, refresh unit + timer, cron
# line, logrotate, env file) for YOUR root, user and domain into a staging
# directory, for you to review and copy into /etc. Needs no root and changes
# nothing outside the output directory. See docs/hosting.md §1.1.
#
# The files in deploy/ are written for the defaults (root /home/qth, user qth,
# domain qth.example.org); this script substitutes exactly those values.
#
# Usage:
#   bash deploy/render-server-config.sh [--root DIR] [--user NAME] [--group NAME]
#                                       [--domain NAME] [--out DIR]
#   --root DIR     installation root (default /home/qth); web/, releases/,
#                  maps/, .deploy/ and the qth-dashboard checkout live in it
#   --user NAME    the unprivileged owner of the root (default qth)
#   --group NAME   its group (default: same as --user)
#   --domain NAME  the site's domain (default qth.example.org)
#   --out DIR      output directory (default ./server-config; must not exist
#                  or be empty)
#
# Example (root /var/www/qth owned by user qth):
#   bash deploy/render-server-config.sh --root /var/www/qth --domain qth.my.org
set -euo pipefail

src="$(cd "$(dirname "$0")" && pwd)"
root=/home/qth; user=qth; group=""; domain=qth.example.org; out=./server-config
while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) root="${2:?}"; shift 2 ;;
    --user) user="${2:?}"; shift 2 ;;
    --group) group="${2:?}"; shift 2 ;;
    --domain) domain="${2:?}"; shift 2 ;;
    --out) out="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done
group="${group:-$user}"
root="${root%/}"

# Plain values only: they go into sed replacements and config files.
[[ "$root" =~ ^/[A-Za-z0-9._/-]+$ && "$root" != *..* ]] || { echo "--root must be an absolute path of [A-Za-z0-9._/-]" >&2; exit 1; }
[[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "--user must be a plain user name" >&2; exit 1; }
[[ "$group" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "--group must be a plain group name" >&2; exit 1; }
[[ "$domain" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "--domain must be a host name" >&2; exit 1; }
if [[ -e "$out" && -n "$(ls -A "$out" 2>/dev/null)" ]]; then
  echo "$out exists and is not empty: choose another --out" >&2; exit 1
fi
mkdir -p "$out"

render() {  # $1 = source (relative to deploy/), $2 = output name
  tr -d '\r' < "$src/$1" | sed \
    -e "s#/home/qth#$root#g" \
    -e "s#qth\.example\.org#$domain#g" \
    -e "s#^User=qth\$#User=$user#" \
    -e "s#^Group=qth\$#Group=$group#" \
    -e "s#--uid=qth --gid=qth#--uid=$user --gid=$group#" \
    -e "s#^\(\#\{0,1\}30 3 \* \* 1  \)qth  #\1$user  #" \
    -e "s#su qth qth#su $user $group#" \
    -e "s#create 0644 qth qth#create 0644 $user $group#" \
    -e "s#^QTH_USER=qth\$#QTH_USER=$user#" \
    -e "s#sudo -u qth #sudo -u $user #g" \
    > "$out/$2"
}
render nginx/qth.conf                     qth.conf
render refresh/qth-refresh.service        qth-refresh.service
render refresh/qth-refresh.timer          qth-refresh.timer
render refresh/qth-refresh-notify@.service qth-refresh-notify@.service
render refresh/qth-refresh.cron           qth-refresh.cron
render refresh/qth-refresh.logrotate      qth-refresh.logrotate
render refresh/qth-refresh.env.example    qth-refresh.env

# Nothing of the defaults may survive a change of root.
if [[ "$root" != /home/qth ]] && grep -l '/home/qth' "$out"/* >/dev/null 2>&1; then
  echo "BUG: /home/qth left in: $(grep -l '/home/qth' "$out"/* | tr '\n' ' ')" >&2; exit 1
fi

cat <<MSG
Rendered for root $root, user $user:$group, domain $domain into $out/:
$(cd "$out" && ls -1 | sed 's/^/  /')
Review them, then install (as root, see docs/hosting.md):
  sudo cp $out/qth.conf /etc/nginx/sites-available/qth.conf
  sudo cp $out/qth-refresh.env /etc/qth-refresh.env
  sudo cp $out/qth-refresh.service $out/qth-refresh.timer /etc/systemd/system/
  # or, cron instead of the timer:
  sudo cp $out/qth-refresh.cron /etc/cron.d/qth-refresh
  sudo cp $out/qth-refresh.logrotate /etc/logrotate.d/qth-refresh
The deploy scripts take the same root: --root $root (deploy.sh),
-Root $root (deploy.ps1) or QTH_DEPLOY_ROOT=$root.
MSG
