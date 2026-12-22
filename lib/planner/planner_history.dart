/// The browser's "Back" for the planner's router (S28): an in-app close of a
/// screen goes back in the browser history instead of adding an entry.
///   • `planner_history_web.dart` — `window.history.back()`
///   • `planner_history_io.dart`  — off the web: none (the router goes back
///     in its own list)
library;

export 'planner_history_web.dart' if (dart.library.io) 'planner_history_io.dart';
