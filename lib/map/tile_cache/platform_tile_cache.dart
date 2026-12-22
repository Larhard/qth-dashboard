/// The platform's persistent online-tile cache, chosen at compile time:
///   • `tile_cache_web.dart` — the web planner: IndexedDB (dart:js_interop /
///     package:web; the web build's default branch);
///   • `tile_cache_io.dart`  — phone / desktop / tests: SQLite in a worker
///     isolate.
/// Exposes `TileCacheBackend? platformTileCache()` (the map's tile providers)
/// and `TileCacheAdmin? platformTileCacheAdmin()` (Settings / the planner's
/// "Map tile cache" dialog).
library;

export 'tile_cache_web.dart' if (dart.library.io) 'tile_cache_io.dart' show platformTileCache, platformTileCacheAdmin;
