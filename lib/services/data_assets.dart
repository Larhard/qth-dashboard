/// The bundle the big data assets (reference tables, city lists, zones,
/// basemap) are read through, chosen at compile time:
///   • `data_assets_web.dart` — web planner: files already fetched once are
///     kept in the browser's Cache Storage under their SHA-256 from the
///     build's `offline_manifest.json`, so a page refresh reads them with no
///     network request (not even a 304) until a deploy changes them;
///   • `data_assets_io.dart`  — phone / desktop / tests: plain [rootBundle].
library;

export 'data_assets_web.dart' if (dart.library.io) 'data_assets_io.dart';
