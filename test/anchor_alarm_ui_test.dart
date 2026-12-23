import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/screens/waypoints_screen.dart';
import 'package:qth_dashboard/services/anchor_service.dart';
import 'package:qth_dashboard/services/live_position.dart';
import 'package:qth_dashboard/services/waypoint_service.dart';
import 'package:qth_dashboard/theme/material_theme.dart';
import 'package:qth_dashboard/widgets/anchor_alarm_overlay.dart';
import 'package:qth_dashboard/widgets/anchor_card.dart';
import 'package:qth_dashboard/utils/units.dart';

// Anchor alarm UI (emulator findings): the app-wide alarm overlay above pushed
// routes, hold-to-mute, the real alarm reasons, "muted and outside" styling,
// the anchor sheet's Change radius vs Re-drop (live position at the moment of
// the drop), the test tone refusal, and GPS-on-lock kept from the first drop.

Position _pos(double lat, double lon, {DateTime? at}) => Position(
      latitude: lat,
      longitude: lon,
      timestamp: at ?? DateTime.now(),
      accuracy: 5,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

class _FakeGeo extends GeolocatorPlatform {
  Position? next; // null = the one-shot fix fails
  int calls = 0;
  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) async {
    calls++;
    final p = next;
    if (p == null) throw TimeoutException('no fix');
    return p;
  }
}

Future<void> _loadRoboto() async {
  var dir = File(Platform.resolvedExecutable).parent;
  Directory? fonts;
  for (var i = 0; i < 4 && fonts == null; i++) {
    final d = Directory('${dir.path}/material_fonts');
    if (d.existsSync()) fonts = d;
    dir = dir.parent;
  }
  final root = Platform.environment['FLUTTER_ROOT'];
  fonts ??= root == null ? null : Directory('$root/bin/cache/artifacts/material_fonts');
  if (fonts == null || !fonts.existsSync()) fail('Roboto not found next to ${Platform.resolvedExecutable}');
  final loader = FontLoader('Roboto');
  for (final f in ['regular', 'medium', 'bold', 'black']) {
    final bytes = File('${fonts.path}/roboto-$f.ttf').readAsBytesSync();
    loader.addFont(Future.value(ByteData.view(bytes.buffer)));
  }
  await loader.load();
}

