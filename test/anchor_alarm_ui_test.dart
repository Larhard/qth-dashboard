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

Position _pos(double lat, double lon, {DateTime? at, double acc = 5}) => Position(
      latitude: lat,
      longitude: lon,
      timestamp: at ?? DateTime.now(),
      accuracy: acc,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

class _FakeGeo extends GeolocatorPlatform {
  Position? next; // null = the one-shot fix fails
  Completer<Position>? pending; // set: the one-shot fix waits for this
  int calls = 0;
  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) async {
    calls++;
    final w = pending;
    if (w != null) return w.future;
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
  int posAge = 0,
  bool posStale = false,
  bool soundOk = true,
  bool watchFailed = false,
  bool hasFix = true,
  int pos = 0,
  bool mutedPos = false,
  double posAcc = 0,
  bool testing = false,
}) =>
    {
      'active': true,
      'level': level,
      'distanceM': dist,
      'bearingDeg': 90.0,
      'gpsLossSeconds': gpsLoss,
      'muted': mutedDrag || mutedGps || mutedBatt || mutedPos,
      'hasFix': hasFix,
      'positionAgeS': posAge,
      'positionStale': posStale,
      'soundOk': soundOk,
      'watchFailed': watchFailed,
      'batteryPct': batt,
      'charging': false,
      'dragLevel': drag,
      'gpsLevel': gps,
      'battLevel': battLvl,
      'mutedDrag': mutedDrag,
      'mutedGps': mutedGps,
      'mutedBatt': mutedBatt,
      'posLevel': pos,
      'mutedPos': mutedPos,
      'posAccuracyM': posAcc,
      'testing': testing,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final tmp = Directory.systemTemp.createTempSync('qth_anchor_ui_test');
  messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  final svc = AnchorService.instance;
  final calls = <String>[];
  Map<String, Object>? nativeSnapshot; // what getAnchorSnapshot answers
  Map<String, Object>? afterMute; // becomes the snapshot once muteAnchor arrives
  Object? muteArgs;
  Object? forwardArgs;
  Object? startArgs;
  Map<String, Object?>? health; // what getGpsHealth answers
  var startOk = true;
  var testAllowed = true;

  void mockAnchor() => messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/anchor_alarm'), (c) async {
        calls.add(c.method);
        switch (c.method) {
          case 'getAnchorSnapshot':
            return nativeSnapshot;
          case 'muteAnchor':
            muteArgs = c.arguments;
            if (afterMute != null) nativeSnapshot = afterMute;
            return null;
          case 'forwardPosition':
            forwardArgs = c.arguments;
            return null;
          case 'startAnchorService':
            startArgs = c.arguments;
            return startOk;
          case 'getGpsHealth':
            return health;
          case 'stopAnchorService':
            return null;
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
    afterMute = null;
    muteArgs = null;
    forwardArgs = null;
    startArgs = null;
    health = null;
    GetStorage().remove('anchor_use_network');
    startOk = true;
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

    testWidgets('hold 3 s on the ALARM lifts the anchor (acknowledged); a short press does not', (t) async {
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
      expect(calls, isNot(contains('stopAnchorService')));
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsOneWidget);

      // The host polls natively every second: keep answering the alarm until
      // the mute arrives.
      nativeSnapshot = _snap(level: 2, drag: 2, dist: 70);
      afterMute = _snap(level: 0, drag: 2, dist: 70, mutedDrag: true);
      g = await t.startGesture(t.getCenter(hold));
      await t.pump(); // the hold animation starts on this frame
      await t.pump(const Duration(milliseconds: 3100));
      await t.pump();
      await g.up();
      await t.pump();
      // User decision 2026-12-26: a full alarm acknowledged = the anchor
      // lifted (re-drop to re-arm) — never a mute that could ring again.
      expect(calls, contains('stopAnchorService'));
      expect(calls, isNot(contains('muteAnchor')));
      expect(svc.isActive, isFalse);
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsNothing);
    });

    testWidgets('hold 3 s on a WARNING mutes only what was shown (the anchor stays)', (t) async {
      await pumpApp(t);
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 1, drag: 1, dist: 45));
      nativeSnapshot = _snap(level: 1, drag: 1, dist: 45);
      afterMute = _snap(level: 0, drag: 1, dist: 45, mutedDrag: true);
      await t.pump();
      final g = await t.startGesture(t.getCenter(find.byKey(const ValueKey('anchorMuteHold'))));
      await t.pump();
      await t.pump(const Duration(milliseconds: 3100));
      await t.pump();
      await g.up();
      await t.pump();
      expect(calls, contains('muteAnchor'));
      expect(calls, isNot(contains('stopAnchorService')));
      expect(muteArgs, {'levels': [1, 0, 0, 0], 'state': 1});
      expect(svc.isActive, isTrue);
    });

    testWidgets('"Remove animations" on: a short press still does not mute; the hold is 3 real seconds', (t) async {
      // Field report 2026-12-26: the alarm was dismissed at once. With
      // animations disabled Flutter ran the 3 s hold at 5 % (~150 ms).
      t.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await pumpApp(t);
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 2, drag: 2, dist: 70));
      await t.pump();
      nativeSnapshot = _snap(level: 2, drag: 2, dist: 70);
      afterMute = _snap(level: 0, drag: 2, dist: 70, mutedDrag: true);

      final hold = find.byKey(const ValueKey('anchorMuteHold'));
      var g = await t.startGesture(t.getCenter(hold));
      for (var i = 0; i < 30; i++) {
        await t.pump(const Duration(milliseconds: 16)); // ~0.5 s of frames
      }
      await g.up();
      for (var i = 0; i < 60; i++) {
        await t.pump(const Duration(milliseconds: 16)); // the sweep runs back
      }
      expect(calls, isNot(contains('stopAnchorService')), reason: 'half a second is not an acknowledgement');
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsOneWidget);

      g = await t.startGesture(t.getCenter(hold));
      for (var i = 0; i < 100; i++) {
        await t.pump(const Duration(milliseconds: 16)); // 1.6 s
      }
      expect(calls, isNot(contains('stopAnchorService')), reason: 'still holding, not 3 s yet');
      for (var i = 0; i < 100; i++) {
        await t.pump(const Duration(milliseconds: 16)); // 3.2 s in all
      }
      await g.up();
      await t.pump();
      expect(calls, contains('stopAnchorService'));
    });

    testWidgets('a hold restarts when the shown causes change under the finger', (t) async {
      await pumpApp(t);
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 1, battLvl: 1, batt: 18));
      nativeSnapshot = _snap(level: 1, battLvl: 1, batt: 18);
      await t.pump();
      final g = await t.startGesture(t.getCenter(find.byKey(const ValueKey('anchorMuteHold'))));
      await t.pump();
      await t.pump(const Duration(seconds: 2));
      // A drag alarm appears during the hold.
      nativeSnapshot = _snap(level: 2, drag: 2, dist: 80, battLvl: 1, batt: 18);
      await t.pump(const Duration(milliseconds: 1100)); // host poll picks it up
      await t.pump(const Duration(milliseconds: 1200));
      expect(calls, isNot(contains('muteAnchor')));        // 3 s total, but restarted
      expect(calls, isNot(contains('stopAnchorService'))); // a warning hold never lifts
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsOneWidget);
      await g.up();
      await t.pump();
    });

    testWidgets('the host polls the native snapshot itself (no dashboard needed)', (t) async {
      await pumpApp(t);
      svc.debugSetActive();
      await t.pump();
      final before = calls.where((m) => m == 'getAnchorSnapshot').length;
      nativeSnapshot = _snap(level: 2, gps: 2, gpsLoss: 185);
      await t.pump(const Duration(seconds: 1));
      await t.pump();
      expect(calls.where((m) => m == 'getAnchorSnapshot').length, greaterThan(before));
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsOneWidget);
      expect(find.text('GPS lost 185 s'), findsOneWidget);

      // Lifted: the poll stops (one periodic timer only while anchored).
      svc.liftAnchor();
      await t.pump();
      final n = calls.where((m) => m == 'getAnchorSnapshot').length;
      await t.pump(const Duration(seconds: 3));
      expect(calls.where((m) => m == 'getAnchorSnapshot').length, n);

      // Paused app: no polling either.
      svc.debugSetActive();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      final m = calls.where((c) => c == 'getAnchorSnapshot').length;
      await t.pump(const Duration(seconds: 3));
      expect(calls.where((c) => c == 'getAnchorSnapshot').length, m);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump(const Duration(seconds: 1));
      expect(calls.where((c) => c == 'getAnchorSnapshot').length, greaterThan(m));
    });

    testWidgets('a siren that could not start says so on the alarm screen', (t) async {
      await pumpApp(t);
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 2, drag: 2, dist: 70, soundOk: false));
      await t.pump();
      expect(find.byKey(const ValueKey('anchorSirenFailed')), findsOneWidget);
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

    testWidgets('the alarm screen says the hold lifts the anchor and how to re-arm', (t) async {
      await pumpApp(t);
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 2, drag: 2, dist: 70));
      await t.pump();
      expect(find.text('HOLD 3s TO LIFT ANCHOR'), findsOneWidget);
      expect(find.textContaining('drop the anchor again (Menu → Anchor) to re-arm'), findsOneWidget);
      expect(find.textContaining('Waypoints'), findsNothing);
    });

    testWidgets('the warning banner insets the app: a bottom button stays tappable', (t) async {
      final nav = await pumpApp(t);
      var tapped = 0;
      nav.push(MaterialPageRoute(
          builder: (_) => Scaffold(
              body: Align(
                  alignment: Alignment.bottomCenter,
                  child: ElevatedButton(onPressed: () => tapped++, child: const Text('bottom'))))));
      await t.pumpAndSettle();
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 1, drag: 1, dist: 45));
      nativeSnapshot = _snap(level: 1, drag: 1, dist: 45);
      await t.pump();
      final banner = find.byKey(const ValueKey('anchorWarningBanner'));
      expect(banner, findsOneWidget);
      expect(t.getRect(find.text('bottom')).bottom, lessThanOrEqualTo(t.getRect(banner).top));
      await t.tap(find.text('bottom'));
      expect(tapped, 1);
      expect(nav.canPop(), isTrue, reason: 'the routes survive the banner appearing');
      svc.applySnapshot(_snap());
      nativeSnapshot = _snap();
      await t.pump();
      expect(banner, findsNothing);
      expect(nav.canPop(), isTrue, reason: '…and disappearing');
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

    testWidgets('a stale position is not shown as a confident distance (no sound)', (t) async {
      svc.debugSetActive();
      svc.applySnapshot(_snap(dist: 12, posAge: 75, posStale: true));
      await pumpCard(t, true);
      expect(find.text('position 75 s old'), findsOneWidget);
      expect(find.text('12 m'), findsNothing);
      svc.applySnapshot(_snap(dist: 12, posAge: 1));
      await pumpCard(t, true);
      expect(find.text('12 m'), findsOneWidget);
      svc.applySnapshot(_snap(hasFix: false));
      await pumpCard(t, true);
      expect(find.text('no position yet'), findsOneWidget);
    });

    testWidgets('the watch not running is shown, never hidden', (t) async {
      svc.debugSetActive();
      svc.applySnapshot(_snap(watchFailed: true));
      await pumpCard(t, true);
      expect(find.byKey(const ValueKey('anchorCardWatchFailed')), findsOneWidget);

      svc.applySnapshot(_snap());
      startOk = false;                 // the start call itself is refused
      expect(await svc.startWatch(), isFalse);
      await pumpCard(t, true);
      expect(find.byKey(const ValueKey('anchorCardWatchFailed')), findsOneWidget);
      startOk = true;
      expect(await svc.startWatch(), isTrue);
      await pumpCard(t, true);
      expect(find.byKey(const ValueKey('anchorCardWatchFailed')), findsNothing);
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

    testWidgets('GPS health: setting warnings, Wi-Fi/cell switch, diagnostics with the log', (t) async {
      health = {
        'warnings': ['Battery Saver is on and turns GPS off when the screen is off — x'],
        'status': <String>[],
        'log': ['12-26 18:00:01  GPS silent 12 s — no satellite fix (2 of 9 used) — sky blocked?'],
        'device': 'Acme Phone, Android 15',
      };
      await openSheet(t, opened: _pos(50.0, 19.0));
      expect(find.textContaining('Battery Saver is on'), findsOneWidget);

      final sw = find.byKey(const ValueKey('anchorUseNetwork'));
      await t.ensureVisible(sw);
      expect(t.widget<SwitchListTile>(sw).value, isTrue);
      await t.tap(sw);
      await t.pumpAndSettle();
      expect(svc.useNetworkPositions, isFalse);
      expect(t.widget<SwitchListTile>(sw).value, isFalse);

      final diag = find.byKey(const ValueKey('anchorGpsDiagnostics'));
      await t.ensureVisible(diag);
      await t.tap(diag);
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('anchorGpsDiagnosticsDialog')), findsOneWidget);
      expect(find.textContaining('Acme Phone, Android 15'), findsOneWidget);
      expect(find.textContaining('sky blocked?'), findsOneWidget);
    });

    testWidgets('no native side: no warnings and no diagnostics button', (t) async {
      await openSheet(t, opened: _pos(50.0, 19.0));
      expect(find.byKey(const ValueKey('anchorGpsDiagnostics')), findsNothing);
      expect(find.byKey(const ValueKey('anchorUseNetwork')), findsOneWidget);
    });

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

    testWidgets('Lift needs a deliberate hold', (t) async {
      var lifts = 0;
      svc.debugSetActive(lat: 50.0, lon: 19.0);
      t.view.physicalSize = const Size(360, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: paletteTheme(Palette.of(true)),
        home: WaypointsScreen(
          currentPosition: null,
          speedUnit: SpeedUnit.metric,
          coordFormat: CoordFormat.degDec,
          locatorType: LocatorType.maidenhead,
          timeUtc: true,
          dayMode: true,
          onAnchorLift: () => lifts++,
        ),
      ));
      await t.pumpAndSettle();
      await t.longPress(find.byKey(const ValueKey('wpAnchor')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('anchorLift')));
      await t.pump();
      expect(lifts, 0); // a tap only explains
      expect(find.textContaining('Hold to lift'), findsOneWidget);
      await t.longPress(find.byKey(const ValueKey('anchorLift')));
      await t.pumpAndSettle();
      expect(lifts, 1);
    });

    testWidgets('an uncertain fix asks before dropping; the snack shows the accuracy', (t) async {
      // 50 m radius → limit min(25, 25) = 25 m; the fix is ±40 m.
      LivePosition.notifier.value = _pos(50.0, 19.0, acc: 40);
      await openSheet(t);
      await t.tap(find.byKey(const ValueKey('anchorDrop')));
      await t.pumpAndSettle();
      expect(find.text('Position uncertain (±40 m) — drop anyway?'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('anchorUncertainWait')));
      await t.pumpAndSettle();
      expect(drops, isEmpty);

      await t.longPress(find.byKey(const ValueKey('wpAnchor')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('anchorDrop')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('anchorUncertainDrop')));
      await t.pumpAndSettle();
      expect(drops, hasLength(1));
      expect(find.textContaining('(±40 m)'), findsOneWidget);

      // A good fix drops at once, no question.
      drops.clear();
      LivePosition.notifier.value = _pos(50.0, 19.0, acc: 6);
      await t.longPress(find.byKey(const ValueKey('wpAnchor')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('anchorDrop')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('anchorUncertainDialog')), findsNothing);
      expect(drops, hasLength(1));
    });

    testWidgets('leaving Waypoints while the fresh fix is pending still drops', (t) async {
      t.view.physicalSize = const Size(360, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final navKey = GlobalKey<NavigatorState>();
      await t.pumpWidget(MaterialApp(
        navigatorKey: navKey,
        theme: paletteTheme(Palette.of(true)),
        home: const Scaffold(body: Center(child: Text('dashboard'))),
      ));
      navKey.currentState!.push(MaterialPageRoute(
        builder: (_) => WaypointsScreen(
          currentPosition: _pos(50.0, 19.0, at: DateTime.now().subtract(const Duration(minutes: 1))),
          speedUnit: SpeedUnit.metric,
          coordFormat: CoordFormat.degDec,
          locatorType: LocatorType.maidenhead,
          timeUtc: true,
          dayMode: true,
          onAnchorDrop: (lat, lon, r, wf) => drops.add([lat, lon, r, wf]),
        ),
      ));
      await t.pumpAndSettle();
      geo.pending = Completer<Position>();
      await t.longPress(find.byKey(const ValueKey('wpAnchor')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('anchorDrop')));
      await t.pump();
      expect(geo.calls, 1);
      navKey.currentState!.pop(); // the user leaves Waypoints
      await t.pumpAndSettle();
      expect(find.text('dashboard'), findsOneWidget);
      geo.pending!.complete(_pos(50.01, 19.0));
      await t.pumpAndSettle();
      expect(drops.single.sublist(0, 2), [50.01, 19.0]);
      expect(find.textContaining('Anchor dropped at current position'), findsOneWidget);
    });

    testWidgets('a lift during a pending re-drop is not undone by the late fix', (t) async {
      svc.debugSetActive(lat: 50.0, lon: 19.0);
      await openSheet(t, opened: _pos(50.0, 19.0, at: DateTime.now().subtract(const Duration(minutes: 1))));
      geo.pending = Completer<Position>();
      await t.longPress(find.byKey(const ValueKey('anchorRedrop')));
      await t.pump();
      expect(geo.calls, 1);
      svc.liftAnchor(); // lifted elsewhere while the fix is pending
      geo.pending!.complete(_pos(50.02, 19.0));
      await t.pumpAndSettle();
      expect(drops, isEmpty);
      expect(find.textContaining('Re-drop cancelled'), findsOneWidget);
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

  group('anchor sheet during a WARNING (banner never covers the actions)', () {
    // 360×800 dp and 1600×720 px @ 320 dpi (800×360 dp), portrait + landscape,
    // text scale 1.0 / 1.3, day + night.
    final screens = <(String, Size, double)>[
      ('360x800dp', const Size(360, 800), 1),
      ('1600x720px@320dpi', const Size(720, 1600), 2),
    ];
    for (final (name, px, dpr) in screens) {
      for (final landscape in [false, true]) {
        for (final scale in [1.0, 1.3]) {
          for (final day in [true, false]) {
            testWidgets('$name ${landscape ? 'landscape' : 'portrait'} ×$scale ${day ? 'day' : 'night'}', (t) async {
              t.view.physicalSize = landscape ? px.flipped : px;
              t.view.devicePixelRatio = dpr;
              t.view.padding = FakeViewPadding(top: 24 * dpr, bottom: 16 * dpr);
              t.platformDispatcher.textScaleFactorTestValue = scale;
              addTearDown(t.view.reset);
              addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
              svc.debugSetActive(lat: 50.0, lon: 19.0, radiusM: 60);
              svc.applySnapshot(_snap(level: 1, drag: 1, dist: 58));
              nativeSnapshot = _snap(level: 1, drag: 1, dist: 58);
              await t.pumpWidget(MaterialApp(
                theme: paletteTheme(Palette.of(day)),
                builder: (c, child) => AnchorAlarmHost(dayMode: day, child: child!),
                home: WaypointsScreen(
                  currentPosition: null,
                  speedUnit: SpeedUnit.metric,
                  coordFormat: CoordFormat.degDec,
                  locatorType: LocatorType.maidenhead,
                  timeUtc: true,
                  dayMode: day,
                ),
              ));
              await t.pumpAndSettle();
              await t.longPress(find.byKey(const ValueKey('wpAnchor')));
              await t.pumpAndSettle();
              final banner = find.byKey(const ValueKey('anchorWarningBanner'));
              expect(banner, findsOneWidget);
              expect(find.text('Near the limit: 58 m of 60 m'), findsOneWidget);
              for (final k in ['anchorChangeRadius', 'anchorLift', 'anchorRedrop', 'anchorTest']) {
                final f = find.byKey(ValueKey(k));
                await t.ensureVisible(f);
                await t.pumpAndSettle();
                expect(t.getRect(f).bottom, lessThanOrEqualTo(t.getRect(banner).top + 0.01), reason: k);
                expect(f.hitTestable(), findsOneWidget, reason: k);
              }
              expect(t.takeException(), isNull);
            });
          }
        }
      }
    }
  });

  group('anchor sheet: messages, icon and test label', () {
    Future<void> openSheet(WidgetTester t, {void Function()? onLift}) async {
      t.view.physicalSize = const Size(360, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: paletteTheme(Palette.of(true)),
        home: WaypointsScreen(
          currentPosition: null,
          speedUnit: SpeedUnit.metric,
          coordFormat: CoordFormat.degDec,
          locatorType: LocatorType.maidenhead,
          timeUtc: true,
          dayMode: true,
          onAnchorLift: onLift,
        ),
      ));
      await t.pumpAndSettle();
      await t.longPress(find.byKey(const ValueKey('wpAnchor')));
      await t.pumpAndSettle();
    }

    testWidgets('hints and test messages show IN the sheet (not behind it)', (t) async {
      svc.debugSetActive(lat: 50.0, lon: 19.0);
      await openSheet(t);
      final inSheet = find.descendant(of: find.byType(BottomSheet), matching: find.byKey(const ValueKey('anchorSheetMsg')));
      await t.tap(find.byKey(const ValueKey('anchorLift')));
      await t.pump();
      expect(inSheet, findsOneWidget);
      expect(find.text('Hold to lift the anchor — this switches the anchor watch off.'), findsOneWidget);
      expect(inSheet.hitTestable(), findsOneWidget, reason: 'visible on top, not under the sheet');
      expect(find.byType(SnackBar), findsNothing);

      await t.tap(find.byKey(const ValueKey('anchorRedrop')));
      await t.pump();
      expect(find.text('Hold to re-drop the anchor here.'), findsOneWidget);

      await t.tap(find.byKey(const ValueKey('anchorTest')));
      await t.pump();
      expect(find.text('Testing alarm at 10 % volume — tap again to stop.'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('anchorTest')));
      await t.pump();
      expect(find.text('Test stopped.'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('the anchor icon is no longer "active" right after a lift', (t) async {
      svc.debugSetActive(lat: 50.0, lon: 19.0);
      await openSheet(t, onLift: svc.liftAnchor);
      Color iconColor() => t.widget<Icon>(find.byKey(const ValueKey('wpAnchorIcon'))).color!;
      final pal = Palette.of(true);
      expect(iconColor(), pal.port);
      await t.longPress(find.byKey(const ValueKey('anchorLift')));
      await t.pumpAndSettle();
      expect(svc.isActive, isFalse);
      expect(iconColor(), pal.textDim);
      expect(iconColor(), isNot(pal.port));
    });

    testWidgets('"Stop test" follows the native state: a warning that replaced the test clears it', (t) async {
      svc.debugSetActive(lat: 50.0, lon: 19.0);
      await openSheet(t);
      await t.tap(find.byKey(const ValueKey('anchorTest')));
      await t.pump();
      expect(find.text('Stop test'), findsOneWidget);
      // The 1 Hz snapshot: a real warning now plays instead of the test tone.
      svc.applySnapshot(_snap(level: 1, drag: 1, dist: 45, testing: false));
      await t.pump();
      expect(find.text('Stop test'), findsNothing);
      expect(find.text('Test alarm (quiet)'), findsOneWidget);
      // Closing the sheet sends no stop (nothing of ours is playing).
      calls.clear();
      await t.tapAt(const Offset(180, 20));
      await t.pumpAndSettle();
      expect(calls, isNot(contains('stopTestAlarm')));
    });
  });

  group('AnchorService', () {
    test('POSITION cause: reason, name and the shown levels', () {
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 1, pos: 1, posAcc: 140));
      expect(svc.reasons(), ["Can't measure drift — position too inaccurate (±140 m)"]);
      expect(svc.causeNames(), ['POSITION']);
      expect(svc.shownLevels, [0, 0, 0, 1]);
      svc.applySnapshot(_snap(pos: 1, posAcc: 140, mutedPos: true));
      expect(svc.reasons(), isEmpty);
      expect(svc.causeNames(muted: true), ['POSITION']);
      expect(AnchorCard.statusLabel(svc), 'MUTED — INACCURATE ±140 m');
    });

    testWidgets('test tone without an anchor: one native re-read after the auto-stop', (t) async {
      await svc.startTest();
      expect(svc.testing, isTrue);
      nativeSnapshot = {'active': false, 'testing': false};
      final before = calls.where((m) => m == 'getAnchorSnapshot').length;
      await t.pump(AnchorService.testAutoStop);
      expect(svc.testing, isTrue);
      await t.pump(const Duration(seconds: 2));
      expect(svc.testing, isFalse);
      expect(calls.where((m) => m == 'getAnchorSnapshot').length, before + 1);
      await t.pump(const Duration(minutes: 5));
      expect(calls.where((m) => m == 'getAnchorSnapshot').length, before + 1, reason: 'no polling');
    });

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

    test('fix freshness: no .abs() — a future timestamp only within the skew', () {
      final now = DateTime(2026, 1, 1, 12);
      expect(AnchorService.isFreshFix(now.subtract(const Duration(seconds: 9)), now), isTrue);
      expect(AnchorService.isFreshFix(now.subtract(const Duration(seconds: 11)), now), isFalse);
      expect(AnchorService.isFreshFix(now.add(const Duration(seconds: 1)), now), isTrue);
      expect(AnchorService.isFreshFix(now.add(const Duration(seconds: 3)), now), isFalse);
      expect(AnchorService.isFreshFix(now.add(const Duration(seconds: 9)), now), isFalse);
    });

    test('drop accuracy limit is min(radius / 2, 25 m)', () {
      expect(AnchorService.dropAccuracyLimitM(10), 5);
      expect(AnchorService.dropAccuracyLimitM(50), 25);
      expect(AnchorService.dropAccuracyLimitM(400), 25);
    });

    test('forwarded fixes carry their age (native: distance only, never liveness)', () async {
      svc.debugSetActive();
      final ts = DateTime.now().subtract(const Duration(seconds: 3));
      svc.forwardPosition(50, 19, 12, timestamp: ts);
      await Future<void>.delayed(Duration.zero);
      final m = forwardArgs as Map;
      expect(m['lat'], 50);
      expect(m['acc'], 12);
      expect(m['ageMs'] as int, inInclusiveRange(3000, 4000));
      expect(m.containsKey('provider'), isFalse); // unknown: never counts as GPS
    });

    test('generation changes on drop and lift', () {
      final g0 = svc.generation;
      svc.dropAnchor(lat: 50, lon: 19, radiusM: 50, warningFraction: 0.8, prevGpsOnLock: false);
      expect(svc.generation, g0 + 1);
      svc.liftAnchor();
      expect(svc.generation, g0 + 2);
    });

    test('reasons list only the ringing causes; muted ones separately', () {
      svc.debugSetActive();
      svc.applySnapshot(_snap(level: 2, drag: 2, dist: 80, gps: 1, gpsLoss: 70, battLvl: 1, batt: 19, mutedBatt: true));
      expect(svc.reasons(), ['Dragging 80 m (radius 50 m)', 'GPS lost 70 s']);
      expect(svc.reasons(muted: true), ['Battery low: 19 %']);
      expect(svc.causeNames(muted: true), ['BATTERY']);
    });

    test('the native GPS diagnosis follows the GPS-loss reason', () {
      svc.debugSetActive();
      svc.applySnapshot({
        ..._snap(level: 1, gps: 1, gpsLoss: 75),
        'gpsHint': 'Battery Saver turns GPS off with the screen off',
      });
      expect(svc.gpsHint, 'Battery Saver turns GPS off with the screen off');
      expect(svc.reasons(), ['GPS lost 75 s — Battery Saver turns GPS off with the screen off']);
      svc.applySnapshot(_snap(level: 1, gps: 1, gpsLoss: 80)); // older native: no hint
      expect(svc.reasons(), ['GPS lost 80 s']);
    });

    test('Wi-Fi / cell positions: on by default, sent with every start, re-sent on change',
        () async {
      expect(svc.useNetworkPositions, isTrue);
      svc.dropAnchor(lat: 50, lon: 19, radiusM: 50, warningFraction: 0.8, prevGpsOnLock: false);
      await svc.startWatch();
      expect((startArgs as Map)['useNetwork'], isTrue);
      startArgs = null;
      await svc.setUseNetworkPositions(false);
      expect(svc.useNetworkPositions, isFalse);
      expect((startArgs as Map)['useNetwork'], isFalse); // the running watch got it
    });
  });
}
