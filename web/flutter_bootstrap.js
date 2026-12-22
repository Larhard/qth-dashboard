{{flutter_js}}
{{flutter_build_config}}

// QTH Planner (S22 part B): Flutter's own service worker is deprecated and
// not used (no serviceWorkerSettings below). Offline mode is the planner's
// own worker, qth_sw.js: web/qth_offline.js (loaded by index.html) keeps it
// registered and up to date once the user opted in - never before, only in
// secure contexts, and on localhost only with ?offline-dev=1.
try {
  if (window.qthOffline) window.qthOffline.boot();
} catch (e) {
  console.warn('[offline] boot failed:', e);
}

_flutter.loader.load();
