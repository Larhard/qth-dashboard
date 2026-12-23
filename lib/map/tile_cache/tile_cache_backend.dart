/// What the online tile provider needs from a persistent tile cache.
///
/// Web-safe (pure Dart). Implementations are reached only through
/// `platform_tile_cache.dart`'s conditional export: the phone's SQLite cache in
/// a worker isolate (`tile_cache_io.dart`) or the web planner's IndexedDB cache
/// (`tile_cache_web.dart` over [WebTileCache] in `web_tile_cache.dart`).
library;

import 'dart:typed_data';

import '../../config/tuning.dart';

/// Tile address within one source (the tile server's host).
typedef TileKey = ({String source, int z, int x, int y});

/// A cached tile's HTTP freshness metadata without its bytes: when it goes
/// stale and the validators a revalidation sends.
typedef TileMeta = ({int staleAtMs, int? lastModifiedMs, String? etag});

/// One cached tile: image bytes plus the HTTP freshness metadata.
class StoredTile {
  final Uint8List bytes;

  /// When the tile becomes stale (ms since epoch, UTC).
  final int staleAtMs;

  /// `Last-Modified` of the response (ms since epoch), if the server sent it.
  final int? lastModifiedMs;
  final String? etag;

  const StoredTile({required this.bytes, required this.staleAtMs, this.lastModifiedMs, this.etag});

  bool isStaleAt(int nowMs) => nowMs >= staleAtMs;
}

/// Cached tiles around a missing one: the nearest ancestor ([dz] levels up)
/// and the children at z+1 by quadrant (dx, dy).
class TileFallback {
  final int dz;
  final StoredTile? ancestor;
  final Map<(int, int), StoredTile> children;
  const TileFallback({this.dz = 0, this.ancestor, this.children = const {}});

  bool get isEmpty => ancestor == null && children.isEmpty;

  /// Only the tiles of [source] that [staleTileUsable] still allows at [nowMs].
  TileFallback usableAt(String source, int nowMs) {
    bool ok(StoredTile t) => staleTileUsable(source, t.staleAtMs, nowMs);
    final a = ancestor != null && ok(ancestor!) ? ancestor : null;
    final kids = {for (final e in children.entries) if (ok(e.value)) e.key: e.value};
    if (identical(a, ancestor) && kids.length == children.length) return this;
    return TileFallback(dz: a == null ? 0 : dz, ancestor: a, children: kids);
  }
}

/// Whether a cached tile of [source] that went stale at [staleAtMs] may still
/// be shown at [nowMs] when the server can't give a fresh one
/// ([TileCacheTuning.staleDisplayLimit]; unlisted hosts: always).
bool staleTileUsable(String source, int staleAtMs, int nowMs) {
  final limit = TileCacheTuning.staleDisplayLimit[source];
  return limit == null || nowMs < staleAtMs + limit.inMilliseconds;
}

/// Last-access time a preloaded, never-viewed tile is stored with at [nowMs]:
/// [TileCacheTuning.preloadAgeOffset] older than now, so eviction drops it
/// before tiles viewed in that span. (A preloaded tile with cached children
/// takes their newest access + 1 instead: an ancestor is never older than
/// its descendants.)
int preloadAccessAt(int nowMs) => nowMs - TileCacheTuning.preloadAgeOffset.inMilliseconds;

/// Whether a tile last accessed at [accessMs] was used within
/// [TileCacheTuning.preloadGuardRecent] of [nowMs]: viewed (accessed then) or
/// preloaded (stored with [preloadAccessAt] then). The preload cap guard
/// keeps such tiles: preloading stops rather than evict them.
bool usedRecently(int accessMs, int nowMs) {
  final recent = TileCacheTuning.preloadGuardRecent.inMilliseconds;
  final preloadedNow = preloadAccessAt(nowMs);
  return accessMs > nowMs - recent || (accessMs > preloadedNow - recent && accessMs <= preloadedNow + recent);
}

/// Bytes and tile count of one source (e.g. `tile.openstreetmap.org`).
class SourceUsage {
  final int bytes;
  final int tiles;
  const SourceUsage(this.bytes, this.tiles);

  @override
  bool operator ==(Object other) => other is SourceUsage && other.bytes == bytes && other.tiles == tiles;
  @override
  int get hashCode => Object.hash(bytes, tiles);
  @override
  String toString() => 'SourceUsage($bytes B, $tiles tiles)';
}

/// Cap, total and per-source usage.
class TileCacheStats {
  final int capBytes;
  final int totalBytes;
  final Map<String, SourceUsage> sources;

  /// Web: the cache is held below this (half the browser's free storage for
  /// the site, see [TileCacheTuning.webQuotaFraction]) when it is smaller
  /// than [capBytes]; null = no such limit (phone) or unknown.
  final int? quotaLimitBytes;
  const TileCacheStats(this.capBytes, this.totalBytes, this.sources, {this.quotaLimitBytes});
}

/// What the Settings dialog needs: usage, the size cap, Clear.
abstract interface class TileCacheAdmin {
  /// Cap and usage; null when the cache cannot be opened.
  Future<TileCacheStats?> stats();

  /// Sets the cap (0 = off: empties the cache) and trims at once.
  Future<TileCacheStats?> setCap(int bytes);

  /// Deletes every cached tile.
  Future<TileCacheStats?> clear();
}

abstract interface class TileCacheBackend {
  /// Whether stale tiles are revalidated with If-None-Match /
  /// If-Modified-Since. False on the web: those headers are not CORS-safelisted
  /// (a preflight that tile.openstreetmap.org refuses); there a plain GET goes
  /// through the browser's HTTP cache, which revalidates by itself.
  bool get conditionalRequests;

  /// Whether tiles of [host] go through this cache (else: network only, as
  /// without a cache).
  bool cachesHost(String host);

  /// A map (tile provider) starts / stops using the cache. The cache may hold
  /// resources (a worker isolate) only while at least one user is active.
  void acquire();
  void release();

  /// The cached tile, or null. Records the read for the LRU order.
  Future<StoredTile?> get(TileKey key);

  /// Stale-at time (ms) of a cached tile without reading it, or null.
  Future<int?> staleAt(TileKey key);

  /// Stale-at time and validators (Last-Modified, ETag) of a cached tile
  /// without reading its bytes, or null (the preload's freshness check and
  /// conditional re-fetch). Not an access for the LRU order.
  Future<TileMeta?> meta(TileKey key);

  /// Cached ancestor (up to [levels] up) and children of a missing tile.
  Future<TileFallback> fallback(TileKey key, int levels);

  /// Stores a downloaded tile, or (no [bytes]: a 304 answer) refreshes the
  /// metadata of a cached one. Fire-and-forget.
  ///
  /// [preload]: a tile fetched ahead of viewing. It is not marked as used: a
  /// new one is stored with [preloadAccessAt] (or, when cached children
  /// exist, their newest access + 1, and its ancestors are marked above it),
  /// a stale one re-fetched — or revalidated (304, no [bytes]) — keeps its
  /// access time; its ancestors are not touched otherwise.
  void put(TileKey key,
      {required int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes, bool preload = false});

  /// Whether about [incomingBytes] more of preloaded tiles fit without
  /// evicting a tile [usedRecently] (the cap guard; false when the cache is
  /// off or unavailable).
  Future<bool> preloadRoom(int incomingBytes);
}
