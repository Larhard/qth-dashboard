/// The web planner's [OfflineBridge] (S22 part B), chosen at compile time:
///   • `web_offline_web.dart` — `window.qthOffline` (web/qth_offline.js) via
///     dart:js_interop;
///   • `web_offline_io.dart`  — phone / desktop / tests: none
///     ([webOfflineBridge] returns null), so no JS interop reaches them.
library;

export 'web_offline_web.dart' if (dart.library.io) 'web_offline_io.dart';
