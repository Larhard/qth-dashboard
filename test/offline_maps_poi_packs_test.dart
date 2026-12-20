// S12b: "POI packs" on the Offline maps screen — install, update available,
// built-in Europe superseded by a newer download, remove; network only on tap;
// night mode pure red.
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';
import 'package:qth_dashboard/screens/offline_maps_screen.dart';
import 'package:qth_dashboard/services/download_http.dart';
import 'package:qth_dashboard/services/map_download_service.dart';
import 'package:qth_dashboard/services/offline_map_service.dart';
import 'package:qth_dashboard/services/reference_service.dart';

class _Http implements DownloadHttp {
  final files = <String, Uint8List>{};
  int calls = 0;

  /// When set, every request waits for it (a download "in flight").
  Completer<void>? gate;
  @override
  Future<DownloadResponse> get(Uri url, {int rangeStart = 0}) async {
    calls++;
    if (gate != null) await gate!.future;
    final d = files[url.toString()];
    if (d == null) return DownloadResponse(statusCode: 404, body: const Stream.empty());
    return DownloadResponse(statusCode: 200, contentLength: d.length, body: Stream.value(d));
  }

  @override
  void close() {}
}

class _Registry implements PoiPackRegistry {
  final packs = <InstalledPoiPack>[];
  ({String packId, PoiDataStamp stamp})? bundled =
      (packId: 'playground-europe', stamp: (date: DateTime.utc(2026, 12, 20), version: 2026122012));
  final removed = <String>[];

  @override
  List<InstalledPoiPack> installedPacks(PoiCategory c) => [for (final p in packs) if (p.categoryId == c.id) p];
  @override
  ({String packId, PoiDataStamp stamp})? bundledPack(PoiCategory c) => c == PoiCategory.playground ? bundled : null;
  @override
  Future<void> removePack(PoiCategory c, String packId) async {
    removed.add(packId);
    packs.removeWhere((p) => p.id == packId);
    revision.value++;
  }

  @override
  final ValueNotifier<int> revision = ValueNotifier(0);
}

final _data = Uint8List.fromList('#qthrefs\t1\tplayground\t2027-03-01\t1\nn1\t\t1\t1\n'.codeUnits);
final _sha = crypto.sha256.convert(_data).toString();

MapCatalogPoiPack _pack(String id, String name, {String updated = '2026-12-20', int version = 2026122012}) =>
    MapCatalogPoiPack(
      id: id,
      category: 'playground',
      name: name,
      bounds: const MapBounds(-10, 35, 40, 71),
      format: 'tsv',
      count: 1234,
      version: version,
      attribution: '© OpenStreetMap contributors',
      updated: updated,
      bytes: _data.length,
      sha256: _sha,
      parts: [MapCatalogPart(url: 'https://x/$id.tsv', bytes: _data.length, sha256: _sha)],
    );

