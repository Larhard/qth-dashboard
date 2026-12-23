import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/map/tile_cache/web_tile_cache.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/web_offline_manifest.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/planner/planner_offline.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/offline_bridge.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';

import 'planner_test_support.dart';
import 'tile_cache_contract_support.dart' show FakeTileRecordStore;

const _mb = 1048576;

WebOfflineManifest _manifest() => const WebOfflineManifest(version: 'v1', files: [
      WebOfflineFile(path: 'main.dart.js', group: OfflineGroup.app, size: 4 * _mb, sha256: 'a'),
      WebOfflineFile(path: 'canvaskit/canvaskit.wasm', group: OfflineGroup.app, size: 7 * _mb, sha256: 'b', variant: 'full'),
      WebOfflineFile(
          path: 'canvaskit/chromium/canvaskit.wasm', group: OfflineGroup.app, size: 6 * _mb, sha256: 'c', variant: 'chromium'),
      WebOfflineFile(path: 'assets/assets/refs/sota.tsv', group: OfflineGroup.poi, size: 15 * _mb, sha256: 'd'),
      WebOfflineFile(path: 'assets/assets/refs/playground.tsv', group: OfflineGroup.playgrounds, size: 34 * _mb, sha256: 'e'),
      WebOfflineFile(path: 'assets/assets/basemap/w.bin', group: OfflineGroup.basemap, size: 5 * _mb, sha256: 'f'),
      // No cities / zones / other in this build: not offered.
    ]);

/// Stands in for window.qthOffline.
class FakeBridge implements OfflineBridge {
  String? reason;
  OfflineStatus st;
  bool installed = false;
  bool isPersisted = false;
  bool persistAnswer = true;
  Object? manifestError;
  final calls = <String>[];
  Set<OfflineGroup>? synced;
  Completer<OfflineSyncResult>? running;
  void Function(int, int)? progress;
  void Function()? updateCb;

  FakeBridge({this.reason, this.st = OfflineStatus.none});

  @override
  String? get unsupportedReason => reason;

  @override
  Future<OfflineStatus> status() async {
    calls.add('status');
    return st;
  }

  @override
  Future<OfflineManifestInfo> manifest() async {
    calls.add('manifest');
    if (manifestError != null) throw manifestError!;
    return OfflineManifestInfo(_manifest(), installed: installed);
  }

  @override
  Future<OfflineStorage?> estimate() async => const OfflineStorage(100 * _mb, 2100 * _mb);

  @override
  Future<bool> persisted() async => isPersisted;

  @override
  Future<bool> persist() async {
    calls.add('persist');
    return isPersisted = persistAnswer;
  }

  @override
  Future<OfflineSyncResult> sync(Set<OfflineGroup> groups, void Function(int done, int total) onProgress) {
    calls.add('sync');
    synced = groups;
    progress = onProgress;
    running = Completer();
    return running!.future;
  }

  /// Finishes a running sync like the browser would.
  void finish(OfflineSyncResult r, {OfflineStatus? after}) {
    if (after != null) st = after;
    running!.complete(r);
  }

  @override
  void cancel() {
    calls.add('cancel');
    running?.complete(const OfflineSyncResult(OfflineSyncOutcome.cancelled));
  }

  @override
  Future<void> remove() async {
    calls.add('remove');
    st = OfflineStatus.none;
  }

  @override
  void onUpdateReady(void Function() cb) => updateCb = cb;

  @override
  Future<void> applyUpdate() async => calls.add('applyUpdate');
}

