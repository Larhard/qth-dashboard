/// The bundle the big data assets (reference tables, city lists, zones,
/// basemap) are read through, chosen at compile time:
///   • `data_assets_web.dart` — web planner: files already fetched once are
///     kept in the browser's Cache Storage, so a page refresh reads them
///     at once with no network request; a deploy's changed files are
///     downloaded in the background (checked against the build's
///     `offline_manifest.json`) and used from the next load on;
///   • `data_assets_io.dart`  — phone / desktop / tests: plain [rootBundle].
library;

export 'data_assets_web.dart' if (dart.library.io) 'data_assets_io.dart';
