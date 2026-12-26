# Self-hosting — web planner and map / POI packs on your own server

The phone app does not need a server: it works offline, and by default it
downloads offline maps from this project's GitHub release. This page is for
running your own copy on a VPS with **nginx**:

- the **QTH Planner** web app at `https://qth.example.org/`;
- a **pack store** at `https://qth.example.org/maps/`: `catalog.json` plus
  the offline-map files (and POI packs) that the phone downloads with resume
  (HTTP Range) and SHA-256 checks.

Everything here is in `deploy/`:

| file | what it is |
|---|---|
| `deploy/nginx/qth.conf` | nginx site: HTTPS, the planner, `/maps/`, caching, CORS, CSP |
| `deploy/build.ps1`, `deploy/build.sh` | build the planner into a deploy bundle on your PC (no ssh; Windows / Linux) |
| `deploy/upload.ps1`, `deploy/upload.sh` | upload a bundle and/or map / POI packs over ssh (builds nothing) |
| `deploy/deploy.ps1`, `deploy/deploy.sh` | both in one go: build, then upload |
| `deploy/qth-remote.sh` | small helper the deploy scripts copy to the server and run there |
| `deploy/render-server-config.sh` | renders the nginx site, refresh unit / cron / logrotate / env file for another root, user or domain (§1.1) |
| `deploy/refresh/` | unattended POI pack refresh on the server: systemd service + timer, cron line, logrotate, failure mail |

`qth.example.org` stands for your domain throughout.

