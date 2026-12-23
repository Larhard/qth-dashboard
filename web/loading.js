// Match the loading text to the planner's saved day / night mode (GetStorage
// keeps settings as one JSON object under localStorage['GetStorage'];
// PlannerController.dayModeKey = 'day_mode', default day). Runs right after
// the #loading div is parsed, before the first paint.
(function () {
  try {
    var s = JSON.parse(window.localStorage.getItem('GetStorage') || '{}');
    if (s && s.day_mode === false) {
      var el = document.getElementById('loading');
      if (el) el.className = 'night';
    }
  } catch (e) { /* no storage / bad JSON: keep the day colour */ }
})();

// Hide the loading message once Flutter has drawn its first frame.
// (A separate file instead of an inline <script> so the nginx CSP needs no hashes.)
window.addEventListener('flutter-first-frame', function () {
  var el = document.getElementById('loading');
  if (el) el.remove();
});
