/*
 * QTH Planner service worker (S22 part B, docs/hosting.md section 3.2).
 *
 * Registered only after the user chose "Make available offline..." in the
 * planner menu (web/qth_offline.js). One worker = one build: the version
 * below is stamped by tool/web_offline_manifest.dart after `flutter build web`
 * (a new build -> new bytes -> the browser installs the new worker next to
 * the running one). The new worker downloads only what changed (unchanged
 * files are copied from the old version's cache by SHA-256) and then WAITS:
 * the planner shows "New version - reload"; the user's click, or the next
 * start of the planner (qthOffline.boot, before the app loads), sends
 * skipWaiting and the page reloads into the new version, so a page never
 * mixes two builds.
 *
 * Serve this file and offline_manifest.json with `Cache-Control: no-cache`
 * (deploy/nginx/qth.conf does: its default for the planner).
 */
'use strict';

const QTH_OFFLINE_VERSION = '__QTH_OFFLINE_VERSION__';

importScripts('qth_offline.js');
const core = self.qthOfflineCore;

self.addEventListener('install', (event) => {
  event.waitUntil(core.installVersion(QTH_OFFLINE_VERSION, self.registration.scope));
});

self.addEventListener('activate', (event) => {
  // Older versions' files are no longer needed: every page that used them
  // reloads (or was closed) before this worker can activate.
  event.waitUntil(core.dropOtherVersions(QTH_OFFLINE_VERSION));
});

self.addEventListener('message', (event) => {
  const d = event.data || {};
  if (d.type === 'skipWaiting') self.skipWaiting();
  if (d.type === 'version' && event.ports && event.ports[0]) event.ports[0].postMessage({version: QTH_OFFLINE_VERSION});
});

self.addEventListener('fetch', (event) => {
  core.handleFetch(event, QTH_OFFLINE_VERSION, self.registration.scope);
});