> **Small or shared VPS?** (e.g. 4 GB RAM, ≤ 10 GB disk, other services on
> the same machine.) Read [§11](#11-small-shared-vps-4-gb-ram--10-gb-disk) first:
> the recommended setup there keeps the big offline-map files on GitHub
> Releases and only the planner, the catalogue and the small POI packs on
> the VPS.

## Contents
1. [Server layout](#1-server-layout)
2. [Set up the server](#2-set-up-the-server)
3. [Deploy the web planner](#3-deploy-the-web-planner)
4. [Publish map and POI packs](#4-publish-map-and-poi-packs)
5. [GitHub Releases instead, or mixed](#5-github-releases-instead-or-mixed)
6. [Point the app at your catalogue](#6-point-the-app-at-your-catalogue)
7. [Bandwidth and disk](#7-bandwidth-and-disk)
8. [Check and troubleshoot](#8-check-and-troubleshoot)
9. [Refresh POI packs on the server automatically](#9-refresh-poi-packs-on-the-server-automatically)
10. [Offline map renders: on the PC](#10-offline-map-renders-on-the-pc)
11. [Small, shared VPS (4 GB RAM / 10 GB disk)](#11-small-shared-vps-4-gb-ram--10-gb-disk)

## 1. Server layout

Everything lives in **one root directory** owned by one unprivileged user.
The default is the home of a dedicated user `qth`, which keeps it apart from
the server's other projects; §1.1 shows how to use another root.

```
/home/qth/                                 the root (mode 711, see 2.2)
├── web -> releases/web-20261220-101500    symlink to the live planner (switched atomically), served at /
├── releases/
│   ├── web-20261220-101500/               one directory per deploy (newest 2 kept)
│   └── web-20261218-090000/
├── maps/                                  served at https://qth.example.org/maps/
│   ├── catalog.json                       the catalogue (no-cache)
│   └── v/
│       ├── 2026-12-18/pl-country.mbtiles             files of one publication:
│       └── 2026-12-20/pl-mountains.mbtiles.part1     never changed, cached forever
├── android/                               served at /android/: APK download page (docs/android-distribution.md)
│   ├── index.html, latest.json            page + newest version (no-cache)
│   ├── qth-dashboard-1.20.0+41.apk        versioned APKs (newest 2 kept, cached forever)
│   └── qth-dashboard.apk -> qth-dashboard-1.20.0+41.apk   always the newest
├── .deploy/qth-remote.sh                  deploy helper
├── .ssh/authorized_keys                   your PC's key (deploy login)
├── qth-dashboard/                         git checkout for the POI refresh (§9, optional)
│   └── .playgrounds_cache/                its per-country download cache
├── dart-sdk/                              Dart SDK, if not installed with apt (§9.1, optional)
└── log/refresh.log                        only with the cron variant of the refresh (§9.1)
/var/www/letsencrypt/                      certbot webroot, root-owned (optional, see 2.3)
```

Only `web/`, `maps/` and `android/` are reachable over HTTP: nginx's `root`
points at `web/`, `/maps/` and `/android/` are `alias`es of `maps/` and
`android/`; nothing maps a URL to the root
itself, so `.ssh`, `.deploy`, the checkout and caches can't be requested
(and any path with a dot-segment is refused with 404 as well). Nothing in
the root needs to be writable by nginx.

The certbot webroot stays outside the root, owned by root: certbot writes
there, and the `qth` user can't plant challenge files for the domain.

### 1.1 Using a different root (e.g. `/var/www/qth`)

The root is one setting everywhere; every other path (`web`, `releases`,
`maps`, `.deploy`, the checkout, the disk budget) is derived from it:

| where | setting |
|---|---|
| deploy scripts (PC) | `--root /var/www/qth` / `-Root /var/www/qth`, or `QTH_DEPLOY_ROOT=/var/www/qth` in the environment |
| refresh (`/etc/qth-refresh.env`) | `QTH_ROOT=/var/www/qth` (and `QTH_USER=` if the user isn't `qth`) |
| nginx site, systemd unit, cron line, logrotate | render them: `bash deploy/render-server-config.sh --root /var/www/qth [--user NAME] --domain YOUR.DOMAIN` |

`render-server-config.sh` writes all server-side files (nginx `qth.conf`,
`qth-refresh.service` / `.timer`, `qth-refresh.cron`, `qth-refresh.logrotate`,
`qth-refresh.env`) into `./server-config/` for you to review and copy; it
needs no root and changes nothing else. (systemd and nginx can't take the
root from a variable in `User=`, `root`, `alias` etc., hence the rendering.)
With the defaults it reproduces the repository's files unchanged.

For a root outside `/home`: create it as root and hand it to the user
(`sudo mkdir -p /var/www/qth && sudo chown qth:qth /var/www/qth`); the
`chmod 711` step of 2.2 is only needed for a home directory (`/var/www` is
already traversable). Everything else in this page is the same, with
`/home/qth` read as your root.

**Versioned pack names.** Pack files are cached by browsers and proxies for a
year (`immutable`) when they are under `/maps/v/`. So never overwrite a file
there: put each publication in a new directory named by date (add a short
hash if you publish twice a day, e.g. `v/2026-12-20-3f9a1c2`). Only
`catalog.json` is ever replaced, and it is served `no-cache`. Files directly
under `/maps/` (outside `v/`) are cached for 1 hour only, for anyone who
prefers flat, unversioned names.

## 2. Set up the server

Tested with `nginx -t` on nginx 1.30; any nginx ≥ 1.18 works (Debian 11+,
Ubuntu 20.04+). Commands are for Debian / Ubuntu.

### 2.1 DNS and packages
Point an `A` (and `AAAA`) record for `qth.example.org` at the VPS, then:
```bash
sudo apt update
sudo apt install nginx certbot python3-certbot-nginx
```

### 2.2 The `qth` user and its home
The deploy scripts log in as the ordinary user `qth` with an ssh key; they
never need root and store no password. After this setup, nothing needs root
except installing the nginx site, certbot and the systemd units.
```bash
sudo adduser --disabled-password --gecos "" qth
sudo chmod 711 /home/qth                 # nginx may pass through, not list (see below)
sudo -u qth mkdir -p /home/qth/releases /home/qth/maps /home/qth/.ssh
sudo -u qth chmod 700 /home/qth/.ssh
# paste your PC's public key (e.g. C:\Users\you\.ssh\id_ed25519.pub) into:
sudo -u qth nano /home/qth/.ssh/authorized_keys
sudo mkdir -p /var/www/letsencrypt       # certbot webroot (2.3), root-owned
```
(`/home/qth/web`, the release symlink, appears with the first web deploy.)

**Why `chmod 711`.** nginx runs as `www-data`, which must pass *through*
`/home/qth` to reach `web/` and `maps/`. Debian / Ubuntu create homes as
`750` or `700`, and then every request fails (`404` / `403`, §8). `711` gives
others only the search (`x`) bit: they can open a path they already know,
but can't list the home. `.ssh` stays `700` (sshd insists), and the
helper unpacks with `umask 022`, so the served files are world-readable
while nothing in the home is writable by nginx. If you prefer not to touch
the mode, an ACL does the same for nginx alone:
`sudo setfacl -m u:www-data:x /home/qth` (package `acl`). Neither makes the
rest of the home reachable over HTTP: nginx only maps URLs to `web/` and
`maps/` (§1).

On the PC, check `ssh qth@qth.example.org true` logs in with the key (a
`Host` entry in `~/.ssh/config` with `IdentityFile` saves typing). If the key
has a passphrase, load it into ssh-agent once (§3.1) and deploys ask for
nothing.

### 2.3 Certificate (Let's Encrypt)
Get the first certificate while the default nginx site still answers on
port 80 (`certonly` does not touch your nginx files):
```bash
sudo certbot certonly --nginx -d qth.example.org \
     --deploy-hook "systemctl reload nginx"
```
Renewal runs by itself (`systemctl list-timers | grep certbot`); the hook
reloads nginx after each renewal. Check it with `sudo certbot renew --dry-run`.

Alternatively, once the site below is running, the webroot method works
too: `qth.conf` serves `/.well-known/acme-challenge/` from
`/var/www/letsencrypt` on port 80:
`sudo certbot certonly --webroot -w /var/www/letsencrypt -d qth.example.org`.

### 2.4 Install the site
Render the site for your domain (and root, §1.1) on the PC, from the
repository (Git Bash on Windows), and copy it to the server:
```bash
bash deploy/render-server-config.sh --domain YOUR.DOMAIN      # [--root DIR] [--user NAME]
scp -r server-config qth@YOUR.DOMAIN:
```
Then on the server:
```bash
sudo cp /home/qth/server-config/qth.conf /etc/nginx/sites-available/qth.conf
sudo ln -s ../sites-available/qth.conf /etc/nginx/sites-enabled/qth.conf
sudo rm /etc/nginx/sites-enabled/default        # it also listens on port 80
sudo nginx -t && sudo systemctl reload nginx
```
(On distributions without `sites-*`, put it in `/etc/nginx/conf.d/qth.conf`.)

What `nginx -t` may say:
- `the "listen ... http2" directive is deprecated` (nginx ≥ 1.25.1) — harmless;
  the file explains the modern form.
- `duplicate extension "…"` — your `mime.types` already has a type the file
  adds; harmless.

Options in the file, commented out:
- **HSTS** (`Strict-Transport-Security`). Enable it once HTTPS works for good.
- **Per-IP limits** for `/maps/` (`limit_conn`, `limit_rate`) to protect a
  small VPS or its traffic quota.

**Planner on a sub-path** (e.g. `https://example.org/qth/` next to another
site): build with `--base-href /qth/` and, in `qth.conf`, serve it with
`location /qth/ { alias /home/qth/web/; }` instead of `root` (your root's
`web/`, with the trailing slash). Adjust the `map $uri` patterns if `/maps/`
moves too, and the planner's address location (§3.3) to
`location ~ ^/qth/(map|poi|bandplan|guides|search)(/|$) { rewrite ^ /qth/index.html last; }`.

## 3. Deploy the web planner

Two steps, which you can run together or apart: **build** (several minutes,
no ssh, no network to your server) and **upload** (ssh; the only step that
may ask for your key's passphrase, and it asks at its very start).

```powershell
# Windows (PowerShell, from the repo root; uses the built-in OpenSSH client)
.\deploy\build.ps1                                          # -> dist\deploy\web-<UTC time>\
.\deploy\upload.ps1 -HostName qth@qth.example.org          # uploads the latest bundle
# or both in one go (the ssh part comes after the build):
.\deploy\deploy.ps1 -HostName qth@qth.example.org -Web
.\deploy\deploy.ps1 -HostName qth@qth.example.org -Web -DryRun     # show the steps only
```
```bash
# Linux / macOS / Git Bash
./deploy/build.sh
./deploy/upload.sh --host qth@qth.example.org
# or both in one go:
./deploy/deploy.sh --host qth@qth.example.org --web
```

**The bundle.** `build` writes `dist/deploy/web-<UTC time>/` (gitignored)
with `web.tgz` (the build without Flutter's `*.symbols`) and `bundle.json`
(commit, whether the checkout had uncommitted changes, app version, base
href, SHA-256, sizes, build time), and records it in `dist/deploy/LATEST`;
the newest 3 bundles are kept (`-KeepBundles` / `--keep-bundles`). It ends
by printing the upload command. `upload` takes the latest bundle (or
`-Bundle DIR` / `--bundle DIR`), shows its version, commit, age and size,
warns if the checkout has moved on since, and only then connects. Uploading
the same bundle again is fine: the server names each release after the
upload time. A bundle built on Windows uploads from Linux and vice versa.

What happens:
1. `build` builds the planner with `scripts/build_web.* --base-href / --local-canvaskit`
   (`-SkipBuild` / `--skip-build` deploys the existing `build/web`).
   `--local-canvaskit` serves Flutter's renderer (CanvasKit, WebAssembly) from
   your server instead of Google's CDN, so the browser talks only to your
   server, the map tile servers and Google Fonts (Flutter's fallback fonts).
2. Checks the build against the CSP in `deploy/nginx/qth.conf` (CanvasKit
   location, hash of the inline script in `index.html`) and warns if the
   server would block something.
   Then (re)writes `offline_manifest.json` and stamps the service worker
   `qth_sw.js` for exactly this build (`tool/web_offline_manifest.dart`,
   §3.2); a build that could not work offline is refused.
3. `upload` sends the bundle as one `.tgz` over a single ssh connection. The server
   first checks it keeps at least 1 GB free afterwards (`-MinFreeMB` /
   `--min-free-mb`) and otherwise refuses before anything is sent; then
   it checks the upload's SHA-256, unpacks it into a staging directory,
   writes `.gz` copies of text files for nginx's `gzip_static`, moves it to
   `releases/web-<UTC time>/` and switches the `web` symlink in one step:
   visitors never see a half-uploaded site, and a failed or interrupted
   deploy changes nothing.
4. Keeps the newest 2 releases (`-Keep` / `--keep`), about 120 MB each on
   the server (Flutter's debug `*.symbols` files are not uploaded).

**Roll back** to an older release on the server:
```bash
cd /home/qth && ls releases/
ln -sfn releases/web-20261218-090000 web.next && mv -Tf web.next web
```

Settings can also come from the environment: `QTH_DEPLOY_HOST`,
`QTH_DEPLOY_PORT`, `QTH_DEPLOY_ROOT` (default `/home/qth`; §1.1),
`QTH_DEPLOY_IDENTITY` (a key file).

### 3.1 ssh connections and passphrase prompts

Only `upload` (and `deploy`, after its build) uses ssh. It opens as few
connections as it can, and without ssh-agent each connection asks for the
key's passphrase once:

| upload | connections |
|---|---|
| web bundle (`-Web` / `--web`, the default) | 1 |
| `-Maps -CatalogOnly` / `--maps --catalog-only` | 1 |
| `-Maps` / `--maps` with pack files (with or without `-Web`) | 2: the first asks the server which files it already has; the second uploads everything |
| the same from `upload.sh` / `deploy.sh` on Linux / macOS | 1 (the second step reuses the first connection, OpenSSH `ControlMaster`; `--no-mux` turns it off) |
| `build`, `-DryRun` / `--dry-run` | 0 |

All local work (reading the bundle, the SHA-256 of pack files, cached by
path, size and mtime in `dist/deploy/sha256-cache*.tsv`) is done before the
first connection, and the connections follow each other directly: every
prompt comes in the first moments of `upload`, and the rest runs
unattended. At its start, `upload` also says whether ssh-agent holds a key
(`ssh-add -l`; it never changes the agent or a service) and, if not, prints
the setup below.

Each connection also re-installs the server helper (`.deploy/qth-remote.sh`)
from your checkout, so it always matches the script. If the server answers
`helper protocol N, deploy script expects M`, your `deploy/` files come from
different versions: update the checkout and run the deploy again.

For **no prompts at all**, load the key into ssh-agent once per login:
```powershell
# Windows (the agent service, once, in an administrator PowerShell):
Get-Service ssh-agent | Set-Service -StartupType Automatic; Start-Service ssh-agent
# then, as yourself (the key stays loaded across reboots):
ssh-add $HOME\.ssh\id_ed25519
```
```bash
# Linux / macOS / Git Bash: per shell session
eval "$(ssh-agent)"; ssh-add
# or once for all sessions, in ~/.ssh/config (asks on the first use only):
#   Host *
#     AddKeysToAgent yes
```
(The Windows agent and Git Bash's `ssh` are separate: `upload.ps1` /
`deploy.ps1` use the Windows one, `upload.sh` / `deploy.sh` under Git Bash
its own.)

**Caching.** Flutter's web output has no content hashes in its file names
(`main.dart.js`, `canvaskit/canvaskit.wasm`, `assets/…` keep their names
between builds), and those files must all come from the same build. So
nginx serves the planner with `Cache-Control: no-cache`: browsers keep their
copy and revalidate it with the ETag on each visit. Unchanged files cost a
tiny `304 Not Modified`, a new deploy is picked up immediately, and an old
CanvasKit is never mixed with a new app. Icons are cached for a day.
nginx's ETag is the file's mtime + size; every build writes fresh mtimes, so
`deploy/qth-remote.sh` gives each file that is byte-identical to the live
release that release's mtime (before the `.gz` copies are made): after a
deploy, unchanged files (CanvasKit, unchanged reference lists, the basemap)
still answer `304`, and only the changed ones are downloaded again.

### 3.2 Offline mode ("Make available offline…")

The planner can keep itself and the reference data in the browser, so it
opens **without a network** (a laptop in the field, a train). It is off until
the user opts in: menu ⋮ → **Make available offline…**.

**For the user.** The dialog lists download groups with their sizes; the app
and the POI lists are ticked by default:

| group | what | size (Dec 2026) |
|---|---|---|
| App | `index.html`, `main.dart.js`, CanvasKit (only the variant this browser loads), icons, fonts | ~11 MB (17.7 MB both variants) |
| POI lists | `assets/refs/*.tsv` except playgrounds | ~37 MB |
| Playgrounds | `assets/refs/playground.tsv` (world) | ~33 MB |
| Cities and ports | `cities*.tsv`, `ports.tsv` | ~16 MB |
| Activation zones | `assets/zones/` (1 059 small files) | ~16 MB |
| Offline basemap | `assets/basemap/` | ~5 MB |
| Bandplan and program guides | the rest of `assets/` | < 1 MB |

It shows the space the browser grants the site (`navigator.storage.estimate()`)
and asks for **persistent storage** (`navigator.storage.persist()`), then
downloads with a progress bar and **Cancel** (a cancelled first download leaves
nothing behind). **Remove offline data** deletes it all again; waypoints,
activations and settings (localStorage) are not touched. A small pin in the
toolbar means "offline ready". **Map tiles are not downloaded** here
(OpenStreetMap's tile usage policy forbids bulk downloads). The online maps'
tiles you have *viewed* are kept by the separate map tile cache (menu ⋮ →
**Map tile cache…**, default 100 MB, least recently used tiles removed first;
`docs/tile-cache.md`), so a viewed area still shows offline; elsewhere pick
*Tiles → Basemap only*.
Groups that are not kept still load from the network when online.

**Limits per browser.**

| browser | notes |
|---|---|
| Chrome / Edge (Windows, Linux, macOS) | works; a site may use up to ~60 % of the disk; `persist()` is granted on its own for sites you use (bookmarked / installed / visited often), otherwise data can be evicted under disk pressure |
| Firefox | works; `persist()` shows a permission prompt; without it data can be evicted when the disk is full. **private windows**: service workers are off in most versions — the dialog then says offline mode is unavailable |
| Safari (macOS) | works, but Safari can delete a site's storage after **7 days without a visit** (unless added to the Dock as a web app); `persist()` is mostly refused |
| any browser, private / incognito window | data is gone when the window closes |
| plain `http://` (not localhost) | unavailable: service workers need https |

**How it works.**
- `tool/web_offline_manifest.dart` runs after every `flutter build web`
  (`scripts/build_web.*`, `deploy/deploy.*`). It writes
  `build/web/offline_manifest.json` (every file the browser may keep: path,
  size, SHA-256, group; `version` = hash of all of them) and stamps that
  version into `build/web/qth_sw.js`. Same build → same version; any changed
  file → new version → new worker bytes.
- `web/qth_offline.js` (loaded by `index.html`) does the download in the page:
  each file is checked against its size and SHA-256 before it is stored in the
  Cache Storage cache `qth-offline-v-<version>`, so a file from another deploy
  is never kept. Only then is the service worker `web/qth_sw.js` registered.
- The worker serves that build's files from its own version's cache
  (cache-first); a page opened at one of the planner's addresses (`/bandplan`,
  `/poi/…`, §3.3) gets that version's `index.html`, so bookmarks open offline
  too. Everything else is left alone: map tiles (the page's
  own IndexedDB tile cache handles them, `docs/tile-cache.md`), Overpass,
  `/maps/`, `qth_sw.js`, `offline_manifest.json`. A file of the build whose
  group was not chosen (e.g. the city lists when only "POI lists" is ticked)
  comes from the server the first time it is used and is then kept in the
  version's cache too (only if its size and SHA-256 match the manifest), so
  every later start reads it from the cache: with offline mode on, a start
  needs no network at all. Google Fonts files the page
  used are kept too (`qth-offline-ext`). Part A's table cache
  (`qth-ref-tables-*`) is separate and keeps working offline (its keys are the
  files' SHA-256).
- `web/flutter_bootstrap.js` is the planner's own Flutter loader: Flutter's
  service worker (deprecated) is not used. Once the user opted in it keeps
  the worker registered and asks it to check for an update once per visit
  when online (`registration.update()`: a fetch of the <1 kB `qth_sw.js`;
  re-registering alone does not check).

**Updates.** On a visit after a deploy the browser fetches the new
`qth_sw.js` (`no-cache`), and the new worker prepares the new version next to
the old one: files with an unchanged SHA-256 are copied from the old cache,
only changed ones are downloaded (a typical code-only deploy: a few MB; a POI
refresh: the changed lists; files kept on use, above, are copied over too when
unchanged). It then **waits**: the planner shows a snack and a toolbar button
**New version — reload**. That click, or the next start of the planner
(`qthOffline.boot`, before the app loads: the page reloads once into the new
version), switches — all open planner tabs reload — and the old version's
cache is deleted. So a deploy reaches a user on the first or second load after
it, and a page never mixes two builds. (A data file not yet kept offline
comes from the server, i.e. the newest build, and is not kept under the old
version.) A rollback on the server (§3) is just another version for browsers.
Opening the dialog while an update waits asks to reload first.

**Server.** Nothing to configure beyond `deploy/nginx/qth.conf`: `qth_sw.js`
and `offline_manifest.json` must be served `no-cache` (the default there; on
other hosts make sure they are not cached for long), and the worker lives at
the site root, so no `Service-Worker-Allowed` header is needed. Load: only
users who opt in download anything extra (once), and a deploy costs each of
them the changed files only. A sub-path install (`--base-href /qth/`) works:
the worker's scope is its directory.

**Developing.** `flutter run -d chrome` and other `localhost` pages never
register the worker unless the address has `?offline-dev=1` (kept in
localStorage; `?offline-dev=0` clears it). To test offline: build with
`scripts/build_web.*`, serve `build/web` on `http://127.0.0.1:PORT/?offline-dev=1`,
make it available offline, stop the server and reload. DevTools →
Application → Service workers / Cache storage shows the state; "Clear site
data" or the dialog's **Remove offline data** resets it.

### 3.3 Addresses (bookmarks) and updating an existing server

Each part of the planner has its own plain address, so it can be bookmarked,
shared or opened in a new tab:

| address | opens |
|---|---|
| `/` | the map where it was last left |
| `/map?lat=49.23&lon=19.98&z=12` | the map at that place and zoom; panning keeps the address current (rewritten ~0.6 s after the map stops, no new history entry per pan) |
| `/poi/<program>/<ref>`, e.g. `/poi/sota/SP/TA-010` | the map on that reference with its details open. The program id comes first because one code can exist in several programs (about 2 100 codes do, e.g. GMA + HEMA, or ZLOTA + WWFF at different places); the reference keeps its `/`, other special characters are percent-encoded (`/poi/wwff/W%20X`); letter case does not matter. A hand-typed `/poi/SP/TA-010` without a program is looked up in every program: found in one → opened and the address rewritten to the full form; in several → a short list to pick from; in none → "not found" |
| `/bandplan`, `/bandplan?band=20m&region=r1` | the bandplan; `band` opens that band, `region` (`r1`–`r3`) shows that region's plan without changing the settings |
| `/guides`, `/guides/sota` | the program guides, or one program's guide |
| `/search?q=Turbacz` | the map search with that query |

Opening a screen or a POI adds a browser history entry; closing it in the app
goes back; the browser's Back / Forward move between them. An address the
planner does not know under these prefixes (e.g. `/bandplan/x`) opens the
map with a short "Unknown address" note, an unknown reference says so the
same way; any other path is the server's plain 404.

**Server side.** nginx answers ONLY these prefixes with `index.html`
(`location ~ ^/(map|poi|bandplan|guides|search)(/|$)` in `qth.conf`, with the
same security headers and CSP as every other page and `no-cache` like
`/index.html`). Every other missing path is still a real 404 — a missing
`/assets/…` file must never come back as an HTML page, or the planner's
table cache and offline manifest would misread it. The prefix list lives in
`lib/planner/planner_routes.dart` (`plannerRoutePrefixes`) and is repeated in
`qth.conf` and in the offline worker (`web/qth_offline.js`);
`test/planner_routes_test.dart` fails when they differ. Other static hosts
need the same rule (serve `index.html` for those five prefixes only), or the
addresses work only when opened from inside the planner.

**Updating an existing server** (installed before addresses existed; the old
`qth.conf` 404s `/bandplan`). Update nginx first: the new config also works
with the old planner, so the order is safe.
```bash
# On the PC (Git Bash, repo root): render for your domain (and --root, §1.1)
bash deploy/render-server-config.sh --domain YOUR.DOMAIN --out server-config-new
scp server-config-new/qth.conf qth@YOUR.DOMAIN:
```
```bash
# On the server
sudo cp /etc/nginx/sites-available/qth.conf /etc/nginx/sites-available/qth.conf.bak-$(date +%F)
sudo cp /home/qth/qth.conf /etc/nginx/sites-available/qth.conf
sudo nginx -t && sudo systemctl reload nginx
# check: 200 + text/html for an address, 404 for a missing file
curl -sI https://YOUR.DOMAIN/bandplan | head -1
curl -sI https://YOUR.DOMAIN/assets/nope.json | head -1
```
If `nginx -t` fails, put the backup back
(`sudo cp /etc/nginx/sites-available/qth.conf.bak-… /etc/nginx/sites-available/qth.conf`)
and reload. Keep the backup outside `sites-enabled/` (nginx loads every file
there). Then deploy the planner as usual (§3). If you edited your installed
`qth.conf` by hand, compare it with the new one (`diff`) and carry your
changes over instead of overwriting them.

### 3.4 The Android app (APK download page)

`.\deploy\upload.ps1 -HostName qth@<host> -Android` publishes the APK that
`scripts\release.ps1` packed, with its download page, at `/android/`. Setup
(release signing key, nginx), every-release steps and the later move to
Google Play: [android-distribution.md](android-distribution.md).

## 4. Publish map and POI packs

### 4.1 Build and package
Render and package as in [offline-maps.md](offline-maps.md) (sections 2–4),
with `--base-url` set to where the files will be served:
```powershell
.\scripts\offline_maps\package_region.ps1 pl-mountains --base-url https://qth.example.org/maps/v/2026-12-20
```
The result is in `dist/offline-maps/release/`: the map file (or its
`.partN` pieces), `<id>.package.json` and `catalog.json`. POI packs, once
built by their tool, are entries of the same `catalog.json` and are
published the same way.

Check the catalogue before uploading:
```bash
dart tool/build_map_catalog.dart --check dist/offline-maps/release/catalog.json
```

### 4.2 Upload
```powershell
.\deploy\deploy.ps1 -HostName qth@qth.example.org -Maps -Subdir v/2026-12-20 -Verify
```
```bash
./deploy/deploy.sh --host qth@qth.example.org --maps --subdir v/2026-12-20 --verify
```
(`deploy` builds nothing for `-Maps` alone: `deploy\upload.ps1` /
`deploy/upload.sh` take the same options and do the same.)
- Every file of the pack directory except `catalog.json` and
  `*.package.json` goes to `/home/qth/maps/v/2026-12-20/`. Files already
  on the server with the same size are skipped.
- Everything (pack files, `catalog.json`, with `-Web` the planner too) goes
  in **one** stream over one ssh connection (§3.1) into a staging directory
  on the server. The server checks the SHA-256 of every uploaded file
  against your copy first (it reads them all: a few seconds per GB on each
  side); on a mismatch or an interrupted upload nothing is published.
- There is no resume inside a file: an interrupted upload is re-run, and
  the pack files that had arrived whole (and verified) were kept, so only
  the rest is sent again. For big uploads on a slow line, upload one region
  at a time.
- `-Verify` / `--verify` also checks the SHA-256 of the files that were
  skipped as already there (slow for GB files).
- `catalog.json` goes **last**, renamed into place in one step after all
  checks, so phones never see a catalogue that points at missing files.
- `-MapsDir` / `--maps DIR` uploads another directory.
- `-CatalogOnly` / `--catalog-only` uploads only `catalog.json` (the map
  files live on GitHub Releases; §5, §11).
- `-PruneMaps` / `--prune-maps` deletes, after publishing, every offline-map
  file (`*.mbtiles`, `*.mbtiles.partN`) under `maps/v/` that the new
  catalogue no longer lists: only **one map version** stays on the server.
  POI packs are never touched (their refresh tool retires old ones itself).
- Before uploading, the script checks the server will still have 1 GB free
  afterwards (`-MinFreeMB` / `--min-free-mb`); otherwise nothing is sent.
- At the end the script lists where the catalogue's part URLs point. They
  should all be under `https://qth.example.org/maps/v/…/` (or GitHub, if
  you mix on purpose).

**One catalogue, two writers.** If the server also refreshes POI packs by
itself (section 9), its `catalog.json` contains entries your PC copy lacks.
Before packaging a map region, fetch the live catalogue into the release
directory, so the upload doesn't drop them:
`curl -fo dist/offline-maps/release/catalog.json https://qth.example.org/maps/catalog.json`
(Windows: `curl.exe`). And don't run a map upload while the refresh is running.

The catalogue builder keeps the other regions in `catalog.json` with their
old URLs. Keep their old `v/<date>/` directories on the server as long as
the catalogue lists them; delete a directory only when no region points into
it any more.

The phone checks each part's SHA-256 after download, and the whole map's at
the end, so a damaged file on the server can never be installed: the user
gets a "checksum mismatch" message instead.

## 5. GitHub Releases instead, or mixed

- **Only GitHub.** The default: publish as in
  [offline-maps.md §5](offline-maps.md#5-publish). Anyone can do the same on
  a fork: package with
  `--base-url https://github.com/<owner>/<repo>/releases/download/<tag>`,
  upload all files to that release, and use
  `https://github.com/<owner>/<repo>/releases/download/<tag>/catalog.json`
  as the catalogue address. GitHub limits each file to 2 GiB (the packager
  splits larger maps into parts).
- **Catalogue on your server, files on GitHub.** Package with the GitHub
  `--base-url`, upload the map files to the GitHub release, and deploy only
  `catalog.json` to the server (put it alone in a directory and run
  `deploy … --maps <that dir>`). You control the catalogue; GitHub carries
  the traffic.
- **Catalogue on GitHub, files on your server** works the same way round.

Part URLs in `catalog.json` may be **full URLs** (each region can point
anywhere that serves HTTP Range, e.g. GitHub) or **relative** to
`catalog.json` (e.g. `v/2026-12-20/…`, as the POI refresh writes them),
which the app resolves against the catalogue's own address. Relative URLs
make a whole pack set movable to another server unchanged.

## 6. Point the app at your catalogue

- **On the phone:** Settings → **Offline maps…** → the pencil next to the
  catalogue → enter e.g. `https://qth.example.org/maps/catalog.json`. Empty
  = the default. Any `http(s)://` address works, including GitHub
  `…/releases/download/<tag>/catalog.json`.
- **As the build's default** (your own APK, every install uses your server
  unless the user enters another address):
  ```bash
  flutter build apk --release --dart-define=QTH_CATALOG_URL=https://qth.example.org/maps/catalog.json
  ```
  `MapDownloadTuning.catalogUrl` in `lib/config/tuning.dart` uses it; without
  the define it is this project's GitHub release.

The phone only contacts the catalogue address when you tap **Load
catalogue** / **Refresh** or start a download.

## 7. Bandwidth and disk

- A region is about 0.3–1.8 GB (see [offline-maps.md §7](offline-maps.md#7-sizes-and-times-measured)).
  Every phone that installs it downloads that much; resumed downloads only
  fetch the missing bytes.
- At 100 Mbit/s a 1.5 GB map takes about 2 minutes per client. Check your
  VPS plan's traffic quota; the commented `limit_rate` / `limit_conn` lines
  in `qth.conf` cap what one client can take.
- Disk: the live pack set, plus the older `v/<date>/` directories still
  referenced by the catalogue, plus 2 planner releases (about 120 MB each
  with the `.gz` copies). Budget for a small VPS: §11.
- The planner itself is about 10 MB on the first visit (CanvasKit ≈ 7 MB
  of it, gzip-compressed on the wire), then only revalidation requests.

## 8. Check and troubleshoot

```bash
# The catalogue: 200, JSON, no-cache, CORS
curl -sI https://qth.example.org/maps/catalog.json
#   content-type: application/json; charset=utf-8
#   cache-control: no-cache
#   access-control-allow-origin: *

# Resume works: 206 with a Content-Range, NO Content-Encoding
curl -s -r 0-99 -D - -o /dev/null https://qth.example.org/maps/v/2026-12-20/pl-mountains.mbtiles.part1
#   HTTP/2 206
#   content-range: bytes 0-99/1999999999

# CORS preflight from another web site: 204 with the Allow-* headers
curl -s -X OPTIONS -H "Origin: https://other.example" -H "Access-Control-Request-Headers: range" \
     -D - -o /dev/null https://qth.example.org/maps/catalog.json

# Planner: WebAssembly MIME type and the CSP header
curl -sI https://qth.example.org/canvaskit/canvaskit.wasm | grep -i content-type    # application/wasm
curl -sI https://qth.example.org/ | grep -i content-security-policy
```
(Windows: use `curl.exe`, not PowerShell's `curl` alias.)

| symptom | cause / fix |
|---|---|
| Planner: online map tiles blank, console says "Refused to connect … violates … connect-src" | The tile cache loads tiles with `fetch()`, so every tile host must be in the CSP's `connect-src` (not only `img-src`). The shipped `qth.conf` lists OpenStreetMap, OpenTopoMap (`*.tile.opentopomap.org` too) and GUGiK; add any new tile host there and to `TileCacheTuning.webCacheHosts` (after checking it sends `Access-Control-Allow-Origin`). |
| Planner stays on "Loading QTH Planner…" | Open the browser console. "Refused to … because it violates the Content Security Policy": a build that loads CanvasKit from `www.gstatic.com` (deploy with `--local-canvaskit`, the default of the deploy scripts), or an inline-script hash missing from `script-src` (the deploy script prints the hash to add; edit `web/index.html` → new hash). |
| Browser console: *Failed to execute 'compile' on 'WebAssembly': Incorrect response MIME type* (`canvaskit.wasm` served as `application/octet-stream`) | The server runs an older `qth.conf`. Since 1.7 the file sets `application/wasm` itself (nginx 1.18 on Ubuntu 22.04 / Debian 11 lacks it in `mime.types`): install the current `qth.conf` (§2.4), `nginx -t`, reload, then hard-refresh the page. If another server (not this nginx) serves the planner, map `.wasm` to `application/wasm` there. |
| Phone: "No catalogue published at this address yet (HTTP 404)" | Wrong address, or `catalog.json` not uploaded (`ls /home/qth/maps`). |
| Phone: "checksum mismatch" for a part | The file on the server differs from the catalogue: re-run the upload with `--verify`; never overwrite files under `v/` (caches keep the old one), publish to a new `v/<date>/` instead. |
| `206` missing, always `200` | Something in front (CDN / proxy) strips Range, or gzip was enabled for `/maps/`: keep `gzip off` there. |
| `404` (planner) or `403` on everything, although the files are there | nginx can't pass through the home directory: `sudo chmod 711 /home/qth` (or `sudo setfacl -m u:www-data:x /home/qth`); check with `sudo -u www-data stat /home/qth/web/index.html`. The nginx error log (`/var/log/nginx/error.log`) says `stat() "/home/qth/web/" failed (13: Permission denied)`. |
| `403 Forbidden` on some files | Permissions: `chmod -R a+rX /home/qth/maps` (as `qth`). |
| certbot fails | DNS not pointing at the VPS yet, or port 80 closed in the firewall (`sudo ufw allow 'Nginx Full'`). |
| Upload asks for a password every step | Set up an ssh key + agent (or `-Identity` / `--identity`). |

## 9. Refresh POI packs on the server automatically

The POI packs (playgrounds, …) are built from OpenStreetMap by a headless,
deterministic, plain-Dart tool (no Flutter needed): the same data gives the
same packs, it only re-fetches countries older than its maximum age,
publishes into the pack directory (`v/<data-date>/…` plus an atomic merge
into `catalog.json` that keeps the map regions), and deletes superseded pack
files some days after they were replaced. So it runs unattended on the VPS,
and phones see new packs the next time someone taps **Refresh** in the app.
Tool details: [playgrounds.md](playgrounds.md).

Playgrounds worldwide are built into the app (and the web planner) since
S14; the pack phones update from is `playground-world` (the same table as
the built-in one). `--pack all` publishes it plus the regional packs
(`playground-europe`, …), which the app no longer needs — it shows them as
"Included in the worldwide data". `--pack world` publishes only the world
pack (≈ 13 MB gzip; the per-country cache is shared, so both are equally
cheap to refresh).

> **The command** is a setting, `QTH_REFRESH_CMD` in `/etc/qth-refresh.env`; default:
> `dart tool/fetch_playgrounds.dart --pack all --source overpass --publish-dir {MAPS} --max-age-days 80 --keep-days 14 --min-free-disk 1G`.
> Measured: peak ~360 MB from source, ~170 MB compiled; world cache ~13 MB, all packs ~13 MB
> (~26 MB while superseded versions are kept). Exit codes: 0 ok, 1 partial (failed packs keep
> their previous files), 2 failed (incl. too little free disk — nothing changed), 75 already running.
>
> **Lower memory (optional):** compile once after each `git pull` with
> `dart compile exe tool/fetch_playgrounds.dart -o ~/fetch_playgrounds` and set
> `QTH_REFRESH_CMD="$HOME/fetch_playgrounds --pack all ..."` (same options).

### 9.1 Install
The refresh runs as the same unprivileged `qth` user that owns the root,
from a checkout inside it. As `qth`:
```bash
sudo -u qth git clone --depth 1 https://github.com/Larhard/qth-dashboard.git /home/qth/qth-dashboard
```
The **Dart SDK** (≈ 0.5 GB), either way:
- with apt, as root: `sudo apt install dart` after adding Google's apt
  repository (dart.dev/get-dart); it lands in `/usr/lib/dart/bin`;
- or without root, unpacked into the home (counts against the disk budget):
  download the Linux x64 SDK zip from dart.dev/get-dart/archive and
  `sudo -u qth unzip -q dartsdk-linux-x64-release.zip -d /home/qth`
  (gives `/home/qth/dart-sdk/bin/dart`).

The unit and the cron line put both `/home/qth/dart-sdk/bin` and
`/usr/lib/dart/bin` on `PATH`.

Then, as root, the settings file and the schedule. The files below are the
repository's (written for root `/home/qth`, user `qth`); for another root or
user use the rendered ones from `server-config/` instead (§1.1):
```bash
cd /home/qth/qth-dashboard/deploy/refresh
sudo cp qth-refresh.env.example /etc/qth-refresh.env
sudo nano /etc/qth-refresh.env            # QTH_ROOT, disk budget, the refresh command
```
Runner (`QTH_REFRESH_MODE`):
- **`local`** (default): the Dart SDK above. No Docker needed.
- **`docker`**: the official `dart:stable` image (≈ 0.8 GB, pulled once).
  Needs Docker, `sudo usermod -aG docker qth` (root-equivalent!) and
  `SupplementaryGroups=docker` in the unit. The unit's caps don't reach the
  container, so the wrapper passes `QTH_DOCKER_LIMITS` (`--memory 768m
  --cpus 0.5`) to `docker run`.

Schedule it, **systemd timer** (preferred):
```bash
sudo cp qth-refresh.service qth-refresh.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now qth-refresh.timer
```
or **cron** (a system cron file; the job still runs as `qth`, inside a
resource-capped `systemd-run` scope; it logs to `/home/qth/log/refresh.log`):
```bash
sudo -u qth mkdir -p /home/qth/log
sudo cp qth-refresh.logrotate /etc/logrotate.d/qth-refresh
sudo cp qth-refresh.cron /etc/cron.d/qth-refresh
```

**Sandbox.** The unit runs with `ProtectSystem=strict` (the whole system
read-only) and `ProtectHome=tmpfs` (every home directory hidden), then
binds back only the root (`BindPaths=` + `ReadWritePaths=/home/qth`), with
`.ssh`, `.deploy` and `releases/` inside it read-only: a misbehaving
refresh can write its checkout, cache and packs, but not your ssh keys, the
deploy helper or the planner. `HOME` is set to the root, so Dart's own
caches stay inside it too.

What a run does (`deploy/refresh/qth-refresh.sh`):
1. Takes a lock: a second run while one is going exits with 75 (skipped,
   not an error).
2. **Disk guard:** before writing anything, refuses with exit 3 if the pack
   file system has less than `QTH_MIN_FREE_MB` (1 GB) free, or if the
   whole root (`/home/qth`: planner releases, packs, checkout + cache, a Dart
   SDK unpacked there, Dart's caches, logs; `QTH_BUDGET_PATHS`) uses more
   than `QTH_BUDGET_MB` (8 GB). The published data stays as it is.
3. `git pull --ff-only` (turn off with `QTH_GIT_PULL=0`).
4. Runs the tool with a capped Dart heap (`QTH_DART_OPTS`,
   `--old_gen_heap_size=512`). The example command uses **Overpass only**
   (`--source overpass`): the Geofabrik fallback would download whole
   country extracts, many GB, which a small VPS can't hold.
5. Logs the exit status and the new `catalog.json`.

Exit status: 0 all packs published · 1 partial (failed packs keep their
previous files and entries; retried next time) · 2 failed, nothing
published · 3 refused by the disk guard · 75 skipped (already running).

**Resource caps** (the server is shared): the unit sets `MemoryHigh=512M`,
`MemoryMax=768M` (no swap), `CPUQuota=50%`, `CPUWeight=10`, `IOWeight=10`,
idle I/O class, `Nice=15`, `TasksMax=64`. The cron line applies the same
caps through `systemd-run --scope` (systemd ≥ 248 for `--uid` with
`--scope`; Debian 12 / Ubuntu 22.04+). Without systemd only `nice`/`ionice`
and the Dart heap cap apply (`ulimit -v` breaks the Dart VM, which reserves
far more address space than it uses).

### 9.2 Schedule
The timer runs **weekly** (Monday 03:30, randomised by up to 2 h, caught up
after downtime). Playground data changes slowly: **weekly or monthly** is
plenty, and keeps the load on the free public Overpass servers fair (they
ask for no heavy automated use; the tool pauses between queries). Since the
tool only re-fetches countries older than its maximum age, most weekly runs
are short. Monthly: `OnCalendar=*-*-01 03:30` in the timer (`sudo systemctl
edit --full qth-refresh.timer`), or `30 3 1 * *` in the cron file. Don't
run it daily.

### 9.3 First run and checking results
```bash
sudo systemctl start qth-refresh.service      # first run: every country (hours); returns when done
systemctl status qth-refresh.service          # last result
systemctl list-timers qth-refresh.timer       # next run
journalctl -u qth-refresh.service -n 100      # log (cron: /home/qth/log/refresh.log)
ls -l /home/qth/maps/v/                       # pack files
curl -s https://qth.example.org/maps/catalog.json | head -c 600
```
The first run fetches every country and is the slow one. Its per-country
cache lives in the checkout (`/home/qth/qth-dashboard/.playgrounds_cache`),
so an interrupted run resumes.

**Failure notification (optional).** Install
`deploy/refresh/qth-refresh-notify@.service` to `/etc/systemd/system/`, set
your address in it, and uncomment `OnFailure=` in `qth-refresh.service`. It
mails the last 80 log lines (needs a working `mail` command); swap the
`ExecStart` for a `curl` to a chat webhook or ntfy if you prefer. Exit 1
(partial) counts as a failure; use `SuccessExitStatus=1 75` to silence it.
With cron, set `MAILTO=` and drop the log redirect.

### 9.4 Disk and RAM
- **RAM:** ≈ 0.3–0.5 GB during a run, hard-capped at 768 MB.
- **Disk:** Dart SDK ≈ 0.5 GB (or the `dart:stable` image ≈ 0.8 GB), the
  shallow checkout ≈ 0.2 GB, the Overpass cache ≈ 50–100 MB, and the packs:
  about 13 bytes per playground, so all packs together are in the tens of
  MB; with superseded versions kept for the grace period, plan ≈ 50 MB for
  the pack directory (current numbers in [playgrounds.md](playgrounds.md)).
- **CPU:** mostly idle: the run is dominated by the pauses between
  Overpass requests.

## 10. Offline map renders: on the PC

Rendering offline **maps** (QGIS in Docker, [offline-maps.md](offline-maps.md))
is a different, much heavier job: about 5 GB of RAM for a useful number of
render workers, a 2.6 GB Docker image, several GB of OSM / elevation
downloads and cache, about 1 GB of output per region, and hours of CPU.
**Render on the PC** and publish the result: to GitHub Releases (the
recommended setup, §11) or to the VPS with `deploy … --maps` (§4).

Don't render on a small or shared VPS: it would hold the machine's memory
and CPU for hours and needs more disk than such a server has.

## 11. Small, shared VPS (4 GB RAM / 10 GB disk)

On a VPS like this, with other services on it, keep to what is small and
cheap to serve, and let GitHub carry the big files.

**Recommended setup (mixed hosting):**

| what | where | why |
|---|---|---|
| Web planner | VPS (`/`) | ≈ 120 MB per release |
| `catalog.json` | VPS (`/maps/catalog.json`) | you control it; the POI refresh merges into it |
| POI packs (playgrounds…) | VPS (`/maps/v/…`), refreshed weekly by the timer | ≈ 50 MB in total |
| Offline **map** files | **GitHub Releases** (absolute URLs in the VPS catalogue) | ≈ 3.4 GB per version (pl-mountains 1.46 GB, pl-country 0.85 GB, pl-baltic 1.12 GB): too big to keep two versions here, and GitHub serves the traffic |
| Map rendering | **PC** | needs ≈ 5 GB RAM and tens of GB of disk |

**Disk budget (10 GB):**

| item | size |
|---|---|
| Planner: 2 releases × ≈ 120 MB | ≈ 0.25 GB |
| POI packs incl. superseded versions in their grace period | ≈ 0.05 GB |
| Refresh: Dart SDK (`/usr/lib/dart` or `/home/qth/dart-sdk`; or the `dart:stable` image) | ≈ 0.5 GB (0.8 GB) |
| Refresh: checkout + Overpass cache (`/home/qth/qth-dashboard`) | ≈ 0.3 GB |
| Logs (journal share, or `/home/qth/log/refresh.log` rotated, 6 months) | < 0.05 GB |
| **Total (recommended setup)** | **≈ 1.2 GB** |
| *Optional: map files on the VPS, one version* | *+ 3.4 GB → ≈ 4.6 GB* |
| *…while uploading a new map version (old + new)* | *+ 3.4 GB → ≈ 8 GB peak* |

The refresh's disk guard refuses to run when the whole root (`/home/qth`,
including a Dart SDK unpacked there) exceeds 8 GB or less than 1 GB is
free; the deploy scripts refuse uploads that would leave less than 1 GB
free.

**Publishing a new map version in this setup** (on the PC):
```powershell
# 1. Start from the live catalogue, so the POI entries are kept.
curl.exe -fo dist\offline-maps\release\catalog.json https://qth.example.org/maps/catalog.json
# 2. Package with the default --base-url (the GitHub release): absolute GitHub URLs.
.\scripts\offline_maps\package_region.ps1 pl-mountains
# 3. Upload the map files (only) to the GitHub release.
gh release upload offline-maps --repo Larhard/qth-dashboard --clobber dist\offline-maps\release\pl-mountains.mbtiles*
# 4. Publish the catalogue on the VPS.
.\deploy\deploy.ps1 -HostName qth@qth.example.org -Maps -CatalogOnly
```
Don't publish the catalogue while the refresh is running
(`systemctl is-active qth-refresh.service`), or one of the two updates is
lost (the next refresh re-adds its POI entries; a lost map entry needs
step 4 again). The phone's catalogue address is then
`https://qth.example.org/maps/catalog.json` (§6).

**If you host the maps on the VPS anyway:** keep **one** version only.
Upload with `-PruneMaps` / `--prune-maps`, which deletes the previous
version's map files once the new catalogue is live. During the upload both
versions are on disk (≈ 8 GB peak with everything else), so upload one
region at a time, or delete the old region's files first (that region is
then unavailable until its upload finishes).

**Sharing the server with other services:**
- nginx: `qth.conf` adds only its own `server_name` blocks and `qth_`-named
  maps / zones; global settings (workers, connections, logs,
  `default_server`) stay untouched. Optional per-IP limits for `/maps/`
  (`limit_conn`, `limit_req`, `limit_rate`) are in the file, commented.
- Traffic: with the maps on GitHub, the VPS serves only the planner
  (≈ 10 MB per first visit, then revalidations) and POI packs (≤ 10 MB per
  download).
- The refresh is capped at 768 MB RAM, half a CPU and the lowest I/O
  priority, and runs at night.