void main() {
  OfflineController ctl(FakeBridge b, {List<String>? saved, List<List<String>>? saves}) => OfflineController(
      bridge: b, readSelection: () => saved, saveSelection: (g) => saves?.add(g));

  group('OfflineController', () {
    test('first open: defaults (app + POI lists + basemap), groups this build has, sizes for this browser\'s CanvasKit', () async {
      final b = FakeBridge(st: const OfflineStatus(variant: 'chromium'));
      final c = ctl(b);
      await c.load();
      expect(c.groups, [OfflineGroup.app, OfflineGroup.poi, OfflineGroup.playgrounds, OfflineGroup.basemap]);
      expect(c.selection, {OfflineGroup.app, OfflineGroup.poi, OfflineGroup.basemap}); // 'other' default-on but absent here
      expect(c.sizeOf(OfflineGroup.app), 10 * _mb); // main + the chromium variant only
      expect(c.selectedBytes, 30 * _mb); // app 10 + POI 15 + basemap 5
      expect(c.storage!.free, 2000 * _mb);
      expect(c.canStart, isTrue);
      expect(c.upToDate, isFalse);
    });

    test('the last choice is re-ticked; an active install shows what it keeps', () async {
      final c = ctl(FakeBridge(), saved: ['poi', 'basemap', 'bogus']);
      await c.load();
      expect(c.selection, {OfflineGroup.app, OfflineGroup.poi, OfflineGroup.basemap});

      final active = FakeBridge(st: const OfflineStatus(active: true, groups: {OfflineGroup.playgrounds}));
      final c2 = ctl(active, saved: ['poi']);
      await c2.load();
      expect(c2.selection, {OfflineGroup.app, OfflineGroup.playgrounds});
      expect(c2.isHeld(OfflineGroup.app), isTrue);
      expect(c2.isHeld(OfflineGroup.poi), isFalse);
      expect(c2.upToDate, isTrue);
      c2.toggle(OfflineGroup.basemap);
      expect(c2.newBytes, 5 * _mb);
      expect(c2.upToDate, isFalse);
    });

    test('toggle: the app cannot be unticked', () async {
      final c = ctl(FakeBridge());
      await c.load();
      c.toggle(OfflineGroup.app);
      expect(c.selection, contains(OfflineGroup.app));
      c.toggle(OfflineGroup.playgrounds);
      expect(c.selection, contains(OfflineGroup.playgrounds));
      c.toggle(OfflineGroup.playgrounds);
      expect(c.selection, isNot(contains(OfflineGroup.playgrounds)));
    });

    test('download: asks for persistent storage, saves the choice, reports progress, then ready', () async {
      final b = FakeBridge();
      final saves = <List<String>>[];
      final c = ctl(b, saves: saves);
      await c.load();
      final f = c.start(); // basemap is on by default
      await Future<void>.delayed(Duration.zero);
      expect(c.running, isTrue);
      expect(b.calls, contains('persist'));
      expect(saves.single, ['app', 'poi', 'basemap']);
      expect(b.synced, {OfflineGroup.app, OfflineGroup.poi, OfflineGroup.basemap});
      b.progress!(10 * _mb, 30 * _mb);
      expect(c.done, 10 * _mb);
      expect(c.canStart, isFalse); // no second run while one is going
      b.finish(const OfflineSyncResult(OfflineSyncOutcome.ok),
          after: const OfflineStatus(active: true, groups: {OfflineGroup.poi, OfflineGroup.basemap}));
      await f;
      expect(c.running, isFalse);
      expect(c.status.ready, isTrue);
      expect(c.messageIsError, isFalse);
      expect(c.message, startsWith('Ready'));
      expect(c.persisted, isTrue);
    });

    test('persistent storage already granted: not asked again', () async {
      final b = FakeBridge()..isPersisted = true;
      final c = ctl(b);
      await c.load();
      final f = c.start();
      await Future<void>.delayed(Duration.zero);
      b.finish(const OfflineSyncResult(OfflineSyncOutcome.ok));
      await f;
      expect(b.calls, isNot(contains('persist')));
    });

    test('cancel, a newer deploy, an error: readable outcomes', () async {
      final b = FakeBridge();
      final c = ctl(b);
      await c.load();
      var f = c.start();
      await Future<void>.delayed(Duration.zero);
      c.cancel();
      await f;
      expect(b.calls, contains('cancel'));
      expect(c.message, startsWith('Cancelled'));

      f = c.start();
      await Future<void>.delayed(Duration.zero);
      b.finish(const OfflineSyncResult(OfflineSyncOutcome.stale, 'sota.tsv differs'));
      await f;
      expect(c.messageIsError, isTrue);
      expect(c.message, contains('reload the page'));

      f = c.start();
      await Future<void>.delayed(Duration.zero);
      b.finish(const OfflineSyncResult(OfflineSyncOutcome.error, 'QuotaExceededError'));
      await f;
      expect(c.message, 'Download failed: QuotaExceededError');
    });

    test('audit C: after an interrupted download, cancelling says what was kept (not "nothing changed")', () async {
      // A tab was closed mid-download: groups asked for, not all here.
      final b = FakeBridge(
          st: const OfflineStatus(active: true, groups: {OfflineGroup.poi, OfflineGroup.cities}, pending: true));
      final c = ctl(b);
      await c.load();
      expect(c.isHeld(OfflineGroup.app), isTrue, reason: 'installed with the worker');
      expect(c.isHeld(OfflineGroup.poi), isFalse, reason: 'pending: not known to be complete');
      expect(c.isHeld(OfflineGroup.cities), isFalse);
      final f = c.start();
      await Future<void>.delayed(Duration.zero);
      // The browser pruned to the complete groups (qth_offline.js rollback).
      b.finish(const OfflineSyncResult(OfflineSyncOutcome.cancelled),
          after: const OfflineStatus(active: true, groups: {OfflineGroup.poi}));
      await f;
      expect(c.message, isNot(contains('nothing changed')));
      expect(c.message, contains('interrupted'));
      expect(c.message, contains(OfflineGroup.poi.label));
      expect(c.message, isNot(contains(OfflineGroup.cities.label)));
      expect(c.isHeld(OfflineGroup.poi), isTrue);
      expect(c.isHeld(OfflineGroup.cities), isFalse);

      // Failing while the app shell itself is incomplete: honest too.
      b.st = const OfflineStatus(active: true, groups: {OfflineGroup.poi}, pending: true);
      await c.refreshStatus();
      final g = c.start();
      await Future<void>.delayed(Duration.zero);
      b.finish(const OfflineSyncResult(OfflineSyncOutcome.error, 'HTTP 500'),
          after: const OfflineStatus(active: true, pending: true));
      await g;
      expect(c.message, startsWith('Download failed: HTTP 500'));
      expect(c.message, contains('still incomplete'));
      expect(c.messageIsError, isTrue);

      // Without an earlier interruption the old wording stays.
      b.st = const OfflineStatus(active: true, groups: {OfflineGroup.poi});
      await c.refreshStatus();
      final h = c.start();
      await Future<void>.delayed(Duration.zero);
      c.cancel();
      await h;
      expect(c.message, 'Cancelled: nothing changed.');
    });

    test('audit C: qth_offline.js rollback (node, when installed): an interrupted run keeps only complete groups',
        () async {
      final dir = Directory.systemTemp.createTempSync('qth_sw_rollback');
      addTearDown(() => dir.deleteSync(recursive: true));
      final script = File('${dir.path}/rb.js')
        ..writeAsStringSync('''
global.self = global;
// A minimal Cache Storage in memory (url -> Response).
const store = new Map();
function cacheFor(name) {
  if (!store.has(name)) store.set(name, new Map());
  const m = store.get(name);
  return {
    match: async (u) => { const r = m.get(typeof u === 'string' ? u : u.url); return r ? r.clone() : undefined; },
    put: async (u, r) => { m.set(typeof u === 'string' ? u : u.url, r); },
    delete: async (u) => m.delete(typeof u === 'string' ? u : u.url),
    keys: async () => Array.from(m.keys()).map((url) => ({url})),
  };
}
global.caches = {
  open: async (n) => cacheFor(n),
  keys: async () => Array.from(store.keys()),
  delete: async (n) => store.delete(n),
};
require(${jsonEncode(File('web/qth_offline.js').absolute.path)});
const core = self.qthOfflineCore;
const base = 'https://x.test/';
const f = (path, group, sha) => ({path, group, size: 1, sha256: sha});
const manifest = {version: 'v1', files: [
  f('index.html', 'app', 'a1'), f('main.dart.js', 'app', 'a2'),
  f('assets/sota.tsv', 'poi', 'p1'), f('assets/pota.tsv', 'poi', 'p2'),
  f('assets/cities.bin', 'cities', 'c1'), f('assets/cities2.bin', 'cities', 'c2'),
]};
async function put(path, sha) {
  const h = new Headers(); h.set('x-qth-sha256', sha);
  await cacheFor('qth-offline-v-v1').put(base + path, new Response('x', {headers: h}));
}
(async () => {
  const out = {};
  // Installed app + all of poi; cities only half (the tab was closed).
  for (const [p, s] of [['index.html', 'a1'], ['main.dart.js', 'a2'], ['assets/sota.tsv', 'p1'],
                        ['assets/pota.tsv', 'p2'], ['assets/cities.bin', 'c1']]) await put(p, s);
  const prev = {groups: ['poi', 'cities'], variant: null, ext: [], pending: true};
  const cur = {groups: ['poi', 'cities', 'zones'], variant: null, ext: [], pending: true};
  await core.writeState(base, cur);
  out.how = await core.rollback(manifest, prev, cur, base, true);
  out.state = await core.readState(base);
  out.files = (await cacheFor('qth-offline-v-v1').keys()).map((r) => r.url.slice(base.length)).sort();
  // A wrong SHA counts as missing.
  await put('assets/sota.tsv', 'old');
  out.complete2 = (await core.completeGroups(manifest, {groups: ['poi']}, base)).sort();
  // Previous choice complete: restored as it was.
  out.how2 = await core.rollback(manifest, {groups: ['poi'], pending: false}, cur, base, true);
  out.state2 = await core.readState(base);
  // Nothing installed: cleared.
  out.how3 = await core.rollback(manifest, null, cur, base, false);
  out.state3 = await core.readState(base);
  out.v1 = store.has('qth-offline-v-v1');
  console.log(JSON.stringify(out));
})().catch((e) => { console.error(e); process.exit(1); });
''');
      final ProcessResult r;
      try {
        r = await Process.run('node', [script.path]);
      } on ProcessException {
        markTestSkipped('node not installed');
        return;
      }
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final o = jsonDecode('${r.stdout}'.trim()) as Map<String, dynamic>;
      expect(o['how'], 'kept');
      expect(o['state'], {'groups': ['poi'], 'variant': null, 'ext': <String>[], 'pending': false},
          reason: 'cities half-downloaded, zones never started: dropped; the app is complete so not pending');
      expect(o['files'], ['assets/pota.tsv', 'assets/sota.tsv', 'index.html', 'main.dart.js'],
          reason: 'the partial cities file was pruned');
      expect(o['complete2'], ['app'], reason: 'a file of another build does not count');
      expect(o['how2'], 'restored');
      expect((o['state2'] as Map)['groups'], ['poi']);
      expect(o['how3'], 'cleared');
      expect(o['state3'], isNull);
      expect(o['v1'], isFalse);
    });

    test('qth_offline.js cache-first (node, when installed): a file fetched from the network is kept only if it is '
        "this build's; kept files survive a deploy when unchanged; start-up switches to a waiting version", () async {
      final dir = Directory.systemTemp.createTempSync('qth_sw_keep');
      addTearDown(() => dir.deleteSync(recursive: true));
      final script = File('${dir.path}/keep.js')
        ..writeAsStringSync('''
global.self = global;
const store = new Map();
function cacheFor(name) {
  if (!store.has(name)) store.set(name, new Map());
  const m = store.get(name);
  return {
    match: async (u) => { const r = m.get(typeof u === 'string' ? u : u.url); return r ? r.clone() : undefined; },
    put: async (u, r) => { m.set(typeof u === 'string' ? u : u.url, r); },
    delete: async (u) => m.delete(typeof u === 'string' ? u : u.url),
    keys: async () => Array.from(m.keys()).map((url) => ({url})),
  };
}
global.caches = {
  open: async (n) => cacheFor(n),
  keys: async () => Array.from(store.keys()),
  delete: async (n) => store.delete(n),
};
require(${jsonEncode(File('web/qth_offline.js').absolute.path)});
const core = self.qthOfflineCore;
const base = 'https://x.test/';
const hexOf = async (t) => core.sha256(new TextEncoder().encode(t));
// What "the server" answers, and how often it was asked.
const served = {};
let fetches = 0;
global.fetch = async (req) => {
  fetches++;
  const url = typeof req === 'string' ? req : req.url;
  const body = served[url];
  const r = new Response(body === undefined ? 'nope' : body, {status: body === undefined ? 404 : 200});
  Object.defineProperty(r, 'type', {value: 'basic'});
  return r;
};
async function putManifest(version, files) {
  await cacheFor('qth-offline-v-' + version).put(base + '__qth_offline/manifest',
      new Response(JSON.stringify({version, files})));
}
async function serve(version, rel, event) {
  return core.fromVersion(version, base + rel, {url: base + rel}, rel, event, base);
}
function evt() {
  const waits = [];
  return {waits, waitUntil: (p) => waits.push(p)};
}
(async () => {
  const out = {};
  const cities = 'name\\tcountry\\nA\\tPL\\n';
  await putManifest('v1', [
    {path: 'assets/cities_detailed.tsv', group: 'cities', size: cities.length, sha256: await hexOf(cities)},
    {path: 'assets/sota.tsv', group: 'poi', size: 3, sha256: await hexOf('old')},
  ]);
  served[base + 'assets/cities_detailed.tsv'] = cities;
  served[base + 'assets/sota.tsv'] = 'new!'; // a deploy in between: not this build's file
  // 1st start: from the network (the page gets it at once), then kept.
  let e = evt();
  out.first = await (await serve('v1', 'assets/cities_detailed.tsv', e)).text();
  out.kept = await Promise.all(e.waits);
  // 2nd start: from the cache, no request.
  const before = fetches;
  out.second = await (await serve('v1', 'assets/cities_detailed.tsv', evt())).text();
  out.secondFetches = fetches - before;
  // Another build's bytes are served but never stored under v1.
  e = evt();
  out.stale = await (await serve('v1', 'assets/sota.tsv', e)).text();
  out.staleKept = await Promise.all(e.waits);
  out.staleCached = !!(await cacheFor('qth-offline-v-v1').match(base + 'assets/sota.tsv'));
  // Not in the manifest (e.g. a 404 or a file of no group): nothing kept.
  e = evt();
  await serve('v1', 'nothing.bin', e);
  out.missingWaits = e.waits.length;
  // A deploy: v2 has the same cities file (kept) and a new sota.
  await putManifest('v2', [
    {path: 'assets/cities_detailed.tsv', group: 'cities', size: cities.length, sha256: await hexOf(cities)},
    {path: 'assets/sota.tsv', group: 'poi', size: 4, sha256: await hexOf('new!')},
  ]);
  out.carried = await core.carryOver({version: 'v2', files: [
    {path: 'assets/cities_detailed.tsv', group: 'cities', size: cities.length, sha256: await hexOf(cities)},
    {path: 'assets/sota.tsv', group: 'poi', size: 4, sha256: await hexOf('new!')},
  ]}, base);
  out.v2cities = !!(await cacheFor('qth-offline-v-v2').match(base + 'assets/cities_detailed.tsv'));
  out.carriedAgain = await core.carryOver({version: 'v2', files: [
    {path: 'assets/cities_detailed.tsv', group: 'cities', size: cities.length, sha256: await hexOf(cities)},
  ]}, base);
  out.boot = [
    core.bootAction('', true, true, true), core.bootAction('', true, true, false), core.bootAction('', true, false, true),
    core.bootAction('', false, false, false), core.bootAction('', false, true, true), core.bootAction('needs https', true, true, true),
  ];
  out.match = [core.matchesEntry({size: 3, sha256: 'ab'}, 3, 'ab'), core.matchesEntry({size: 3, sha256: 'ab'}, 4, 'ab'),
    core.matchesEntry({size: 3, sha256: 'ab'}, 3, 'cd'), core.matchesEntry(undefined, 3, 'ab')];
  console.log(JSON.stringify(out));
})().catch((e) => { console.error(e); process.exit(1); });
''');
      final ProcessResult r;
      try {
        r = await Process.run('node', [script.path]);
      } on ProcessException {
        markTestSkipped('node not installed');
        return;
      }
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final o = jsonDecode('${r.stdout}'.trim()) as Map<String, dynamic>;
      expect(o['first'], 'name\tcountry\nA\tPL\n');
      expect(o['kept'], [true]);
      expect(o['second'], o['first']);
      expect(o['secondFetches'], 0, reason: 'the next start reads the kept copy');
      expect(o['stale'], 'new!', reason: 'the page still gets the newer file');
      expect(o['staleKept'], [false]);
      expect(o['staleCached'], isFalse, reason: 'never stored under the old version');
      expect(o['missingWaits'], 0, reason: 'a 404 is not kept');
      expect(o['carried'], 1, reason: 'the unchanged kept file moves to the new version (no download)');
      expect(o['v2cities'], isTrue);
      expect(o['carriedAgain'], 0);
      expect(o['boot'], ['activate', 'register', 'register', 'watch', 'activate', 'none']);
      expect(o['match'], [true, false, false, false]);
    });

    test('a waiting new version blocks downloads until reloaded; the screen hears about it once', () async {
      final b = FakeBridge(st: const OfflineStatus(active: true, groups: {OfflineGroup.poi}));
      final c = ctl(b);
      await c.refreshStatus();
      var heard = 0;
      c.updates.addListener(() => heard++);
      b.updateCb!();
      expect(heard, 1);
      expect(c.status.updateReady, isTrue);
      await c.load(); // the status call itself does not report it (yet): kept
      expect(c.status.updateReady, isTrue);
      expect(c.canStart, isFalse);
      await c.applyUpdate();
      expect(b.calls, contains('applyUpdate'));
    });

    test('remove: everything gone, status back to none', () async {
      final b = FakeBridge(st: const OfflineStatus(active: true, groups: {OfflineGroup.poi}));
      final c = ctl(b);
      await c.load();
      await c.remove();
      expect(b.calls, contains('remove'));
      expect(c.status.active, isFalse);
      expect(c.message, contains('removed'));
    });

    test('unsupported here (http, private window, localhost): nothing is called', () async {
      final b = FakeBridge(reason: 'needs https');
      final c = ctl(b);
      await c.refreshStatus();
      await c.load();
      expect(b.calls, isEmpty);
    });

    test('no manifest on the server: a message, no download button state', () async {
      final b = FakeBridge()..manifestError = StateError('no offline_manifest.json on the server (HTTP 404)');
      final c = ctl(b);
      await c.load();
      expect(c.manifest, isNull);
      expect(c.canStart, isFalse);
      expect(c.message, contains('HTTP 404'));
    });
  });

  group('bridge answers (JSON from web/qth_offline.js)', () {
    test('status / storage / sync result parse, garbage is harmless', () {
      final s = OfflineStatus.parse(
          '{"active":true,"controlled":false,"version":"v1","groups":["poi","nope"],"pending":false,"updateReady":true,"variant":"full"}');
      expect(s.active, isTrue);
      expect(s.groups, {OfflineGroup.poi});
      expect(s.updateReady, isTrue);
      expect(s.variant, 'full');
      expect(OfflineStatus.parse('{"active":true,"pending":true}').ready, isFalse);
      expect(OfflineStatus.parse('x').active, isFalse);
      expect(OfflineStorage.parse('')?.quota, isNull);
      expect(OfflineStorage.parse('{"usage":5,"quota":15}')!.free, 10);
      expect(OfflineSyncResult.parse('ok').outcome, OfflineSyncOutcome.ok);
      expect(OfflineSyncResult.parse('cancelled').outcome, OfflineSyncOutcome.cancelled);
      expect(OfflineSyncResult.parse('stale: x').message, 'x');
      expect(OfflineSyncResult.parse('error: y').outcome, OfflineSyncOutcome.error);
      expect(OfflineSyncResult.parse('weird').outcome, OfflineSyncOutcome.error);
      final m = OfflineManifestInfo.parse('{"installed":true,"manifest":${_manifest().encode()}}')!;
      expect(m.installed, isTrue);
      expect(m.manifest.files.length, 6);
    });
  });

  group('dialog and toolbar', () {
    setUpAll(initPlannerStorage);

    Future<void> pumpDialog(WidgetTester tester, OfflineController c, {bool day = true}) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: plannerTheme(day),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showOfflineDialog(context, controller: c, dayMode: day),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    testWidgets('groups with sizes, tick, download with progress, done', (tester) async {
      final b = FakeBridge(st: const OfflineStatus(variant: 'chromium'));
      final c = ctl(b);
      await pumpDialog(tester, c);
      expect(find.text('Make available offline'), findsOneWidget);
      expect(find.byKey(const ValueKey('offline_group_app')), findsOneWidget);
      expect(find.byKey(const ValueKey('offline_group_zones')), findsNothing); // not in this build
      expect(find.textContaining('34 MB'), findsOneWidget); // playgrounds
      expect(find.textContaining('always included'), findsOneWidget);
      expect(find.textContaining('free for this site: 2.0 GB'), findsOneWidget);
      expect(find.byKey(const ValueKey('offline_persist_note')), findsOneWidget);

      expect(c.selection, contains(OfflineGroup.basemap)); // on by default
      await tester.tap(find.byKey(const ValueKey('offline_group_basemap')));
      await tester.pump();
      expect(c.selection, isNot(contains(OfflineGroup.basemap)));
      await tester.tap(find.byKey(const ValueKey('offline_group_basemap')));
      await tester.pump();
      expect(c.selection, contains(OfflineGroup.basemap));
      expect(find.textContaining('Selected: 30 MB'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('offline_start')));
      await tester.pump();
      b.progress!(15 * _mb, 30 * _mb);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.byKey(const ValueKey('offline_cancel')), findsOneWidget);
      expect(find.byKey(const ValueKey('offline_close')), findsNothing);

      b.finish(const OfflineSyncResult(OfflineSyncOutcome.ok),
          after: const OfflineStatus(active: true, groups: {OfflineGroup.poi, OfflineGroup.basemap}));
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.textContaining('Ready'), findsOneWidget);
      expect(find.textContaining('kept offline'), findsNWidgets(3));
      expect(find.text('Update offline data'), findsOneWidget);
      // Nothing changed since: the button is off.
      expect(tester.widget<TextButton>(find.byKey(const ValueKey('offline_start'))).onPressed, isNull);

      await tester.tap(find.byKey(const ValueKey('offline_close')));
      await tester.pumpAndSettle();
      expect(find.text('Make available offline'), findsNothing);
    });

    testWidgets('remove asks first', (tester) async {
      final b = FakeBridge(st: const OfflineStatus(active: true, groups: {OfflineGroup.poi}));
      final c = ctl(b);
      await pumpDialog(tester, c);
      await tester.tap(find.byKey(const ValueKey('offline_remove')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep'));
      await tester.pumpAndSettle();
      expect(b.calls, isNot(contains('remove')));
      await tester.tap(find.byKey(const ValueKey('offline_remove')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('offline_remove_confirm')));
      await tester.pumpAndSettle();
      expect(b.calls, contains('remove'));
      expect(find.byKey(const ValueKey('offline_remove')), findsNothing);
    });

    testWidgets('unsupported: explains why, nothing to tick', (tester) async {
      final c = ctl(FakeBridge(reason: 'needs https'));
      await pumpDialog(tester, c, day: false);
      expect(find.textContaining('not available here: needs https'), findsOneWidget);
      expect(find.byType(CheckboxListTile), findsNothing);
      expect(find.byKey(const ValueKey('offline_start')), findsNothing);
    });

    testWidgets('planner: menu entry + "offline ready" pin; a new version → snack and toolbar reload', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      clearWaypoints();
      await GetStorage().write(PlannerController.tilesKey, PlannerTiles.basemap.name);
      await GetStorage().write(PlannerController.dayModeKey, true);
      final b = FakeBridge(st: const OfflineStatus(active: true, groups: {OfflineGroup.poi}));
      final controller = PlannerController(
          data: FakePlannerData(tables: {
        PoiCategory.sota: fakeTable([('SP/BZ-005', 'Turbacz', 49.54278, 20.11139)])
      }));
      await tester.pumpWidget(PlannerApp(
        controller: controller,
        basemapStore: fakeBasemapStore(),
        zoneService: ActivationZoneService(summits: SummitZones((_) async => null)),
        pinnedZones: PinnedZones(store: MemoryPinStore()),
        offline: b,
      ));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.byKey(const ValueKey('planner_offline_ready')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('planner_more_menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Make available offline…'));
      await tester.pumpAndSettle();
      expect(find.text('Make available offline'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('offline_close')));
      await tester.pumpAndSettle();

      b.updateCb!();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('A new version of the planner is ready.'), findsOneWidget);
      expect(find.byKey(const ValueKey('planner_offline_update')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('planner_offline_update')));
      await tester.pump();
      expect(b.calls, contains('applyUpdate'));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('planner without a bridge (phone build / tests): no menu entry, no indicator', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final controller = PlannerController(data: FakePlannerData());
      await tester.pumpWidget(PlannerApp(
        controller: controller,
        basemapStore: fakeBasemapStore(),
        zoneService: ActivationZoneService(summits: SummitZones((_) async => null)),
        pinnedZones: PinnedZones(store: MemoryPinStore()),
      ));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const ValueKey('planner_offline_ready')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('planner_more_menu')));
      await tester.pumpAndSettle();
      expect(find.text('Make available offline…'), findsNothing);
      expect(find.text('Bandplan'), findsOneWidget);
    });

    testWidgets('planner menu → Map tile cache…: the browser cache dialog (usage, cap choices)', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = FakeTileRecordStore();
      final cache = WebTileCache(openStore: () async => store, flushDelay: const Duration(hours: 1));
      await tester.runAsync(() async {
        cache.acquire();
        cache.put((source: 'tile.opentopomap.org', z: 5, x: 1, y: 1), staleAtMs: 1, bytes: Uint8List(1500000));
        await cache.idle();
        cache.release();
      });
      final controller = PlannerController(data: FakePlannerData());
      await tester.pumpWidget(PlannerApp(
        controller: controller,
        basemapStore: fakeBasemapStore(),
        zoneService: ActivationZoneService(summits: SummitZones((_) async => null)),
        pinnedZones: PinnedZones(store: MemoryPinStore()),
        tileCache: cache,
      ));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.byKey(const ValueKey('planner_more_menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Map tile cache…'));
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      expect(find.text('Online map cache'), findsOneWidget);
      expect(find.textContaining('in this browser'), findsOneWidget);
      expect(find.text('OpenTopoMap: 1.5 MB · 1 tiles'), findsOneWidget);
      expect(find.byKey(const ValueKey('tileCacheCap100')), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
    });
  });
}
