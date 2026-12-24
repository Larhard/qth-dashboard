// The map / Nearby tables stay a short while after the screen closes, and go
// at once in the background or on memory pressure.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/services/city_service.dart';
import 'package:qth_dashboard/services/poi_service.dart';
import 'package:qth_dashboard/services/reference_service.dart';
import 'package:qth_dashboard/services/screen_data_keep.dart';

import 'planner_test_support.dart';

const tsv = '#qthref\tsota\t2026-01-01\t1\nSP/BZ-001\tBabia Gora\t49.57\t19.53\t1725\t10\n';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final keep = ScreenDataKeep.instance;
  final rs = ReferenceService.instance;
  const sota = PoiCategory.sota;

  setUpAll(() async {
    await initPlannerStorage();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMessageHandler('flutter/assets',
        (msg) async {
      final key = Uri.decodeFull(utf8.decode(msg!.buffer.asUint8List(msg.offsetInBytes, msg.lengthInBytes)));
      final body = switch (key) {
        'assets/refs/manifest.json' => '{"categories":{"sota":{"date":"2026-01-01","count":1}}}',
        'assets/refs/sota.tsv' => tsv,
        _ => null,
      };
      return body == null ? null : ByteData.sublistView(Uint8List.fromList(utf8.encode(body)));
    });
    await rs.init();
    CityService.instance.startLazy(); // city lists count as data, none is read
    PoiService.instance.init(); // dashboard: large cities, so SOTA is "extra"
    expect(PoiService.instance.current, isNot(sota));
  });

  // Opens a "screen", loads a table under it and closes it again.
  Future<void> visit(WidgetTester tester) async {
    keep.opened();
    await tester.runAsync(() => rs.load(sota));
    expect(rs.isLoaded(sota), isTrue);
    keep
      ..releaseLater()
      ..closed();
  }

  testWidgets('kept for screenTablesKeep, then freed', (tester) async {
    await visit(tester);
    await tester.pump(PoiTuning.screenTablesKeep - const Duration(seconds: 1));
    expect(rs.isLoaded(sota), isTrue);
    await tester.pump(const Duration(seconds: 2));
    expect(rs.isLoaded(sota), isFalse);
  });

  testWidgets('reopened in time: not freed under the open screen; the delay starts over', (tester) async {
    await visit(tester);
    await tester.pump(const Duration(seconds: 30));
    keep.opened();
    await tester.pump(PoiTuning.screenTablesKeep * 2);
    keep.releaseNow(); // e.g. app paused with the screen open
    expect(rs.isLoaded(sota), isTrue);
    keep
      ..releaseLater()
      ..closed();
    await tester.pump(PoiTuning.screenTablesKeep - const Duration(seconds: 1));
    expect(rs.isLoaded(sota), isTrue);
    await tester.pump(const Duration(seconds: 2));
    expect(rs.isLoaded(sota), isFalse);
  });

  testWidgets('app paused: freed at once', (tester) async {
    await visit(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(rs.isLoaded(sota), isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(rs.isLoaded(sota), isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('memory pressure: freed at once', (tester) async {
    await visit(tester);
    tester.binding.handleMemoryPressure();
    expect(rs.isLoaded(sota), isFalse);
  });

  testWidgets('nothing extra loaded: no timer is started', (tester) async {
    keep.opened();
    keep
      ..releaseLater()
      ..closed();
    // A pending timer at the end of a widget test fails it.
  });
}
