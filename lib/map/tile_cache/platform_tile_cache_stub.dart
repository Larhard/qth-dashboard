/// Web: no persistent tile cache (the browser's HTTP cache applies).
library;

import 'tile_cache_backend.dart';

TileCacheBackend? platformTileCache() => null;
