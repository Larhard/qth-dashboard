// Hide the loading message once Flutter has drawn its first frame.
// (A separate file instead of an inline <script> so the nginx CSP needs no hashes.)
window.addEventListener('flutter-first-frame', function () {
  var el = document.getElementById('loading');
  if (el) el.remove();
});