InstalledPoiPack _inst(String id, DateTime d, int v) =>
    InstalledPoiPack(id: id, categoryId: 'playground', date: d, count: 10, bytes: 100, version: v);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('qth_poi_pack_screen');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    await GetStorage.init();
  });

  late _Http http;
  late _Registry reg;
  late List<String> installed;
  MapDownloadService? _svc;

  MapDownloadService dl() => _svc = MapDownloadService(
        httpFactory: () => http,
        workDir: () async => Directory('${dir.path}/w')..createSync(recursive: true),
        freeBytes: (_) async => null,
        poiInstaller: (c, id, path, {sha256 = ''}) async {
          installed.add(id);
          final p = _inst(id, DateTime.utc(2027, 3, 1), 2027030112);
          reg.packs
            ..removeWhere((x) => x.id == id)
            ..add(p);
          reg.revision.value++;
          return p;
        },
      );

  Future<void> pump(WidgetTester tester, MapCatalog cat, {bool dayMode = true, bool showPoiPacks = false,
      Size size = const Size(420, 3200)}) async {
    await GetStorage().erase();
    OfflineMapService.instance.resetForTest();
    await GetStorage().write(MapDownloadService.catalogCacheKey, cat.encode());
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
        home: OfflineMapsScreen(dayMode: dayMode, downloads: dl(), packs: reg, showPoiPacks: showPoiPacks)));
    await tester.pumpAndSettle();
  }

  setUp(() {
    http = _Http();
    reg = _Registry();
    installed = [];
  });

  final cat = MapCatalog(poiPacks: [
    _pack('playground-europe', 'Playgrounds — Europe'),
    _pack('playground-north-america', 'Playgrounds — North America'),
    _pack('playground-oceania', 'Playgrounds — Oceania', updated: '2027-03-01', version: 2027030112),
  ]);

  testWidgets('lists packs with size, data date and state; no network until a tap', (tester) async {
    reg.packs.add(_inst('playground-oceania', DateTime.utc(2026, 12, 20), 2026122012));
    await pump(tester, cat);
    expect(http.calls, 0);
    expect(find.text('POI PACKS'), findsOneWidget);
    expect(find.textContaining('Built into the app (data 2026-12-20)'), findsOneWidget);
    expect(find.textContaining('1,234 places'), findsNWidgets(3));
    expect(find.textContaining('Not installed'), findsOneWidget);
    expect(find.textContaining('Update available (2027-03-01)'), findsOneWidget);
    expect(find.byKey(const ValueKey('poiPackDownload_playground-north-america')), findsOneWidget);
    expect(find.byKey(const ValueKey('poiPackUpdate_playground-oceania')), findsOneWidget);
    expect(find.byKey(const ValueKey('poiPackRemove_playground-oceania')), findsOneWidget);
    expect(find.byKey(const ValueKey('poiPackDownload_playground-europe')), findsNothing,
        reason: 'built in: nothing to download');
    expect(find.byKey(const ValueKey('poiPackRemove_playground-europe')), findsNothing);
  });

  testWidgets('S14: with the built-in world, regional packs are "included" — no Download; the world entry updates',
      (tester) async {
    reg.bundled = (packId: 'playground-world', stamp: (date: DateTime.utc(2026, 12, 20), version: 2026122012));
    await pump(
        tester,
        MapCatalog(poiPacks: [
          _pack('playground-world', 'Playgrounds — World', updated: '2027-03-01', version: 2027030112),
          ...cat.poiPacks,
        ]));
    expect(http.calls, 0);
    expect(find.textContaining('Included in the worldwide data'), findsNWidgets(3));
    for (final id in ['playground-europe', 'playground-north-america', 'playground-oceania']) {
      expect(find.byKey(ValueKey('poiPackDownload_$id')), findsNothing, reason: id);
      expect(find.byKey(ValueKey('poiPackUpdate_$id')), findsNothing, reason: id);
    }
    expect(find.textContaining('Update available (2027-03-01)'), findsOneWidget);
    expect(find.byKey(const ValueKey('poiPackUpdate_playground-world')), findsOneWidget);
  });

  testWidgets('Download installs through the pipeline; the row turns "Installed"', (tester) async {
    http.files['https://x/playground-north-america.tsv'] = _data;
    await pump(tester, cat);
    // Real file I/O + a hashing isolate: tap in the real-async zone so the
    // pipeline runs on real time, and wait for the installer — no polling.
    final done = Completer<void>();
    void onStatus() {
      final phase = _svc!.status.value.phase;
      if (phase == DownloadPhase.done || phase == DownloadPhase.failed) {
        if (!done.isCompleted) done.complete();
      }
    }

    _svc!.status.addListener(onStatus);
    addTearDown(() => _svc!.status.removeListener(onStatus));
    await tester.tap(find.byKey(const ValueKey('poiPackDownload_playground-north-america')));
    // Real file I/O + a hashing isolate run on real time, their callbacks in
    // the test's fake zone: alternate a real-time wait (ended at once by the
    // job finishing) with a frame, until the job is done — no fixed delay.
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!done.isCompleted && DateTime.now().isBefore(deadline)) {
      await tester.runAsync(() => Future.any([done.future, Future<void>.delayed(const Duration(milliseconds: 5))]));
      await tester.pump();
    }
    expect(done.isCompleted, isTrue, reason: 'the download job finished');
    await tester.pumpAndSettle();
    expect(installed, ['playground-north-america']);
    expect(find.textContaining('POI pack installed'), findsOneWidget);
    expect(find.textContaining('Installed (data 2027-03-01)'), findsOneWidget);
  });

  testWidgets('a newer Europe download supersedes the built-in table; removing it asks first', (tester) async {
    final newer = MapCatalog(poiPacks: [
      _pack('playground-europe', 'Playgrounds — Europe', updated: '2027-03-01', version: 2027030112),
    ]);
    reg.packs.add(_inst('playground-europe', DateTime.utc(2027, 3, 1), 2027030112));
    await pump(tester, newer);
    expect(find.textContaining('replaces the built-in data'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('poiPackRemove_playground-europe')));
    await tester.pumpAndSettle();
    expect(find.textContaining('The data built into the app is used again.'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(reg.removed, isEmpty);
    await tester.tap(find.byKey(const ValueKey('poiPackRemove_playground-europe')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(reg.removed, ['playground-europe']);
    expect(find.textContaining('Update available (2027-03-01)'), findsOneWidget,
        reason: 'back on the built-in (older) data');
  });

  testWidgets('installed packs the catalogue does not list can be removed', (tester) async {
    reg.packs.add(_inst('playground-custom', DateTime.utc(2026, 1, 1), 0));
    await pump(tester, const MapCatalog());
    expect(find.text('playground-custom'), findsOneWidget);
    expect(find.byKey(const ValueKey('poiPackRemove_playground-custom')), findsOneWidget);
  });

  testWidgets('night mode: the POI pack rows are pure red', (tester) async {
    reg.packs.add(_inst('playground-oceania', DateTime.utc(2026, 12, 20), 2026122012));
    await pump(tester, cat, dayMode: false);
    final rows = find.byWidgetPredicate((w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('poiPack'));
    expect(rows, findsWidgets);
    for (final t in tester.widgetList<Text>(find.descendant(of: rows, matching: find.byType(Text)))) {
      final c = t.style?.color;
      if (c != null) expect(((c.g * 255).round(), (c.b * 255).round()), (0, 0), reason: '"${t.data}" must be pure red');
    }
    for (final i in tester.widgetList<Icon>(find.descendant(of: rows, matching: find.byType(Icon)))) {
      final c = i.color!;
      expect(((c.g * 255).round(), (c.b * 255).round()), (0, 0), reason: 'icon ${i.icon} must be pure red');
    }
  });

  testWidgets('S13: Remove is disabled while that pack\'s own update downloads', (tester) async {
    reg.packs
      ..add(_inst('playground-oceania', DateTime.utc(2026, 12, 20), 2026122012))
      ..add(_inst('playground-north-america', DateTime.utc(2026, 12, 20), 2026122012));
    http.files['https://x/playground-oceania.tsv'] = _data;
    http.gate = Completer<void>();
    await pump(tester, cat);
    IconButton btn(String key) => tester.widget<IconButton>(find.byKey(ValueKey(key)));
    expect(btn('poiPackRemove_playground-oceania').onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey('poiPackUpdate_playground-oceania')));
    for (var i = 0; i < 20 && !_svc!.status.value.active; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(_svc!.status.value.active, isTrue, reason: 'the update job is in flight');
    await tester.pump();
    expect(btn('poiPackRemove_playground-oceania').onPressed, isNull, reason: 'its own job runs');
    expect(btn('poiPackRemove_playground-north-america').onPressed, isNotNull, reason: 'other packs stay removable');
    // Let the job finish; Remove comes back.
    final done = Completer<void>();
    void onStatus() {
      if (!_svc!.status.value.active && !done.isCompleted) done.complete();
    }

    _svc!.status.addListener(onStatus);
    addTearDown(() => _svc!.status.removeListener(onStatus));
    http.gate!.complete();
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!done.isCompleted && DateTime.now().isBefore(deadline)) {
      await tester.runAsync(() => Future.any([done.future, Future<void>.delayed(const Duration(milliseconds: 5))]));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(installed, ['playground-oceania']);
    expect(btn('poiPackRemove_playground-oceania').onPressed, isNotNull);
  });

  testWidgets('S13: showPoiPacks opens scrolled to the POI packs section', (tester) async {
    final many = MapCatalog(
      regions: [
        for (var i = 0; i < 30; i++)
          MapCatalogRegion(
            id: 'r$i',
            name: 'Region $i',
            bounds: const MapBounds(0, 0, 1, 1),
            minZoom: 0,
            maxZoom: 10,
            format: 'png',
            attribution: 'x',
            bytes: 1000,
            sha256: _sha,
            parts: [MapCatalogPart(url: 'https://x/r.mbtiles', bytes: 1000, sha256: _sha)],
          ),
      ],
      poiPacks: cat.poiPacks,
    );
    await pump(tester, many, showPoiPacks: true, size: const Size(420, 800));
    final header = find.text('POI PACKS');
    expect(header, findsOneWidget);
    final y = tester.getTopLeft(header).dy;
    expect(y, inInclusiveRange(0, 800), reason: 'the section header is on screen');
  });
}
