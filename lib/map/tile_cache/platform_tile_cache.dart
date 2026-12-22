/// The platform's persistent online-tile cache: the phone's SQLite LRU cache
/// (`tile_cache_io.dart`) or none on the web (the browser's HTTP cache).
/// Exposes `TileCacheBackend? platformTileCache()`.
library;

export 'platform_tile_cache_stub.dart' if (dart.library.io) 'tile_cache_io.dart' show platformTileCache;
