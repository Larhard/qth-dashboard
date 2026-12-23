{{flutter_js}}
{{flutter_build_config}}

// QTH Planner (S22 part B): Flutter's own service worker is deprecated and
// not used (no serviceWorkerSettings below). Offline mode is the planner's
// own worker, qth_sw.js: web/qth_offline.js (loaded by index.html) keeps it
// registered and up to date once the user opted in - never before, only in
// secure contexts, and on localhost only with ?offline-dev=1.
// A new version installed in the background during an earlier visit is
// switched to before the planner loads (the page then reloads once into it),
// so a deploy is picked up on the next load and never mixed with the old one.
(function () {
  var started = false;
  function start() {
    if (started) return;
    started = true;
    _flutter.loader.load();
  }
  try {
    var p = window.qthOffline ? window.qthOffline.boot() : null;
    if (p && p.then) {
      p.then(function (switching) { if (!switching) start(); }, start);
      setTimeout(start, 3000); // never wait for ever (the switch reloads well before)
    } else {
      start();
    }
  } catch (e) {
    console.warn('[offline] boot failed:', e);
    start();
  }
})();
