# Online map tile cache (phone and web planner)

Online map layers (OpenStreetMap, OpenTopoMap, GUGiK aerial photo) go through a
persistent least-recently-used (LRU) cache, on the phone (S25, SQLite) and in
the web planner (S27, IndexedDB; see [Web planner](#web-planner)). Tiles you
have viewed are still shown later when there is no connection.

Code: `lib/map/tile_cache/`. Tunables: `TileCacheTuning` in
`lib/config/tuning.dart`.

| File | Role | Web-safe |
|---|---|---|
| `tile_cache_backend.dart` | interfaces `TileCacheBackend` (map) and `TileCacheAdmin` (dialog) + `TileKey`, `StoredTile`, `TileFallback`, `TileCacheStats` | yes |
| `cached_tile_provider.dart` | `CachedTileProvider` (flutter_map `TileProvider`), `resolveTileBytes`, `renderFallbackImage` | yes |
| `platform_tile_cache.dart` | conditional export: `platformTileCache()` / `platformTileCacheAdmin()` give the phone cache (`dart.library.io`) or the web one (default branch) | yes |
| `tile_cache_store.dart` | SQLite store (synchronous; runs only in the worker isolate) | no (sqlite3) |
| `tile_cache_io.dart` | `TileCache`: worker isolate, lifecycle, migration | no |
| `web_tile_cache.dart` | `WebTileCache`: the web cache's logic (LRU, cap, quota, batching) over an async `TileRecordStore`; pure Dart | yes |
| `tile_cache_web.dart` | `IdbTileStore` (IndexedDB) + the web `platformTileCache()` | web only (package:web) |
| `tile_cache_settings_tile.dart` | Settings tile + the cache dialog (`showTileCacheDialog`; the planner's menu uses it too) | yes |

`test/tile_cache_web_graph_test.dart` checks that `lib/main_planner.dart`
never reaches the phone-only files and `lib/main.dart` never reaches the web
one.

## Storage

- One file: `<app support dir>/tile_cache.sqlite`, using WAL and
  `synchronous=NORMAL`. The app-support directory survives restarts, and
  Android does not clear it under storage pressure (unlike the cache
  directory).
- `tiles(source, z, x, y, size, last_access, stale_at, last_modified, etag, bytes)`,
  with a unique key on (source, z, x, y) and an index on `last_access`. The
  source is the tile server's host; this app has one URL template per host.
- `sources(source, bytes, tiles)` holds exact per-source counters. They are
  updated in the same transaction as every insert, replace and delete, so the
  total and the per-source usage never need a scan (a scan would read every
  blob).
- `meta('cap')` stores the size cap the user chose (default 100 MB; 0 = Off).
- `auto_vacuum=INCREMENTAL`: Clear, and shrinking the cap, give the space
  back to the file system. Routine eviction does not; the freed pages are
  reused.

## LRU, and why an index rather than a splay tree

A splay tree moves each key it touches to the root, so it adapts to the access
pattern. That order lives only in memory: it is lost when the app stops, and
rebuilding it means reading every row. The B-tree index on `last_access` keeps
the same "least recently used first" order on disk:

- finding the oldest tile is O(log n);
- eviction walks the index from its oldest end;
- the order survives restarts.

When a tile is read, only an in-memory map of pending access times changes.
Those times are written in one batched transaction:

- by a one-shot timer `accessFlushDelay` (5 s) after the first unwritten read,
- before every eviction,
- when the last map closes.

A read (and storing a downloaded tile) also marks every ancestor of the tile,
down to z0, as used — each one millisecond per level *more* recently than the
tile itself. An ancestor is therefore never older in the LRU order than any
descendant that uses it: eviction drops deep tiles first and keeps the few,
valuable low-zoom tiles (about one per zoom level per viewed area) that
zooming out, and the missing-tile fallback, of an area you still use need.

When the total goes over the cap, the least recently used tiles are deleted
down to 90 % of the cap in one transaction. Changing the cap in Settings trims
at once.

## Threads, timers and battery

- All SQLite work runs in a worker isolate. The UI isolate only sends and
  receives small messages: a tile's bytes, about 20–50 kB, copied once.
- Nothing runs until a map with an online layer loads its first tile. The
  worker is spawned at that point.
- Each tile provider holds a reference on the cache (`acquire` in its
  constructor, `release` in `dispose`; flutter_map's `TileLayer` disposes the
  provider). When the last reference goes, the worker writes the pending
  reads, closes the file and exits.
- There is no periodic timer, and nothing runs on the dashboard.
- Settings opens the worker only for the duration of each call.

## Serving a tile

| Cache | Network | Shown |
|---|---|---|
| fresh | — (no request) | cached |
| stale | 304 | cached; metadata refreshed (`Cache-Control`/`Expires`, `ETag`, `Last-Modified`) |
| stale | 200 | new tile (stored) |
| stale | offline / error / no answer in `revalidateTimeout` (4 s) | **stale cached tile**, quietly; it is retried the next time it is needed |
| stale for longer than the host's `staleDisplayLimit` | any | treated as **not cached** (plain fetch; offline → fallback drawing, which also skips such tiles). Only `tile.openstreetmap.org` has a limit: 365 days (OSM's tile policy does not permit offline use; a year covers trips planned long ahead — user decision 2026-12-23) |
| none | 200 + image bytes | new tile (stored) |
| none | 200 + non-image (e.g. GUGiK's XML exception outside Poland) | not stored → fallback |
| none | offline / error | fallback drawing |
| none (or stale) | no answer within `pendingFallbackDelay` (0.7 s) | meanwhile: the stale cached copy if it may be shown, else the fallback drawing; the downloaded tile replaces it when it arrives |

A stale tile is revalidated with `If-None-Match` and `If-Modified-Since`.
Freshness comes from flutter_map's `CachedMapTileMetadata.fromHttpHeaders`
(honours `Cache-Control: max-age`, `Age`, `Expires`; 7 days when the server
gives no freshness information). The User-Agent stays as before:
`flutter_map (qth_dashboard)`, set by `TileLayer.userAgentPackageName`.

**Fallback drawing (missing tile).** Instead of a blank square, the tile is
drawn from the cache:

1. The nearest — highest-zoom — cached ancestor is searched from z-1 down to
   z0 (`ancestorLevels`), skipping tiles past the host's `staleDisplayLimit`.
   Its matching sub-square (1/2^dz of the tile: z15 drawn from z12 uses one
   of its 8 × 8 squares) is cropped and scaled up.
2. Any cached children at z+1 are drawn over their quadrants. This covers
   zooming out of an area viewed at a higher zoom.

flutter_map keeps the old zoom's tiles on screen only until a new tile has an
image; the fallback drawing (or the slow-download stand-in, above) is that
image, so zooming into an uncached area shows the closest cached zoom rather
than a blank.

This work only happens on a miss (or a download slower than 0.7 s):

- phone: per level one indexed `stale_at` lookup (no bytes) until a usable
  ancestor, then its bytes and the ≤ 4 children, in the worker isolate;
- web: one IndexedDB transaction for the misses of a frame (near ancestors,
  `webFallbackNearLevels` = 4, and children; union of their ids), and a second
  one only for the tiles that found nothing that near;
- at most 5 image decodes;
- one `Picture.toImageSync`.

A provider keeps the last 8 decoded images (`fallbackImageCacheSize`), because
neighbouring missing tiles usually share an ancestor.

## Ancestor fetch (lower zooms of what you viewed)

Every tile that is shown — downloaded, served from the cache, or drawn from a
cached ancestor — has its ancestors, **all levels down to z0**, fetched and
cached when they are missing or stale, so zooming OUT of any viewed area
always works offline (zooming in may still miss). The ancestors:

- are about one tile per zoom level per viewed area, deduplicated per map
  (siblings share ancestors, so a typical pan adds 0–2 requests);
- are skipped when already cached and fresh (a `staleAt` lookup, no bytes);
- are fetched at low priority: only while no viewed tile is loading, at most
  `ancestorFetchConcurrency` (2) at once and `ancestorFetchInterval` (250 ms)
  apart — at most 4 requests per second;
- only while online: a request that fails without an answer drops the queue
  and pauses ancestor fetching until a viewed tile downloads again (or 1 min,
  checked when the next tile is shown — no timer);
- are cancelled when the map closes;
- are kept by the LRU at least as long as the tiles that use them (above).

The same happens in the web planner (IndexedDB backend).

The app has no "unmetered / Wi-Fi" signal (no connectivity plugin), so this
fetch does not depend on the network type.

**Per source** (`TileCacheTuning.ancestorFetchHosts`, subdomains included):

| Source | Ancestor fetch |
|---|---|
| GUGiK Geoportal (`mapy.geoportal.gov.pl`) | **on** — the WMTS has no access restrictions ("brak ograniczeń"; see `gugik_tiles.dart`) |
| OpenStreetMap (`tile.openstreetmap.org`) | **on** — user decision 2026-12-23 |
| OpenTopoMap (`tile.opentopomap.org`) | **on** — user decision 2026-12-23 |

OSM and OpenTopoMap share one switch, `TileCacheTuning.ancestorFetchOsmAndTopo`
(true; set false to make both view-only again). The user decided on
2026-12-23 to "save lower zoom levels in all cases". The
[OSM tile usage policy](https://operations.osmfoundation.org/policies/tiles/)
discourages "any pre-emptive fetching of tiles other than those a user is
actively viewing", and OpenTopoMap is a small volunteer-run server, so the
fetch is kept to the minimum that makes zooming out work: only the lower-zoom
ancestors of tiles actually viewed (about one tile per zoom level per viewed
area, shared by neighbours), throttled (≤ 4 requests/s, 2 at once, only while
no viewed tile loads), only while online, never re-fetched while fresh. There
is **no higher-zoom (+N) or area prefetch** for any source.

## OSM tile usage policy

What the cache does to follow the policy:

- **Caching:** the policy asks apps to "Honour server caching headers" and to
  "Keep a sufficient local cache" so that repeat views do not download tiles
  again. The cache stores only viewed tiles, honours `Cache-Control`/`Expires`,
  and revalidates with `ETag`/`Last-Modified`.
- **No bulk downloads:** no area download and no higher-zoom prefetch. The
  only tiles fetched beyond the view are the lower-zoom ancestors of viewed
  tiles (user decision 2026-12-23, throttled; see "Ancestor fetch" above).

Open point: the policy also says "Offline use is not permitted on
tile.openstreetmap.org". Showing a previously viewed, cached tile while the
connection drops is how an HTTP cache behaves, not an offline download
feature. Real offline maps in this app come from MBTiles files (see
`docs/map.md`).

## Settings

Settings → Offline maps → **Online map cache…** (phone) or the planner's menu
⋮ → **Map tile cache…** (web) opens a dialog with:

- the size cap: Off / 50 / 100 (default) / 250 / 500 / 1000 / 2000 MB;
- the space used, per source;
- **Clear cache**.

Shrinking the cap below the space in use, turning the cache Off, and Clear
all ask for confirmation first.

## Migration

Up to 1.11 the app used flutter_map's built-in cache in
`<app cache dir>/fm_cache`. The worker deletes that directory when it opens,
if it exists. The check is a single `exists`, so the space is not used twice.
Nothing in the app creates `BuiltInMapCachingProvider` any more (both
platforms use `CachedTileProvider`; without a cache, `onlineTileProvider()`
passes `DisabledMapCachingProvider`).

## Web planner

The planner (`lib/main_planner.dart`) uses the same `CachedTileProvider`, so
the rules above (fresh / stale / fallback drawing / ancestor fetch
(lower zooms) / no bulk download) are the same. What differs:

**Storage: IndexedDB**, database `qth_tile_cache`, in `tile_cache_web.dart`:

| object store | key | value |
|---|---|---|
| `tiles` | `source/z/x/y` | `{s: source, n: size, a: last access, t: stale at, m: Last-Modified, e: ETag}`, index `a` (the LRU order) |
| `bytes` | same | the image bytes (read only when the tile is shown) |
| `sources` | host | `{b: bytes, n: tiles}`, exact counters kept in the same transaction as every write and delete |
| `state` | `'cap'` | the chosen cap |

Why IndexedDB, not Cache Storage: measured in headless Chrome (Windows, 2000
tiles of 20 kB):

| | IndexedDB | Cache Storage |
|---|---|---|
| put | 2.2 ms | 4.7 ms |
| get (bytes) | 0.9 ms | 24.7 ms (match + read) |
| delete | ~2 ms (1000 in one transaction: 2.0 s) | 21 ms each |
| LRU order | index on `a` | none: a separate index would be needed |

IndexedDB also keeps the bytes, the LRU index and the counters in one
transaction and needs no secure context. Each `TileRecordStore` method is one
transaction. Reads are batched (S29): every tile asked for in the same
event-loop turn (flutter_map starts all new tiles of a zoom or pan step in one
synchronous pass) is read in ONE `getMany` transaction. The logic in
`WebTileCache` is otherwise the phone's: reads only mark
access times in memory (the tile and every ancestor level), written in one
transaction 5 s after the first unwritten read, before every write and when
the last map closes; over the cap the least recently used tiles are deleted
down to 90 %, in transactions of 512. Two planner tabs share the database; the
counters stay exact because the database keeps them.

**Size: the same choices** (Off / 50 / 100 (default) / … / 2000 MB), in the
planner's menu ⋮ → **Map tile cache…** (usage per source, Clear). The cache
also stays below **half of the free storage** the browser grants the site
(`navigator.storage.estimate()`: (quota − usage + what the cache holds) × 0.5,
`TileCacheTuning.webQuotaFraction`), read on open, after every 10 MB written
and when the dialog opens; the dialog says so when this limit is the smaller
one. A write the browser refuses (`QuotaExceededError`) lowers that limit and
evicts instead of failing the tile. Offline mode's files (S22B) share the same
quota.

**Which hosts.** Tiles are loaded with `fetch()` (CanvasKit decodes the bytes;
there is no `<img>`), which needs CORS. Checked (Dec 2026, `curl -H Origin:`
and in Chrome): `tile.openstreetmap.org`, `tile.opentopomap.org` (and
`a.`/`b.`/`c.`) and `mapy.geoportal.gov.pl` all send
`Access-Control-Allow-Origin: *`. Only these hosts (and their subdomains) go
through the cache (`TileCacheTuning.webCacheHosts`); any other host loads from
the network only, as before. A new host must be added there and to the CSP's
`connect-src` (`deploy/nginx/qth.conf`, which already lists the three).

**No conditional requests.** `If-None-Match` / `If-Modified-Since` are not
CORS-safelisted request headers: they would cost a preflight, and
tile.openstreetmap.org's preflight allows only `X-Requested-With`. So on the
web a stale tile is fetched with a plain GET, and the browser's own HTTP cache
revalidates it with the server (it may send the validators; the page may
not). For the same reason a response shows the page only the CORS-safelisted
headers (`Cache-Control`, `Expires`, `Last-Modified`, …; not `Date` or
`ETag`): freshness is `max-age` counted from now.

**Offline.** With the network gone (the browser offline, the server down, or
offline mode's service worker serving the app), a tile fetch fails at once and
the cached tile, or the fallback drawing, is shown. The offline-mode service
worker leaves tile requests alone (`web/qth_offline.js`), so the two caches
never hold the same tile.

**Measured (S27, headless Chrome on Windows, release build).**

| | |
|---|---|
| `WebTileCache` over real IndexedDB, 20 kB tiles | put ~3.6 ms, get ~1.2 ms per tile |
| 1100 puts of 1 kB, then a cap that keeps 9 | puts 4.6 s in all; eviction of 1090 tiles (3 transactions) 1.8 s |
| Planner, OSM view of 1400×900 px at z12 | 40 tiles requested and stored (fake tile server via CDP, ~140 kB noise tiles: 5.6 MB) |
| Same view reloaded offline (server down, network off, offline mode on) | the whole map area drawn from the cache 6.3 s after navigation (app start from the service worker included); the same tile coverage of the screen as online |
| Cap set to 1 MB, a new area viewed | 48 requested, 7 kept, 985 kB ≤ cap |
| S29: one zoom step from a warm cache (54 tiles of ~18 kB, page reloaded) | per-tile transactions: 54 queued, the last done after 96–138 ms; batched: 1 transaction, 18–20 ms |
| S29: the same with ~120 kB tiles (OpenTopoMap-like) | 622 ms → 485 ms (Chrome stores values over 64 kB as blobs) |
| S29: cold zoom step (all misses, before the downloads) | 159–170 ms → 68–82 ms until the downloads can start |

**Thread.** Everything runs on the page's main thread, but the work there is
small: IndexedDB reads and writes run in the browser's storage process; a
zoom / pan step's reads are one transaction, a download one write transaction,
and the page takes the bytes without a copy (dart2js). Eviction of 512 tiles is
one transaction.

## Measured costs

Measured on the PC (Windows, `flutter test`, debug JIT) on a full 100 MB cache
of 5000 tiles of 20 kB, in `test/tile_cache_store_test.dart`:

| Operation | Cost |
|---|---|
| put | ~2.5–6.5 ms per tile (one WAL commit per tile; Windows file-write cost dominates — an in-memory database takes ~0.8 ms) |
| get | ~0.7–1.7 ms per tile |
| flushing ~400 batched reads | ~230 ms |
| evicting 2500 tiles (50 MB) in one transaction | ~1.8 s |

All of these run in the worker isolate, never on the UI isolate. On the UI
isolate, a tile costs one message round trip plus the image decode, as before.
