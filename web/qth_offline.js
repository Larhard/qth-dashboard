/*
 * QTH Planner offline mode (S22 part B) - shared code of the page and the
 * service worker. docs/hosting.md section 3.2 explains the whole design.
 *
 *  - Loaded by index.html (page: window.qthOffline, used by the planner's
 *    "Make available offline..." dialog through lib/services/web_offline_web.dart)
 *    and by qth_sw.js via importScripts (self.qthOfflineCore).
 *  - Nothing happens until the user opts in: no service worker, no caches.
 *  - Caches (Cache Storage):
 *      qth-offline-v-<version>  the files of ONE build (offline_manifest.json
 *                               version), each tagged with its SHA-256;
 *      qth-offline-meta         the user's choice (groups) - read by the worker;
 *      qth-offline-ext          fonts.gstatic.com fonts and, for default
 *                               (CDN) builds, the CanvasKit files the page
 *                               loaded from www.gstatic.com.
 *    Part A's qth-ref-tables-* cache is separate and untouched.
 *  - Map tiles (OpenStreetMap / OpenTopoMap / GUGiK) are never cached here
 *    (OSM tile usage policy): the worker does not touch those requests.
 */
(function (self) {
  'use strict';

  var VPREFIX = 'qth-offline-v-';
  var META = 'qth-offline-meta';
  var EXT = 'qth-offline-ext';
  var PREFIX = 'qth-offline-';
  var MANIFEST = 'offline_manifest.json';
  var STATE_KEY = '__qth_offline/state';
  var MANIFEST_KEY = '__qth_offline/manifest';
  var SHA_HEADER = 'x-qth-sha256';
  var POOL = 8; // parallel downloads (1 059 small zone files; HTTP/2 multiplexes them)
  var EXT_RE = /^https:\/\/(fonts\.gstatic\.com\/|www\.gstatic\.com\/flutter-canvaskit\/)/;
  // The planner's own addresses (S28): navigations to them get index.html.
  // = plannerRoutePrefixes in lib/planner/planner_routes.dart (and the nginx
  // location in deploy/nginx/qth.conf); test/planner_routes_test.dart checks.
  var ROUTE_RE = /^(map|poi|bandplan|guides|search)(\/|$)/;

  /* The file a same-scope navigation is answered with, or null (not ours). */
  function navigationFile(rel) {
    if (rel === '' || rel === 'index.html' || ROUTE_RE.test(rel)) return 'index.html';
    return null;
  }

  function hex(buf) {
    var b = new Uint8Array(buf), s = '';
    for (var i = 0; i < b.length; i++) s += (b[i] < 16 ? '0' : '') + b[i].toString(16);
    return s;
  }

  function sha256(buf) {
    return crypto.subtle.digest('SHA-256', buf).then(hex);
  }

  function isAbort(e) {
    return e && (e.name === 'AbortError' || e.qthAbort);
  }

  function wantedFiles(manifest, state) {
    var groups = new Set(state.groups || []);
    groups.add('app');
    return manifest.files.filter(function (f) {
      return groups.has(f.group) && (!f.variant || !state.variant || f.variant === state.variant);
    });
  }

  function key(base, path) {
    return new URL(path, base).href;
  }

  function readState(base) {
    return caches.open(META).then(function (c) {
      return c.match(key(base, STATE_KEY));
    }).then(function (r) {
      return r ? r.json() : null;
    });
  }

  function writeState(base, state) {
    return caches.open(META).then(function (c) {
      if (!state) return c.delete(key(base, STATE_KEY));
      return c.put(key(base, STATE_KEY), new Response(JSON.stringify(state), {headers: {'content-type': 'application/json'}}));
    });
  }

  function readManifest(version, base) {
    return caches.open(VPREFIX + version).then(function (c) {
      return c.match(key(base, MANIFEST_KEY));
    }).then(function (r) {
      return r ? r.json() : null;
    });
  }

  function otherVersionCaches(version) {
    return caches.keys().then(function (names) {
      return Promise.all(names.filter(function (n) {
        return n.indexOf(VPREFIX) === 0 && n !== VPREFIX + version;
      }).map(function (n) { return caches.open(n); }));
    });
  }

  /* Removes cached files the state no longer wants (group unticked). */
  async function prune(manifest, state, base) {
    var cache = await caches.open(VPREFIX + manifest.version);
    var keep = new Set(wantedFiles(manifest, state).map(function (f) { return key(base, f.path); }));
    keep.add(key(base, MANIFEST_KEY));
    var reqs = await cache.keys();
    for (var i = 0; i < reqs.length; i++) {
      if (!keep.has(reqs[i].url)) await cache.delete(reqs[i]);
    }
  }

  /*
   * Brings cache qth-offline-v-<manifest.version> to the files [state] wants.
   * Per file: already there with the right SHA-256 -> skip; in an older
   * version's cache with the same SHA-256 -> copy (no download); else
   * download (revalidated, `no-cache`) and check size + SHA-256, so a file
   * of another build (a deploy in between) is never stored. Resumable: an
   * interrupted run keeps what it finished.
   */
  async function syncVersion(manifest, state, base, opts) {
    opts = opts || {};
    var cache = await caches.open(VPREFIX + manifest.version);
    var others = await otherVersionCaches(manifest.version);
    var files = wantedFiles(manifest, state);
    var total = 0, done = 0;
    files.forEach(function (f) { total += f.size; });
    var queue = files.slice();
    var failed = null;
    var report = function () { if (opts.onProgress) opts.onProgress(done, total); };
    report();

    async function one(f) {
      var url = key(base, f.path);
      var hit = await cache.match(url);
      if (hit && hit.headers.get(SHA_HEADER) === f.sha256) return;
      for (var i = 0; i < others.length; i++) {
        var old = await others[i].match(url);
        if (old && old.headers.get(SHA_HEADER) === f.sha256) {
          await cache.put(url, old);
          return;
        }
      }
      var resp = await fetch(url, {cache: 'no-cache', credentials: 'same-origin', signal: opts.signal});
      if (!resp.ok) throw new Error(f.path + ': HTTP ' + resp.status);
      var buf = await resp.arrayBuffer();
      if (buf.byteLength !== f.size || (await sha256(buf)) !== f.sha256) {
        var e = new Error(f.path + ' differs from offline_manifest.json (a newer version was deployed: reload the page)');
        e.qthStale = true;
        throw e;
      }
      var h = new Headers();
      h.set('content-type', resp.headers.get('content-type') || 'application/octet-stream');
      h.set(SHA_HEADER, f.sha256);
      await cache.put(url, new Response(buf, {headers: h}));
    }

    async function worker() {
      while (queue.length && !failed) {
        if (opts.signal && opts.signal.aborted) {
          var a = new Error('cancelled');
          a.qthAbort = true;
          throw a;
        }
        var f = queue.shift();
        try {
          await one(f);
        } catch (e) {
          failed = failed || e;
          throw e;
        }
        done += f.size;
        report();
      }
    }

    var workers = [];
    for (var i = 0; i < POOL; i++) workers.push(worker());
    var results = await Promise.allSettled(workers);
    if (failed) throw failed;
    for (var j = 0; j < results.length; j++) if (results[j].status === 'rejected') throw results[j].reason;
    await cache.put(key(base, MANIFEST_KEY), new Response(JSON.stringify(manifest), {headers: {'content-type': 'application/json'}}));
    await prune(manifest, state, base);
    return {done: done, total: total};
  }

  /*
   * Groups of [state] (plus 'app') whose files are ALL in this version's
   * cache with the right SHA-256.
   */
  async function completeGroups(manifest, state, base) {
    var cache = await caches.open(VPREFIX + manifest.version);
    var files = wantedFiles(manifest, state);
    var ok = {};
    files.forEach(function (f) { if (!(f.group in ok)) ok[f.group] = true; });
    for (var i = 0; i < files.length; i++) {
      var f = files[i];
      if (!ok[f.group]) continue;
      var hit = await cache.match(key(base, f.path));
      if (!hit || hit.headers.get(SHA_HEADER) !== f.sha256) ok[f.group] = false;
    }
    return Object.keys(ok).filter(function (g) { return ok[g]; });
  }

  /*
   * A sync that failed or was cancelled: back to what was there before.
   *  - the previous choice was complete -> it again ('restored');
   *  - no offline mode installed -> nothing ('cleared');
   *  - installed, but the previous run was itself interrupted (pending) ->
   *    only the groups whose files are all here, the rest pruned ('kept');
   *    pending stays only when the app shell itself is incomplete.
   * Returns what it did.
   */
  async function rollback(manifest, prev, cur, base, registered) {
    if (prev && !prev.pending) {
      await writeState(base, prev);
      await prune(manifest, prev, base);
      return 'restored';
    }
    if (!registered) {
      await writeState(base, null);
      await caches.delete(VPREFIX + manifest.version);
      return 'cleared';
    }
    var asked = Array.from(new Set(((cur && cur.groups) || []).concat((prev && prev.groups) || [])));
    var base0 = cur || prev || {};
    var probe = {groups: asked, variant: base0.variant || null, ext: base0.ext || []};
    var done = await completeGroups(manifest, probe, base);
    var kept = {
      groups: asked.filter(function (g) { return done.indexOf(g) >= 0; }),
      variant: probe.variant,
      ext: probe.ext,
      pending: done.indexOf('app') < 0
    };
    await writeState(base, kept);
    await prune(manifest, kept, base);
    return 'kept';
  }

  /* Fonts / CDN CanvasKit the page loaded (immutable, versioned URLs). */
  async function cacheExt(urls, signal) {
    var c = await caches.open(EXT);
    for (var i = 0; i < urls.length; i++) {
      var u = urls[i];
      if (await c.match(u)) continue;
      try {
        var r = await fetch(u, {mode: 'cors', credentials: 'omit', signal: signal});
        if (r.ok) await c.put(u, r);
        else if (u.indexOf('/flutter-canvaskit/') >= 0) throw new Error(u + ': HTTP ' + r.status);
      } catch (e) {
        // A missing font only changes text rendering; a missing CDN CanvasKit
        // would stop the app from starting offline.
        if (isAbort(e) || u.indexOf('/flutter-canvaskit/') >= 0) throw e;
      }
    }
  }

  async function dropOtherVersions(version) {
    var names = await caches.keys();
    for (var i = 0; i < names.length; i++) {
      if (names[i].indexOf(VPREFIX) === 0 && names[i] !== VPREFIX + version) await caches.delete(names[i]);
    }
  }

  // ── Service worker side ──────────────────────────────────────────────────

  /* install: the files of this worker's version (state = the user's groups). */
  async function installVersion(version, scope) {
    if (version.indexOf('__') === 0) throw new Error('qth_sw.js is not stamped: run tool/web_offline_manifest.dart');
    var r = await fetch(key(scope, MANIFEST), {cache: 'no-store'});
    if (!r.ok) throw new Error(MANIFEST + ': HTTP ' + r.status);
    var m = await r.json();
    // A deploy between fetching qth_sw.js and the manifest: fail, the browser
    // retries on a later visit.
    if (m.version !== version) throw new Error('manifest ' + m.version + ' does not match worker ' + version);
    var state = await readState(scope);
    if (!state) throw new Error('offline mode is off');
    await syncVersion(m, state, scope, {});
    await carryOver(m, scope);
    await cacheExt(state.ext || [], null);
  }

  /*
   * Files an older version kept beyond the chosen groups (fetched while in
   * use, see keepFetched) and unchanged in [manifest] (same SHA-256): copied
   * into the new version's cache, so they stay cache-first after a deploy
   * (no download). Returns how many were copied.
   */
  async function carryOver(manifest, base) {
    var cache = await caches.open(VPREFIX + manifest.version);
    var byUrl = new Map();
    manifest.files.forEach(function (f) { byUrl.set(key(base, f.path), f); });
    var others = await otherVersionCaches(manifest.version);
    var n = 0;
    for (var i = 0; i < others.length; i++) {
      var reqs = await others[i].keys();
      for (var j = 0; j < reqs.length; j++) {
        var f = byUrl.get(reqs[j].url);
        if (!f) continue;
        var old = await others[i].match(reqs[j].url);
        if (!old || old.headers.get(SHA_HEADER) !== f.sha256) continue;
        var cur = await cache.match(reqs[j].url);
        if (cur && cur.headers.get(SHA_HEADER) === f.sha256) continue;
        await cache.put(reqs[j].url, old);
        n++;
      }
    }
    return n;
  }

  /* path -> manifest entry of [version] (from its cache), memoized. */
  var fileIndexes = {};
  function fileIndex(version, base) {
    if (!fileIndexes[version]) {
      fileIndexes[version] = readManifest(version, base).then(function (m) {
        var idx = new Map();
        if (m && m.files) m.files.forEach(function (f) { idx.set(f.path, f); });
        if (!m) delete fileIndexes[version]; // not installed yet: ask again next time
        return idx;
      }, function () {
        delete fileIndexes[version];
        return new Map();
      });
    }
    return fileIndexes[version];
  }

  /* Whether bytes fetched for [entry] are exactly this build's file. */
  function matchesEntry(entry, byteLength, sha) {
    return !!entry && byteLength === entry.size && sha === entry.sha256;
  }

  /*
   * A file of this version that was not in its cache (its group was not
   * chosen, e.g. the city lists) came from the network: keep it, so the next
   * start reads it from the cache too - only if it is byte for byte the file
   * the version's manifest lists (a deploy in between serves a newer file:
   * that one is used now but never stored under the old version). Returns
   * whether it was stored.
   */
  async function keepFetched(version, base, rel, url, resp) {
    var entry = (await fileIndex(version, base)).get(rel);
    if (!entry) return false;
    var buf = await resp.arrayBuffer();
    if (!matchesEntry(entry, buf.byteLength, buf.byteLength === entry.size ? await sha256(buf) : '')) return false;
    var h = new Headers();
    h.set('content-type', resp.headers.get('content-type') || 'application/octet-stream');
    h.set(SHA_HEADER, entry.sha256);
    await (await caches.open(VPREFIX + version)).put(url, new Response(buf, {headers: h}));
    return true;
  }

  /*
   * This version's cached copy, else the network (then kept: keepFetched,
   * in the background via [event].waitUntil - the page gets the response
   * at once).
   */
  async function fromVersion(version, url, req, rel, event, base) {
    try {
      var c = await caches.open(VPREFIX + version);
      var hit = await c.match(url);
      if (hit) return hit;
    } catch (e) { /* fall through to the network */ }
    var r = await fetch(req);
    if (r.ok && r.status === 200 && r.type === 'basic' && rel && event) {
      var keep = keepFetched(version, base, rel, url, r.clone()).catch(function () { return false; });
      try { event.waitUntil(keep); } catch (e) { /* respondWith already settled: best effort */ }
    }
    return r;
  }

  async function fromExt(req) {
    var c = await caches.open(EXT);
    var hit = await c.match(req.url);
    if (hit) return hit;
    var r = await fetch(req);
    if (r.ok && (r.type === 'cors' || r.type === 'basic')) {
      try { await c.put(req.url, r.clone()); } catch (e) { /* quota: just not kept */ }
    }
    return r;
  }

  /*
   * fetch: this build's files from its own version cache (falls back to the
   * network for groups not kept offline, and keeps what it fetched there, so
   * the next start needs no network for it: cache-first for every file the
   * planner used; updates come only as a new version = a new worker, never
   * file by file); fonts / CDN CanvasKit cache-first;
   * EVERYTHING else (map tiles, Overpass, /maps/ packs, the manifest, the
   * worker itself) is left to the browser.
   */
  function handleFetch(event, version, scope) {
    var req = event.request;
    if (req.method !== 'GET' || req.headers.has('range')) return;
    var url = new URL(req.url);
    if (url.origin === self.location.origin) {
      if (req.url.indexOf(scope) !== 0) return;
      var rel = url.pathname.slice(new URL(scope).pathname.length);
      if (rel === 'qth_sw.js' || rel === MANIFEST || rel.indexOf('maps/') === 0 || rel.indexOf('__qth_offline/') === 0) return;
      if (req.mode === 'navigate') {
        // /, /index.html and the planner's addresses (/bandplan, /poi/…):
        // this version's index.html, also offline. Other pages: the network.
        rel = navigationFile(rel);
        if (rel === null) return;
      } else if (rel === '') {
        rel = 'index.html';
      }
      event.respondWith(fromVersion(version, key(scope, rel), req, rel, event, scope));
    } else if (EXT_RE.test(req.url)) {
      event.respondWith(fromExt(req));
    }
  }

  /*
   * What the page does at start-up (before the planner loads) - pure:
   *  'activate' a new version that finished installing in the background
   *  (during an earlier visit) while this page is controlled by the old
   *  one: switch now and reload, so a deploy is picked up on the next load
   *  and the planner never runs half old / half new;
   *  'register' (offline mode on: keep the worker registered and updated);
   *  'watch' (off here, but a worker may exist from another tab's opt-in);
   *  'none' (unsupported).
   */
  function bootAction(supportedWhy, offlineOn, hasWaiting, controlled) {
    if (supportedWhy !== '') return 'none';
    if (hasWaiting && controlled) return 'activate';
    return offlineOn ? 'register' : 'watch';
  }

  var core = {
    VPREFIX: VPREFIX, META: META, EXT: EXT, PREFIX: PREFIX, MANIFEST: MANIFEST,
    wantedFiles: wantedFiles, readState: readState, writeState: writeState, readManifest: readManifest,
    syncVersion: syncVersion, prune: prune, cacheExt: cacheExt, completeGroups: completeGroups, rollback: rollback, dropOtherVersions: dropOtherVersions,
    installVersion: installVersion, handleFetch: handleFetch, sha256: sha256,
    fromVersion: fromVersion, keepFetched: keepFetched, carryOver: carryOver, matchesEntry: matchesEntry, bootAction: bootAction,
    navigationFile: navigationFile, ROUTE_RE: ROUTE_RE
  };
  self.qthOfflineCore = core;

  if (typeof window === 'undefined' || typeof document === 'undefined') return;

  // ── Page side: window.qthOffline (lib/services/web_offline_web.dart) ─────

  var base = document.baseURI;
  var swUrl = key(base, 'qth_sw.js');
  var current = null;          // AbortController of a running sync
  var updateCb = null;
  var updateSeen = false;
  var reloadOnChange = false;

  function devHost() {
    var h = location.hostname;
    return h === 'localhost' || h === '127.0.0.1' || h === '[::1]' || h === '::1';
  }

  // On localhost (flutter run, local tests) only with ?offline-dev=1 (kept in
  // localStorage; ?offline-dev=0 clears it), so a dev session never gets a
  // service worker by accident.
  try {
    var q = new URLSearchParams(location.search).get('offline-dev');
    if (q === '1') localStorage.setItem('qth_offline_dev', '1');
    if (q === '0') localStorage.removeItem('qth_offline_dev');
  } catch (e) { /* no localStorage */ }

  function supported() {
    if (!self.isSecureContext) return 'needs https';
    if (!('serviceWorker' in navigator) || !self.caches || !self.crypto || !crypto.subtle) {
      return 'this browser (or a private window) does not allow offline storage';
    }
    try {
      if (devHost() && localStorage.getItem('qth_offline_dev') !== '1') return 'off on localhost (add ?offline-dev=1 to the address)';
    } catch (e) {
      return 'no local storage';
    }
    return '';
  }

  function isOurs(reg) {
    var w = reg && (reg.active || reg.waiting || reg.installing);
    return !!(w && w.scriptURL.split('?')[0] === swUrl);
  }

  async function registration() {
    try {
      var reg = await navigator.serviceWorker.getRegistration(base);
      return isOurs(reg) ? reg : null;
    } catch (e) {
      return null;
    }
  }

  function askVersion(worker) {
    return new Promise(function (resolve) {
      var ch = new MessageChannel();
      var t = setTimeout(function () { resolve(null); }, 3000);
      ch.port1.onmessage = function (e) { clearTimeout(t); resolve(e.data && e.data.version || null); };
      worker.postMessage({type: 'version'}, [ch.port2]);
    });
  }

  function detect() {
    var names = [];
    try {
      names = performance.getEntriesByType('resource').map(function (e) { return e.name; });
    } catch (e) { /* none */ }
    var variant = null;
    if (names.some(function (n) { return /canvaskit\/chromium\/canvaskit\.wasm/.test(n); })) variant = 'chromium';
    else if (names.some(function (n) { return /canvaskit\/canvaskit\.wasm/.test(n); })) variant = 'full';
    var ext = names.filter(function (n) { return EXT_RE.test(n) && !/\.symbols$/.test(n); });
    return {variant: variant, ext: Array.from(new Set(ext))};
  }

  function fireUpdate() {
    updateSeen = true;
    if (updateCb) setTimeout(updateCb, 0);
  }

  function watch(reg) {
    if (reg.waiting && navigator.serviceWorker.controller) fireUpdate();
    reg.addEventListener('updatefound', function () {
      var w = reg.installing;
      if (!w) return;
      w.addEventListener('statechange', function () {
        if (w.state === 'installed' && navigator.serviceWorker.controller) fireUpdate();
      });
    });
  }

  function waitActive(reg) {
    return new Promise(function (resolve, reject) {
      if (reg.active && !reg.installing && !reg.waiting) return resolve(reg);
      var w = reg.installing || reg.waiting;
      if (!w) return resolve(reg);
      w.addEventListener('statechange', function () {
        if (w.state === 'activated') resolve(reg);
        else if (w.state === 'redundant') reject(new Error('the service worker failed to install (a deploy in between? reload and retry)'));
        else if (w.state === 'installed' && reg.active) resolve(reg); // waiting behind an older version
      });
    });
  }

  /* The manifest the dialog works with: the installed version's, else the server's. */
  async function currentManifest() {
    var reg = await registration();
    if (reg && reg.active) {
      var v = await askVersion(reg.active);
      if (v) {
        var m = await readManifest(v, base);
        if (m) return {manifest: m, installed: true};
      }
    }
    var r = await fetch(key(base, MANIFEST), {cache: 'no-store'});
    if (!r.ok) throw new Error('no ' + MANIFEST + ' on the server (HTTP ' + r.status + ')');
    return {manifest: await r.json(), installed: false};
  }

  var api = {
    supported: supported,

    /*
     * Start-up (flutter_bootstrap.js). Resolves true when a new version is
     * being switched to (the page reloads in a moment: don't start the
     * planner), else false. Never rejects.
     */
    boot: function () {
      if (supported() !== '') return Promise.resolve(false);
      var had = !!navigator.serviceWorker.controller;
      navigator.serviceWorker.addEventListener('controllerchange', function () {
        // A new version took over (accepted here or in another tab): reload,
        // so this page never mixes two builds.
        if (had || reloadOnChange) location.reload();
      });
      var on = false;
      try { on = localStorage.getItem('qth_offline') === '1'; } catch (e) { /* no */ }
      return registration().then(function (reg) {
        if (bootAction('', on, !!(reg && reg.waiting), had) === 'activate') {
          // Installed during an earlier visit: switch before the planner
          // loads (controllerchange above reloads into the new version).
          // Only once this page's own files have loaded: a skipWaiting
          // while the old worker is still serving them was seen to never
          // activate (Chrome), and the page then waited for nothing.
          reloadOnChange = true;
          var w = reg.waiting;
          var go = function () { setTimeout(function () { w.postMessage({type: 'skipWaiting'}); }, 50); };
          if (document.readyState === 'complete') go();
          else window.addEventListener('load', go, {once: true});
          return true;
        }
        (on ? navigator.serviceWorker.register(swUrl, {scope: './', updateViaCache: 'none'}) : Promise.resolve(reg))
          .then(function (r) {
            if (!r || !isOurs(r)) return;
            watch(r);
            // The update check, once per page load and only when online:
            // register() of an existing registration does not check (spec),
            // and the browser's own check after a navigation may be delayed.
            // qth_sw.js is under 1 kB; a new version installs in the
            // background and is switched to on the next start (above).
            if (on && reg && navigator.onLine !== false) r.update().catch(function () { /* offline / server down */ });
          })
          .catch(function () { return registration().then(function (r) { if (r) watch(r); }); });
        return false;
      }).catch(function () { return false; });
    },

    status: async function () {
      var reg = await registration();
      var state = null;
      try { state = await readState(base); } catch (e) { /* none */ }
      var version = reg && reg.active ? await askVersion(reg.active) : null;
      return JSON.stringify({
        active: !!(reg && reg.active),
        controlled: !!navigator.serviceWorker.controller,
        version: version,
        groups: state ? state.groups : [],
        pending: !!(state && state.pending),
        updateReady: !!(reg && reg.waiting) || updateSeen,
        variant: (state && state.variant) || detect().variant
      });
    },

    manifest: async function () {
      var r = await currentManifest();
      return JSON.stringify({manifest: r.manifest, installed: r.installed});
    },

    estimate: async function () {
      if (!navigator.storage || !navigator.storage.estimate) return '';
      var e = await navigator.storage.estimate();
      return JSON.stringify({usage: e.usage || 0, quota: e.quota || 0});
    },

    persisted: async function () {
      return !!(navigator.storage && navigator.storage.persisted && await navigator.storage.persisted());
    },

    persist: async function () {
      return !!(navigator.storage && navigator.storage.persist && await navigator.storage.persist());
    },

    /* groups: JSON array of group names; progress(doneBytes, totalBytes). */
    sync: async function (groupsJson, progress) {
      var why = supported();
      if (why) return 'error: ' + why;
      if (current) return 'error: already running';
      var ctl = new AbortController();
      current = ctl;
      var prev = null, cur = null, manifest = null;
      try {
        var waiting = await registration();
        if (waiting && waiting.waiting) {
          var w = new Error('a new version is ready: reload the page first');
          w.qthStale = true;
          throw w;
        }
        prev = await readState(base);
        manifest = (await currentManifest()).manifest;
        var d = detect();
        cur = {
          groups: JSON.parse(groupsJson),
          variant: d.variant || (prev && prev.variant) || null,
          ext: Array.from(new Set(((prev && prev.ext) || []).concat(d.ext))),
          pending: true
        };
        await writeState(base, cur);
        await syncVersion(manifest, cur, base, {signal: ctl.signal, onProgress: progress});
        await cacheExt(cur.ext, ctl.signal);
        cur.pending = false;
        await writeState(base, cur);
        localStorage.setItem('qth_offline', '1');
        var reg = await registration();
        if (!reg) {
          reg = await navigator.serviceWorker.register(swUrl, {scope: './', updateViaCache: 'none'});
          watch(reg);
        }
        await waitActive(reg);
        return 'ok';
      } catch (e) {
        // Back to what was there before: the previous choice, or nothing, or
        // (after an earlier interrupted run) what is complete (rollback).
        try {
          if (manifest) {
            var how = await rollback(manifest, prev, cur, base, !!(await registration()));
            if (how === 'cleared') localStorage.removeItem('qth_offline');
          }
        } catch (e2) { /* best effort */ }
        if (isAbort(e)) return 'cancelled';
        if (e && e.qthStale) return 'stale: ' + e.message;
        return 'error: ' + (e && e.message || e);
      } finally {
        current = null;
      }
    },

    cancel: function () {
      if (current) current.abort();
    },

    remove: async function () {
      if (current) current.abort();
      var regs = [];
      try { regs = await navigator.serviceWorker.getRegistrations(); } catch (e) { /* none */ }
      for (var i = 0; i < regs.length; i++) if (isOurs(regs[i])) await regs[i].unregister();
      var names = await caches.keys();
      for (var j = 0; j < names.length; j++) if (names[j].indexOf(PREFIX) === 0) await caches.delete(names[j]);
      try { localStorage.removeItem('qth_offline'); } catch (e) { /* none */ }
      updateSeen = false;
      return 'ok';
    },

    onUpdate: function (cb) {
      updateCb = cb;
      if (updateSeen) setTimeout(cb, 0);
    },

    applyUpdate: async function () {
      var reg = await registration();
      reloadOnChange = true;
      if (reg && reg.waiting) reg.waiting.postMessage({type: 'skipWaiting'});
      else location.reload();
    }
  };
  self.qthOffline = api;
})(self);
