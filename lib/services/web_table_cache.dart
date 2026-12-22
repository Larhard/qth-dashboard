/// The web planner's [RefTableCache], chosen at compile time:
///   • `web_table_cache_web.dart` — browser Cache Storage + SubtleCrypto
///     (dart:js_interop / package:web);
///   • `web_table_cache_io.dart`  — phone / desktop / tests: no cache
///     ([WebTableCache.open] returns null), so no JS interop reaches them.
library;

export 'web_table_cache_web.dart' if (dart.library.io) 'web_table_cache_io.dart';
