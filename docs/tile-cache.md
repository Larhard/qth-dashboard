# Online map tile cache (phone)

Online map layers on the phone (OpenStreetMap, OpenTopoMap, GUGiK aerial
photo) go through a persistent least-recently-used (LRU) cache. Tiles you have
viewed are still shown later when there is no connection. The web planner does
not use it; it relies on the browser's HTTP cache.

Code: `lib/map/tile_cache/`. Tunables: `TileCacheTuning` in
`lib/config/tuning.dart`.

| File | Role | Web-safe |
|---|---|---|
| `tile_cache_backend.dart` | interface + `TileKey`, `StoredTile`, `TileFallback` | yes |
| `cached_tile_provider.dart` | `CachedTileProvider` (flutter_map `TileProvider`), `resolveTileBytes`, `renderFallbackImage` | yes |
| `platform_tile_cache.dart` | conditional export: `platformTileCache()` gives the phone cache, or `null` on the web (stub) | yes |
| `tile_cache_store.dart` | SQLite store (synchronous; runs only in the worker isolate) | no (sqlite3) |
| `tile_cache_io.dart` | `TileCache`: worker isolate, lifecycle, migration | no |
| `tile_cache_settings_tile.dart` | Settings tile + dialog | no |

`test/tile_cache_web_graph_test.dart` checks that `lib/main_planner.dart`
never reaches the phone-only files.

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

A read also marks the tile's ancestors (up to 4 zoom levels up) as used at the
same time. Eviction therefore never drops the lower-zoom tiles that the
zoom-out fallback of an area you are still using depends on.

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
| none | 200 + image bytes | new tile (stored) |
| none | 200 + non-image (e.g. GUGiK's XML exception outside Poland) | not stored → fallback |
| none | offline / error | fallback drawing |

A stale tile is revalidated with `If-None-Match` and `If-Modified-Since`.
Freshness comes from flutter_map's `CachedMapTileMetadata.fromHttpHeaders`
(honours `Cache-Control: max-age`, `Age`, `Expires`; 7 days when the server
gives no freshness information). The User-Agent stays as before:
`flutter_map (qth_dashboard)`, set by `TileLayer.userAgentPackageName`.

**Fallback drawing (missing tile).** Instead of a blank square, the tile is
drawn from the cache:

1. The nearest cached ancestor (up to 4 levels up) is cropped to the matching
   sub-square and scaled up.
2. Any cached children at z+1 are drawn over their quadrants. This covers
   zooming out of an area viewed at a higher zoom.

This work only happens on a miss:

- one SQLite lookup (≤ 8 rows) in the worker;
- at most 5 image decodes;
- one `Picture.toImageSync`.

A provider keeps the last 8 decoded images (`fallbackImageCacheSize`), because
neighbouring missing tiles usually share an ancestor.

## Ancestor fetch (lower zooms of what you viewed)

After a viewed tile is downloaded, the provider also fetches its missing
ancestors (up to 4 levels up), so that zooming out of a just-viewed area works
offline. The ancestors:

- are deduplicated per map (siblings share ancestors, so a typical pan adds
  0–2 requests);
- are fetched only while no viewed tile is loading, at most 2 at once;
- are cancelled when the map closes.

The app has no "unmetered / Wi-Fi" signal (no connectivity plugin), so this
fetch does not depend on the network type.

**Only for GUGiK** (`TileCacheTuning.ancestorFetchHosts`):

- The [OSM tile usage policy](https://operations.osmfoundation.org/policies/tiles/)
  forbids "any pre-emptive fetching of tiles other than those a user is
  actively viewing", including multiple zoom stacks "just in case". Ancestor
  fetch is pre-emptive, so it stays **off** for `tile.openstreetmap.org`.
- OpenTopoMap is a small volunteer-run server, so it is treated the same way.
- For both, the zoom-out fallback uses only tiles the user actually viewed.
- GUGiK's Geoportal WMTS has no access restrictions ("brak ograniczeń"; see
  `gugik_tiles.dart`).

## OSM tile usage policy

What the cache does to follow the policy:

- **Caching:** the policy asks apps to "Honour server caching headers" and to
  "Keep a sufficient local cache" so that repeat views do not download tiles
  again. The cache stores only viewed tiles, honours `Cache-Control`/`Expires`,
  and revalidates with `ETag`/`Last-Modified`.
- **No bulk downloads:** there is no prefetch for OSM or OpenTopoMap, and no
  area download.

Open point: the policy also says "Offline use is not permitted on
tile.openstreetmap.org". Showing a previously viewed, cached tile while the
connection drops is how an HTTP cache behaves, not an offline download
feature. Real offline maps in this app come from MBTiles files (see
`docs/map.md`).

## Settings

Settings → Offline maps → **Online map cache…** opens a dialog with:

- the size cap: Off / 50 / 100 (default) / 250 / 500 / 1000 / 2000 MB;
- the space used, per source;
- **Clear cache**.

Shrinking the cap below the space in use, turning the cache Off, and Clear
all ask for confirmation first.

## Migration

Up to 1.11 the app used flutter_map's built-in cache in
`<app cache dir>/fm_cache`. The worker deletes that directory when it opens,
if it exists. The check is a single `exists`, so the space is not used twice.
Nothing in the app creates `BuiltInMapCachingProvider` any more: on the web,
`onlineTileProvider()` passes `DisabledMapCachingProvider`.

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