Map<String, Object> _snap({
  int level = 0,
  double dist = 10,
  int gpsLoss = 0,
  int batt = 80,
  int drag = 0,
  int gps = 0,
  int battLvl = 0,
  bool mutedDrag = false,
  bool mutedGps = false,
  bool mutedBatt = false,
}) =>
    {
      'active': true,
      'level': level,
      'distanceM': dist,
      'bearingDeg': 90.0,
      'gpsLossSeconds': gpsLoss,
      'muted': mutedDrag || mutedGps || mutedBatt,
      'hasFix': true,
      'batteryPct': batt,
      'charging': false,
      'dragLevel': drag,
      'gpsLevel': gps,
      'battLevel': battLvl,
      'mutedDrag': mutedDrag,
      'mutedGps': mutedGps,
      'mutedBatt': mutedBatt,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final tmp = Directory.systemTemp.createTempSync('qth_anchor_ui_test');
  messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  final svc = AnchorService.instance;
  final calls = <String>[];
  Map<String, Object>? nativeSnapshot; // what getAnchorSnapshot answers
  var testAllowed = true;

  void mockAnchor() => messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/anchor_alarm'), (c) async {
        calls.add(c.method);
        switch (c.method) {
          case 'getAnchorSnapshot':
            return nativeSnapshot;
          case 'startTestAlarm':
            return testAllowed;
          case 'notificationStatus':
            return {'notifications': true, 'fullScreen': true, 'canRequest': false};
        }
        return null;
      });

  setUpAll(() async {
    await _loadRoboto();
    await GetStorage.init();
    WaypointService.instance.load();
  });

  setUp(() {
    svc.debugReset();
    calls.clear();
    nativeSnapshot = null;
    testAllowed = true;
    LivePosition.notifier.value = null;
    mockAnchor();
  });

  tearDown(svc.debugReset);

  /// The app shell: the global host above the Navigator, as in main.dart.
  Future<NavigatorState> pumpApp(WidgetTester t, {bool day = true}) async {
    t.view.physicalSize = const Size(360, 760);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final navKey = GlobalKey<NavigatorState>();
    await t.pumpWidget(MaterialApp(
      navigatorKey: navKey,
      theme: paletteTheme(Palette.of(day)),
      builder: (c, child) => AnchorAlarmHost(dayMode: day, child: child!),
      home: const Scaffold(body: Center(child: Text('Waiting for GPS…'))),
    ));
    return navKey.currentState!;
  }

  group('global overlay', () {
    testWidgets('shows above the waiting screen and above a pushed route', (t) async {
      final nav = await pumpApp(t);
      svc.debugSetActive();
      await t.pump();
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsNothing);

      svc.applySnapshot(_snap(level: 2, drag: 2, dist: 63));
      await t.pump();
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsOneWidget);
      expect(find.text('Waiting for GPS…'), findsOneWidget); // underneath

      // A pushed page (e.g. Waypoints) with a button: the overlay stays on top
      // and swallows taps.
      var tapped = 0;
      nav.push(MaterialPageRoute(
          builder: (_) => Scaffold(body: Center(child: ElevatedButton(onPressed: () => tapped++, child: const Text('page'))))));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsOneWidget);
      await t.tap(find.text('page'), warnIfMissed: false);
      expect(tapped, 0);

      svc.applySnapshot(_snap()); // safe again (e.g. lifted elsewhere)
      await t.pump();
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsNothing);
      await t.tap(find.text('page'));
      expect(tapped, 1);
    });

    testWidgets('hold 3 s mutes through the native authority; a short press does not', (t) async {
      await pumpApp(t);
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 2, drag: 2, dist: 70));
      await t.pump();

      final hold = find.byKey(const ValueKey('anchorMuteHold'));
      var g = await t.startGesture(t.getCenter(hold));
      await t.pump();
      await t.pump(const Duration(seconds: 2));
      await g.up();
      await t.pump(const Duration(seconds: 2));
      expect(calls, isNot(contains('muteAnchor')));
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsOneWidget);

      nativeSnapshot = _snap(level: 0, drag: 2, dist: 70, mutedDrag: true);
      g = await t.startGesture(t.getCenter(hold));
      await t.pump(); // the hold animation starts on this frame
      await t.pump(const Duration(milliseconds: 3100));
      await t.pump();
      await g.up();
      await t.pump();
      expect(calls, contains('muteAnchor'));
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsNothing);
      expect(svc.isMuted, isTrue);
    });

    testWidgets('reasons: battery and GPS alarms say so (not "outside radius")', (t) async {
      await pumpApp(t);
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 2, battLvl: 2, batt: 5, dist: 1));
      await t.pump();
      expect(find.text('Battery low: 5 %'), findsOneWidget);
      expect(find.textContaining('radius'), findsNothing);

      svc.applySnapshot(_snap(level: 2, gps: 2, gpsLoss: 190, dist: 2));
      await t.pump();
      expect(find.text('GPS lost 190 s'), findsOneWidget);
      expect(find.textContaining('radius'), findsNothing);

      svc.applySnapshot(_snap(level: 2, drag: 2, dist: 63, battLvl: 1, batt: 15, mutedBatt: true));
      await t.pump();
      expect(find.text('Dragging 63 m (radius 50 m)'), findsOneWidget);
      expect(find.text('Muted: Battery low: 15 %'), findsOneWidget);

      // Latched with the cause gone: still explains itself.
      svc.applySnapshot(_snap(level: 2));
      await t.pump();
      expect(find.text('Alarm latched — the cause has cleared'), findsOneWidget);
    });

    testWidgets('a battery warning shows a banner with its reason and hold-to-mute', (t) async {
      await pumpApp(t, day: false);
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 1, battLvl: 1, batt: 18));
      await t.pump();
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsNothing);
      expect(find.byKey(const ValueKey('anchorWarningBanner')), findsOneWidget);
      expect(find.text('Battery low: 18 %'), findsOneWidget);
      expect(find.byKey(const ValueKey('anchorMuteHold')), findsOneWidget);
      // Night: pure red only.
      final title = t.widget<Text>(find.text('ANCHOR WARNING'));
      expect(title.style!.color!.g, 0);
      expect(title.style!.color!.b, 0);
    });
  });

  group('anchor card', () {
    Future<void> pumpCard(WidgetTester t, bool day) async {
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(width: 360, child: AnchorCard(dayMode: day, portrait: true, heading: 0)),
        ),
      ));
    }

    for (final day in [true, false]) {
      testWidgets('muted and outside is not safe-coloured (${day ? 'day' : 'night'})', (t) async {
        svc.debugSetActive();
        svc.applySnapshot(_snap(level: 0, drag: 2, dist: 300, mutedDrag: true));
        await pumpCard(t, day);
        final status = t.widget<Text>(find.byKey(const ValueKey('anchorCardStatus')));
        expect(status.data, 'MUTED — OUTSIDE RADIUS');
        expect(status.style!.color, Palette.of(day).emergency);
        expect(find.text('RIDING'), findsNothing);
      });
    }

    testWidgets('status shows the real cause; notifications-off warning', (t) async {
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 1, battLvl: 1, batt: 18));
      await pumpCard(t, true);
      expect(find.text('BATTERY 18%'), findsOneWidget);

      messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/anchor_alarm'), (c) async {
        if (c.method == 'notificationStatus') return {'notifications': false, 'fullScreen': true, 'canRequest': true};
        return null;
      });
      await svc.checkNotifications();
      svc.applySnapshot(_snap());
      await pumpCard(t, true);
      expect(find.text('RIDING'), findsOneWidget);
      expect(find.byKey(const ValueKey('anchorCardNotifOff')), findsOneWidget);
    });
  });

  group('anchor sheet', () {
    late _FakeGeo geo;
    final drops = <List<double>>[];

    setUp(() {
      geo = _FakeGeo();
      GeolocatorPlatform.instance = geo;
      drops.clear();
    });

    Future<void> openSheet(WidgetTester t, {Position? opened}) async {
      t.view.physicalSize = const Size(360, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: paletteTheme(Palette.of(true)),
        home: WaypointsScreen(
          currentPosition: opened,
          speedUnit: SpeedUnit.metric,
          coordFormat: CoordFormat.degDec,
          locatorType: LocatorType.maidenhead,
          timeUtc: true,
          dayMode: true,
          onAnchorDrop: (lat, lon, r, wf) => drops.add([lat, lon, r, wf]),
        ),
      ));
      await t.pumpAndSettle();
      await t.longPress(find.byKey(const ValueKey('wpAnchor')));
      await t.pumpAndSettle();
    }

    testWidgets('Drop uses the live position at the moment of the drop', (t) async {
      // Opened at A; the boat has since moved to B (fresh live fix).
      await openSheet(t, opened: _pos(50.0, 19.0, at: DateTime.now().subtract(const Duration(minutes: 2))));
      LivePosition.notifier.value = _pos(50.002, 19.0);
      await t.tap(find.byKey(const ValueKey('anchorDrop')));
      await t.pumpAndSettle();
      expect(drops, [
        [50.002, 19.0, 50.0, 0.8]
      ]);
      expect(geo.calls, 0);
    });

    testWidgets('a stale fix asks for a fresh one; none → refused', (t) async {
      final old = DateTime.now().subtract(const Duration(seconds: 30));
      await openSheet(t, opened: _pos(50.0, 19.0, at: old));
      geo.next = _pos(50.003, 19.001);
      await t.tap(find.byKey(const ValueKey('anchorDrop')));
      await t.pumpAndSettle();
      expect(geo.calls, 1);
      expect(drops.single.sublist(0, 2), [50.003, 19.001]);

      drops.clear();
      geo.next = null;
      await t.longPress(find.byKey(const ValueKey('wpAnchor')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('anchorDrop')));
      await t.pumpAndSettle();
      expect(drops, isEmpty);
      expect(find.textContaining('No fresh GPS fix'), findsOneWidget);
    });

    testWidgets('active: Change radius keeps the anchor; Re-drop needs a hold and moves it', (t) async {
      svc.debugSetActive(lat: 50.0, lon: 19.0, radiusM: 50, warningFraction: 0.8);
      LivePosition.notifier.value = _pos(50.004, 19.0);
      await openSheet(t);
      expect(find.byKey(const ValueKey('anchorDrop')), findsNothing);

      await t.tap(find.byKey(const ValueKey('anchorChangeRadius')));
      await t.pumpAndSettle();
      expect(drops.single.sublist(0, 2), [50.0, 19.0]);

      drops.clear();
      await t.longPress(find.byKey(const ValueKey('wpAnchor')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('anchorRedrop')));
      await t.pump();
      expect(drops, isEmpty); // a tap only explains
      await t.longPress(find.byKey(const ValueKey('anchorRedrop')));
      await t.pumpAndSettle();
      expect(drops.single.sublist(0, 2), [50.004, 19.0]);
    });

    testWidgets('an active anchor can be changed without any fix', (t) async {
      svc.debugSetActive(lat: 50.0, lon: 19.0);
      await openSheet(t);
      expect(find.byKey(const ValueKey('anchorChangeRadius')), findsOneWidget);
    });

    testWidgets('test tone: refused while ringing; closing the sheet only stops the test', (t) async {
      svc.debugSetActive(lat: 50.0, lon: 19.0);
      testAllowed = false;
      await openSheet(t);
      await t.tap(find.byKey(const ValueKey('anchorTest')));
      await t.pump();
      expect(calls, contains('startTestAlarm'));
      expect(find.text('Test alarm (quiet)'), findsOneWidget); // not "Stop test"
      expect(find.textContaining('Test unavailable'), findsOneWidget);

      testAllowed = true;
      await t.tap(find.byKey(const ValueKey('anchorTest')));
      await t.pump();
      expect(find.text('Stop test'), findsOneWidget);
      // Dismiss the sheet: only stopTestAlarm is sent (never a toggle).
      await t.tapAt(const Offset(180, 20));
      await t.pumpAndSettle();
      expect(calls.where((m) => m == 'stopTestAlarm'), hasLength(1));
      expect(calls, isNot(contains('testAlarm')));
    });
  });

  group('AnchorService', () {
    test('GPS-on-lock before the FIRST drop is kept across changes and re-drops', () {
      svc.dropAnchor(lat: 50, lon: 19, radiusM: 50, warningFraction: 0.8, prevGpsOnLock: false);
      svc.dropAnchor(lat: 50, lon: 19, radiusM: 80, warningFraction: 0.8, prevGpsOnLock: true);
      svc.dropAnchor(lat: 50.01, lon: 19, radiusM: 80, warningFraction: 0.8, prevGpsOnLock: true);
      expect(svc.prevGpsOnLock, isFalse);
      svc.liftAnchor();
      svc.dropAnchor(lat: 50, lon: 19, radiusM: 50, warningFraction: 0.8, prevGpsOnLock: true);
      expect(svc.prevGpsOnLock, isTrue);
      svc.liftAnchor();
    });

    test('reasons list only the ringing causes; muted ones separately', () {
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 2, drag: 2, dist: 80, gps: 1, gpsLoss: 70, battLvl: 1, batt: 19, mutedBatt: true));
      expect(svc.reasons(), ['Dragging 80 m (radius 50 m)', 'GPS lost 70 s']);
      expect(svc.reasons(muted: true), ['Battery low: 19 %']);
      expect(svc.causeNames(muted: true), ['BATTERY']);
    });
  });
}
