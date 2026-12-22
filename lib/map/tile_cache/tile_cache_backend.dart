/// What the online tile provider needs from a persistent tile cache.
///
/// Web-safe (pure Dart): the phone implementation (`tile_cache_io.dart`,
/// SQLite in a worker isolate) is reached only through
/// `platform_tile_cache.dart`'s conditional import; the web has none (the
/// browser's HTTP cache applies).
library;

import 'dart:typed_data';

/// Tile address within one source (the tile server's host).
typedef TileKey = ({String source, int z, int x, int y});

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
}

abstract interface class TileCacheBackend {
  /// A map (tile provider) starts / stops using the cache. The cache may hold
  /// resources (a worker isolate) only while at least one user is active.
  void acquire();
  void release();

  /// The cached tile, or null. Records the read for the LRU order.
  Future<StoredTile?> get(TileKey key);

  /// Stale-at time (ms) of a cached tile without reading it, or null.
  Future<int?> staleAt(TileKey key);

  /// Cached ancestor (up to [levels] up) and children of a missing tile.
  Future<TileFallback> fallback(TileKey key, int levels);

  /// Stores a downloaded tile, or (no [bytes]: a 304 answer) refreshes the
  /// metadata of a cached one. Fire-and-forget.
  void put(TileKey key, {required int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes});
}
