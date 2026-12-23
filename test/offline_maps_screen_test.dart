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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('qth_offline_screen');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    await GetStorage.init();
  });

  test('install snackbar: a region update says the old version was removed and the space freed', () {
    const m = OfflineMapInfo(fileName: 'f', name: 'Poland', format: 'png', sizeBytes: 1, attribution: 'a');
    expect(installedMapMessage(m, null), 'Offline map installed: Poland');
    expect(installedMapMessage(m, 350000000), 'Offline map installed: Poland. Old version removed (350 MB freed)');
  });

  testWidgets('no network until a tap; offline catalogue error is friendly; aerial plan shown', (tester) async {
    await GetStorage().erase();
    OfflineMapService.instance.resetForTest();
    final net = _NoNet();
    final dl = MapDownloadService(httpFactory: () => net, workDir: () async => dir);
    await tester.binding.setSurfaceSize(const Size(420, 2400));
    await tester.pumpWidget(MaterialApp(
      home: OfflineMapsScreen(
        dayMode: false,
        downloads: dl,
        viewBounds: const MapBounds(19.94, 49.27, 19.98, 49.30), // Zakopane
      ),
    ));
    await tester.pumpAndSettle();
    expect(net.calls, 0);
    expect(find.text('No offline map installed'), findsOneWidget);
    expect(find.textContaining('tiles · about'), findsOneWidget);

    // Night mode: the "Max zoom" dropdown arrow is drawn pure red, not Flutter's default white.
    final arrow = find.descendant(of: find.byType(DropdownButton<int>), matching: find.byIcon(Icons.arrow_drop_down));
    expect(arrow, findsOneWidget);
    final c = IconTheme.of(tester.element(arrow)).color!;
    expect(((c.r * 255).round() > 0, (c.g * 255).round(), (c.b * 255).round()), (true, 0, 0),
        reason: 'dropdown arrow must be pure red at night, got $c');

    await tester.tap(find.text('Load catalogue'));
    await tester.pumpAndSettle();
    expect(net.calls, 1);
    expect(find.textContaining('No connection'), findsOneWidget);
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('T10: a persisted paused job is restored as Paused; Cancel deletes its files', (tester) async {
    await GetStorage().erase();
    OfflineMapService.instance.resetForTest();
    final work = Directory('${dir.path}/work_t10')..createSync(recursive: true);
    final job = DownloadJob(
      kind: JobKind.region,
      key: 'region_t10',
      name: 'Tatry',
      parts: [const MapCatalogPart(url: 'https://x/m', bytes: 1000, sha256: '')],
      sha256: '',
      bytes: 1000,
      attribution: '',
    );
    await GetStorage().write(MapDownloadService.jobKey, job.toJson());
    final part = File('${work.path}/region_t10.part0')..writeAsBytesSync(List.filled(300, 7));
    final net = _NoNet();
    final dl = MapDownloadService(httpFactory: () => net, workDir: () async => work);

    await tester.binding.setSurfaceSize(const Size(420, 2400));
    await tester.pumpWidget(MaterialApp(home: OfflineMapsScreen(dayMode: false, downloads: dl)));
    await tester.pumpAndSettle();
    expect(find.text('Tatry'), findsOneWidget);
    expect(find.textContaining('Paused'), findsOneWidget);
    expect(find.text('Resume'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    // The dialog's buttons say what they do (no "Cancel" vs "Cancel").
    expect(find.widgetWithText(TextButton, 'Keep downloading'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Stop and delete'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(TextButton, 'Stop and delete'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(part.existsSync(), isFalse);
    expect(GetStorage().read(MapDownloadService.jobKey), isNull);
    expect(find.text('Tatry'), findsNothing);
    expect(net.calls, 0);
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('C5: Cancel is disabled while the file is checked / installed', (tester) async {
    await GetStorage().erase();
    OfflineMapService.instance.resetForTest();
    final dl = MapDownloadService(httpFactory: _NoNet.new, workDir: () async => dir);
    await tester.binding.setSurfaceSize(const Size(420, 2400));
    await tester.pumpWidget(MaterialApp(home: OfflineMapsScreen(dayMode: false, downloads: dl)));
    await tester.pumpAndSettle();
    final job = DownloadJob(
        kind: JobKind.link, key: 'link_c5', name: 'Linked', parts: const [], sha256: '', bytes: 0, attribution: '');
    for (final phase in [DownloadPhase.verifying, DownloadPhase.installing]) {
      dl.status.value = DownloadStatus(job: job, phase: phase);
      await tester.pump();
      final b = tester.widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'));
      expect(b.onPressed, isNull, reason: '$phase');
    }
    dl.status.value = DownloadStatus(job: job, phase: DownloadPhase.paused);
    await tester.pump();
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Cancel')).onPressed, isNotNull);
    await tester.binding.setSurfaceSize(null);
  });
}
