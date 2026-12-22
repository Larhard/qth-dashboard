import 'dart:async';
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
