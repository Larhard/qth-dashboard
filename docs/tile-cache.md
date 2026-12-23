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
| `cached_tile_provider.dart` | `CachedTileProvider` (flutter_map `TileProvider`, with the preload queue), `resolveTileBytes`, `renderFallbackImage` | yes |
| `preload_plan.dart` | `preloadPlan`: which tiles to preload around a view (pure Dart) | yes |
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

**Preloaded tiles** (see [Preload](#preload-around-the-view)) must not push
out tiles you viewed. A new preloaded tile is stored with a last-access time
`TileCacheTuning.preloadAgeOffset` (365 days) before now, so eviction takes
it before any tile viewed in the last year; it marks no ancestor. Two
exceptions keep "an ancestor is never older than its descendants":

- when it has cached children (z+1), it takes their newest access time + 1
  (pending, unwritten reads included), and its cached ancestors are lifted
  above it (+1 ms per level);
- a read of a descendant marks it the usual way once it exists.

A stale tile re-fetched by the preload keeps its access time. Viewing a
preloaded tile later records the read normally. (Corner case: a grandparent
preloaded while its parent is neither cached nor fetched — the parent failed
— gets the preload age; it is lifted the next time the viewed tile is read.)

## Threads, timers and battery

- All SQLite work runs in a worker isolate. The UI isolate only sends and
  receives small messages: a tile's bytes, about 20–50 kB, copied once.
- Nothing runs until a map with an online layer loads its first tile. The
  worker is spawned at that point.
- Each tile provider holds a reference on the cache (`acquire` in its
  constructor, `release` in `dispose`; flutter_map's `TileLayer` disposes the
  provider). When the last reference goes, the worker writes the pending
  reads, closes the file and exits.
- There is no periodic timer, and nothing runs on the dashboard. The
  preload's one-shot timers run only after a camera move (see below).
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

## Preload around the view

When the camera has settled, the area around the view is fetched and cached
at low priority, so panning a little and zooming out work offline. The rule
(user decision 2026-12-23), in `preload_plan.dart`:

```
process(visible, radius = 4) {
  selected := visible including radius   // at this zoom
  preload(selected)
  process(parents(selected), ceil(radius / 2))   // one zoom lower
}
```

| Zoom | Tiles |
|---|---|
| z (viewed) | the visible tiles plus a **4-tile** ring (`preloadRadius`) |
| z − 1 | the parents of that set plus a **2-tile** ring |
| z − 2 … z0 | the parents of the level above plus a **1-tile** ring (`preloadMinRing`) |
| z + 1, z + 2 … | **never** |

x wraps around the antimeridian, y is clamped; a level wider than the world
takes the whole row once. A layer's `tileBounds` (GUGiK: Poland) and
`minNativeZoom` limit the set. The visible tiles are the ones flutter_map
loads for the camera (its own pan buffer of 1 tile is not counted: those are
in the 4-tile ring anyway).

**Size** (a 3 × 5-tile phone view at z14, every alignment of the view):

| Level | Tiles |
|---|---|
| z14 | 143 (128 beyond the visible 15) |
| z13 | 110 |
| z12 | 56 |
| z11 … z3 | 42, 36, 30, 30, then 25 per level |
| z2, z1, z0 | 16, 4, 1 |
| below z14 in all | 428–465 |

So a first view in an empty cache wants ≈ 580 tiles (≈ 12–20 MB at 20–35 kB
a tile); measured in a simulated session (`test/cached_tile_provider_test.dart`,
empty cache): first view 578 requests, then 13–44 per pan of one tile and
37–58 per pan of two tiles (more when a pan crosses the edge of a parent
tile at several zooms). Revisiting an area costs only stale-at lookups.

**When:**

- `QthMap` hands every map event's camera to `CachedTileProvider.viewChanged`
  (cheap: it keeps the camera and arms one one-shot timer per settle). The
  wanted set is computed `preloadDebounce` (400 ms) after the camera stopped,
  and only when no visible tile is loading; else when the last one finishes.
  Not per frame.
- A new view replaces the queue: queued tiles that left the wanted set are
  dropped; requests in flight finish (not cancelled).

**Priority:** visible tiles first (flutter_map), then the z ring nearest the
screen centre first, then z − 1, z − 2 … z0.

**Throttle and network** (as the old ancestor fetch):

- at most `preloadConcurrency` (2) requests at once and `preloadInterval`
  (250 ms) between starts — ≤ 4 per second; only while no visible tile is
  loading;
- tiles cached and fresh are skipped after a stale-at lookup (no bytes read);
  stale ones are re-fetched (plain GET); a tile checked once (fresh, fetched,
  or refused, e.g. GUGiK outside Poland) is not looked up again during the
  map's life (`preloadCheckedMax` = 8192, then cleared);
- only while online: a request that fails without an answer pauses the
  preload (the queue is kept) until a viewed tile downloads again, or
  `preloadOfflineRetry` (1 min) has passed — checked on the next camera move
  or tile load, no timer;
- never the same tile in flight twice: the queue skips tiles that are
  loading as visible tiles, and a visible tile whose preload is on the wire
  waits for it (then reads it from the cache).

**Cap guard.** Before the first request of a view and every
`preloadGuardEvery` (16) requests, the cache is asked whether
`preloadGuardBytes` (640 kB) more fit (`TileCacheBackend.preloadRoom`): yes
when under the cap; over it, only if none of the tiles eviction would delete
(the oldest ~10 % of the cap) was viewed — or preloaded — in the last
`preloadGuardRecent` (10 min). Otherwise preloading stops until the next
view, so a small cap does not thrash.

**Battery and lifecycle:**

- no timer while idle: the debounce timer runs once per settle, the throttle
  timer only while a request waits for its slot;
- preloads only while the map is shown (`setActive`, from the map's
  `TickerMode`: off while another screen covers it) and the app is in the
  foreground (`AppLifecycleListener`: resumed or inactive);
- closing the map cancels everything (pending view, queue, slot waits, and
  requests in flight are aborted);
- cost: a first view in an uncached area keeps the radio busy for about
  580 / 4 ≈ 2.5 min at ≤ 4 requests/s (2 at once); a pan adds ~5–15 s. The
  planning itself: ~600 small records and one sort per settle, well under
  1 ms on a PC (UI isolate); the stale-at lookups run in the cache worker
  (phone) or one IndexedDB read each (web).

The same happens in the web planner (IndexedDB backend), where the browser's
own HTTP limits (≈ 6 connections per host) also apply; 2 at once stays well
below them.

The app has no "unmetered / Wi-Fi" signal (no connectivity plugin), so the
preload does not depend on the network type.

**Per source** (`TileCacheTuning.preloadHosts`, subdomains included):

| Source | Preload |
|---|---|
| GUGiK Geoportal (`mapy.geoportal.gov.pl`) | **on** — the WMTS has no access restrictions ("brak ograniczeń"; see `gugik_tiles.dart`) |
| OpenStreetMap (`tile.openstreetmap.org`) | **on** — user decision 2026-12-23 |
| OpenTopoMap (`tile.opentopomap.org`) | **on** — user decision 2026-12-23 |

OSM and OpenTopoMap share one switch, `TileCacheTuning.preloadOsmAndTopo`
(true; set false to make both view-only again). The
[OSM tile usage policy](https://operations.osmfoundation.org/policies/tiles/)
discourages "any pre-emptive fetching of tiles other than those a user is
actively viewing", and OpenTopoMap is a small volunteer-run server; the user
decided on 2026-12-23 to preload around the view for every source anyway, and
the preload is kept bounded: a few hundred tiles per new view, throttled
(≤ 4 requests/s, 2 at once, only while no viewed tile loads), only while
online, never re-fetched while fresh, and **never a higher zoom** than the
one viewed.

## OSM tile usage policy

What the cache does to follow the policy:

- **Caching:** the policy asks apps to "Honour server caching headers" and to
  "Keep a sufficient local cache" so that repeat views do not download tiles
  again. The cache stores the viewed tiles (and the preloaded ones around them), honours `Cache-Control`/`Expires`,
  and revalidates with `ETag`/`Last-Modified`.
- **No bulk downloads:** no area download and no higher-zoom prefetch. The
  only tiles fetched beyond the view are those around it (a 4-tile ring at
  the viewed zoom, 2 one zoom lower, 1 below that, at all lower zooms; user
  decision 2026-12-23, throttled; see "Preload around the view" above).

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
the rules above (fresh / stale / fallback drawing / preload around the view /
no bulk download) are the same. What differs:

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
