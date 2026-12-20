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

    await tester.tap(find.text('Load catalogue'));
    await tester.pumpAndSettle();
    expect(net.calls, 1);
    expect(find.textContaining('No connection'), findsOneWidget);
    await tester.binding.setSurfaceSize(null);
  });
}
