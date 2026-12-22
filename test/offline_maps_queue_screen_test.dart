// S23: the "Downloads" list on the Offline maps screen — buttons stay enabled
// and say "Queue" while a download runs or is paused; waiting / failed rows
// with Remove / Retry; night mode pure red; small phones; no network unless
// tapped.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/screens/offline_maps_screen.dart';
import 'package:qth_dashboard/services/download_http.dart';
import 'package:qth_dashboard/services/map_download_service.dart';
import 'package:qth_dashboard/services/offline_map_service.dart';

class _NoNet implements DownloadHttp {
  int calls = 0;
  @override
  Future<DownloadResponse> get(Uri url, {int rangeStart = 0}) async {
    calls++;
    throw const SocketException('offline');
  }

  @override
  void close() {}
}

final _sha = 'ab' * 32;

MapCatalogRegion _region(String id, {int bytes = 1000}) => MapCatalogRegion(
      id: id,
      name: 'Region $id',
      bounds: const MapBounds(19, 49, 20, 50),
      minZoom: 6,
      maxZoom: 12,
      format: 'png',
      attribution: '© OSM',
      bytes: bytes,
      sha256: _sha,
      parts: [MapCatalogPart(url: 'https://x/$id.mbtiles', bytes: bytes, sha256: _sha)],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('qth_offline_queue_screen');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    await GetStorage.init();
  });

  late _NoNet net;
  late MapDownloadService dl;
  var n = 0;

  /// Persists: A paused (active), B waiting, C failed (started); the cached
  /// catalogue lists A, B, D. Then opens the screen.
  Future<void> pump(WidgetTester tester, {bool dayMode = false, Size size = const Size(420, 2400),
      bool withQueue = true}) async {
    await GetStorage().erase();
    OfflineMapService.instance.resetForTest();
    final work = Directory('${dir.path}/w${n++}')..createSync(recursive: true);
    net = _NoNet();
    dl = MapDownloadService(httpFactory: () => net, workDir: () async => work, freeBytes: (_) async => null);
    await GetStorage().write(MapDownloadService.catalogCacheKey,
        MapCatalog(regions: [_region('a'), _region('b'), _region('d')]).encode());
    if (withQueue) {
      await GetStorage().write(MapDownloadService.jobKey, dl.regionJob(_region('a')).toJson());
      await GetStorage().write(MapDownloadService.queueKey, [
        QueuedDownload(job: dl.regionJob(_region('b'))).toJson(),
        QueuedDownload(
                job: dl.regionJob(_region('c')),
                state: QueueState.failed,
                error: 'File not found on the server (HTTP 404).',
                started: true)
            .toJson(),
      ]);
    }
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: OfflineMapsScreen(dayMode: dayMode, downloads: dl)));
    await tester.pumpAndSettle();
  }

  IconButton regionButton(WidgetTester tester, String id) =>
      tester.widget<IconButton>(find.byKey(ValueKey('regionDownload_$id')));

  testWidgets('restored list: paused active, waiting and failed rows; buttons say Queue', (tester) async {
    await pump(tester);
    expect(net.calls, 0);
    expect(find.text('DOWNLOADS'), findsOneWidget);
    expect(find.textContaining('Resume to continue — 1 more waiting'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Resume'), findsOneWidget);
    final waiting = find.byKey(const ValueKey('downloadQueued_region_b'));
    expect(find.descendant(of: waiting, matching: find.textContaining('Waiting (1 in line) · 1.0 kB')), findsOneWidget);
    expect(find.descendant(of: waiting, matching: find.widgetWithText(TextButton, 'Remove')), findsOneWidget);
    expect(find.descendant(of: waiting, matching: find.text('Retry')), findsNothing);
    final failed = find.byKey(const ValueKey('downloadQueued_region_c'));
    expect(find.descendant(of: failed, matching: find.textContaining('Failed: File not found')), findsOneWidget);
    expect(find.descendant(of: failed, matching: find.widgetWithText(TextButton, 'Retry')), findsOneWidget);
    expect(find.descendant(of: failed, matching: find.widgetWithText(TextButton, 'Remove')), findsOneWidget);

    // Listed regions are off ("In the download list"); others queue.
    expect(regionButton(tester, 'a').onPressed, isNull);
    expect(regionButton(tester, 'a').tooltip, 'In the download list');
    expect(regionButton(tester, 'b').onPressed, isNull);
    expect(regionButton(tester, 'd').onPressed, isNotNull);
    expect(regionButton(tester, 'd').tooltip, 'Queue');
    expect(find.text('Queue from link…'), findsOneWidget);
  });

  testWidgets('tapping Queue adds a waiting row and says so; nothing is downloaded', (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('regionDownload_d')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('downloadQueued_region_d')), findsOneWidget);
    expect(find.textContaining('Waiting (2 in line)'), findsOneWidget);
    expect(find.textContaining('Queued: Region d (number 2 in the list)'), findsOneWidget);
    expect(regionButton(tester, 'd').onPressed, isNull);
    expect(net.calls, 0, reason: 'paused: the queue waits for Resume');
    expect(GetStorage().read<List>(MapDownloadService.queueKey), hasLength(3));
  });

  testWidgets('Remove: a waiting row goes at once; a failed row (partial data) asks first', (tester) async {
    await pump(tester);
    await tester.tap(find.descendant(
        of: find.byKey(const ValueKey('downloadQueued_region_b')), matching: find.widgetWithText(TextButton, 'Remove')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('downloadQueued_region_b')), findsNothing);

    await tester.tap(find.descendant(
        of: find.byKey(const ValueKey('downloadQueued_region_c')), matching: find.widgetWithText(TextButton, 'Remove')));
    await tester.pumpAndSettle();
    expect(find.text('Remove the download?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('downloadQueued_region_c')), findsOneWidget);
    await tester.tap(find.descendant(
        of: find.byKey(const ValueKey('downloadQueued_region_c')), matching: find.widgetWithText(TextButton, 'Remove')));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(TextButton, 'Remove').last);
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('downloadQueued_region_c')), findsNothing);
    expect(GetStorage().read(MapDownloadService.queueKey), isNull);
  });

  testWidgets('idle: no Downloads section, buttons say Download', (tester) async {
    await pump(tester, withQueue: false);
    expect(find.text('DOWNLOADS'), findsNothing);
    expect(regionButton(tester, 'd').tooltip, 'Download');
    expect(regionButton(tester, 'd').onPressed, isNotNull);
    expect(find.text('Download from link…'), findsOneWidget);
  });

  testWidgets('night mode: the Downloads list is pure red', (tester) async {
    await pump(tester);
    final boxes = find.byWidgetPredicate(
        (w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('download'));
    expect(boxes, findsNWidgets(3));
    for (final t in tester.widgetList<Text>(find.descendant(of: boxes, matching: find.byType(Text)))) {
      final c = t.style?.color;
      if (c != null) expect(((c.g * 255).round(), (c.b * 255).round()), (0, 0), reason: '"${t.data}" must be pure red');
    }
    for (final d in tester.widgetList<DecoratedBox>(find.descendant(of: boxes, matching: find.byType(DecoratedBox)))) {
      final deco = d.decoration;
      if (deco is BoxDecoration && deco.color != null) {
        final c = deco.color!;
        expect(((c.g * 255).round(), (c.b * 255).round()), (0, 0), reason: 'box background must be pure red');
      }
    }
    for (final p in tester.widgetList<LinearProgressIndicator>(
        find.descendant(of: boxes, matching: find.byType(LinearProgressIndicator)))) {
      final c = p.color!;
      expect(((c.g * 255).round(), (c.b * 255).round()), (0, 0));
    }
    final queueIcon = tester.widget<Icon>(
        find.descendant(of: find.byKey(const ValueKey('regionDownload_d')), matching: find.byType(Icon)));
    expect(queueIcon.icon, Icons.playlist_add);
    expect(((queueIcon.color!.g * 255).round(), (queueIcon.color!.b * 255).round()), (0, 0));
  });

  testWidgets('small phone (320 × 568): the list lays out without overflow', (tester) async {
    await pump(tester, size: const Size(320, 568), dayMode: true);
    await tester.scrollUntilVisible(find.byKey(const ValueKey('downloadQueued_region_c')), 200);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.descendant(
        of: find.byKey(const ValueKey('downloadQueued_region_c')), matching: find.text('Retry')), findsOneWidget);
  });
}
