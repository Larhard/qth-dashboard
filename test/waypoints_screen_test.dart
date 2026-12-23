import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/screens/waypoints_screen.dart';
import 'package:qth_dashboard/services/live_position.dart';
import 'package:qth_dashboard/services/waypoint_service.dart';
import 'package:qth_dashboard/theme/material_theme.dart';
import 'package:qth_dashboard/utils/coordinate_utils.dart' show formatLatF, formatLonF;
import 'package:qth_dashboard/utils/gpx_utils.dart';
import 'package:qth_dashboard/utils/units.dart';

import 'night_pixel_support.dart';

// B2 UX fixes on the Waypoints ("Menu") screen: undo / MOB confirm on
// multi-delete, Navigation stopped + UNDO, "Use current position", the
// elapsed-text ticker, layout at 360 dp × 1.3 and night pure red.

Position _pos(double lat, double lon) => Position(
      latitude: lat,
      longitude: lon,
      timestamp: DateTime(2026),
      accuracy: 5,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

/// Real Roboto (as in dashboard_glance_test) so text widths — what decides
/// overflow — match the phone.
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_wpscreen_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  setUpAll(() async {
    await _loadRoboto();
    await GetStorage.init();
    WaypointService.instance.load();
  });

  final ws = WaypointService.instance;

  void clearAll() {
    ws.clearEmergency();
    ws.deactivate();
    for (final w in ws.waypoints.toList()) {
      ws.remove(w.id);
    }
    ws.clearImportHighlights();
    LivePosition.notifier.value = null;
  }

  /// Regular points (distinct ids), [age] old.
  void seed(List<String> names, {Duration age = Duration.zero}) {
    // Waypoint ids are millisecond timestamps: keep them apart from the
    // previous test's / a MOB's (real clock).
    sleep(const Duration(milliseconds: 20));
    final t = DateTime.now().subtract(age);
    ws.importWaypoints([
      for (var i = 0; i < names.length; i++) GpxWaypoint(name: names[i], lat: 50 + i * 0.01, lon: 19, time: t),
    ]);
    ws.clearImportHighlights();
    sleep(const Duration(milliseconds: 20));
  }

  setUp(clearAll);

  /// Opens the screen on top of a dummy dashboard (so it can pop).
  Future<void> open(WidgetTester t,
      {bool day = true, double scale = 1.0, Size size = const Size(360, 800), Position? pos}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: paletteTheme(Palette.of(day)),
      builder: (c, child) =>
          MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
      home: Builder(
        builder: (c) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => Navigator.push(
                  c,
                  MaterialPageRoute(
                      builder: (_) => WaypointsScreen(
                            currentPosition: pos,
                            speedUnit: SpeedUnit.metric,
                            coordFormat: CoordFormat.degDec,
                            locatorType: LocatorType.maidenhead,
                            timeUtc: true,
                            dayMode: day,
                          ))),
              child: const Text('dash'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('dash'));
    await t.pumpAndSettle();
  }

  Future<void> selectMode(WidgetTester t) async {
    await t.tap(find.byTooltip('Select waypoints'));
    await t.pumpAndSettle();
  }

  // Pixel level (night_pixel_support.dart): the waypoints menu at night — the
  // list with a MOB, an active nav target and imported points, select mode and
  // the add sheet — every pixel pure red, no large kN0-level area.
  testWidgets('night pixels: list, select mode, add sheet — pure red, no glare', (t) async {
    await loadNightTestFonts();
    seed(['Alpha', 'Bravo', 'Charlie']);
    ws.setActive(ws.waypoints.first.id);
    ws.addEmergency(50.2, 19.1);
    await open(t, day: false);
    await expectNightSafe(t, 'waypoints menu');
    await selectMode(t);
    await t.tap(find.byTooltip('Select all (MOB points only by ticking them)'));
    await t.pump();
    await expectNightSafe(t, 'waypoints: select mode, all selected');
    await t.tap(find.byTooltip('Exit selection mode'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Add waypoint'));
    await t.pumpAndSettle();
    await expectNightSafe(t, 'waypoints: add sheet');
  });

  group('multi-select delete', () {
    testWidgets('8 s UNDO restores; without it the points are deleted', (t) async {
      seed(['Alpha', 'Bravo']);
      await open(t);
      await selectMode(t);
      await t.tap(find.byTooltip('Select all (MOB points only by ticking them)'));
      await t.pump();
      expect(find.text('2 selected'), findsOneWidget);
      await t.tap(find.byTooltip('Delete selected'));
      await t.pumpAndSettle();
      expect(find.text('Alpha'), findsNothing);
      expect(find.text('Deleted 2 waypoints.'), findsOneWidget);
      expect(ws.waypoints.length, 2, reason: 'not deleted while UNDO is offered');

      await t.tap(find.text('UNDO'));
      await t.pumpAndSettle();
      expect(find.text('Alpha'), findsOneWidget);
      expect(find.text('Bravo'), findsOneWidget);
      expect(ws.waypoints.length, 2);

      await selectMode(t);
      await t.tap(find.text('Alpha'));
      await t.pump();
      await t.tap(find.byTooltip('Delete selected'));
      await t.pumpAndSettle(); // snackbar fully shown: its 8 s start now
      await t.pump(const Duration(seconds: 9)); // times out
      await t.pumpAndSettle();
      expect(find.text('UNDO'), findsNothing);
      expect(ws.waypoints.map((w) => w.name), ['Bravo']);
    });

    testWidgets('leaving the screen makes a pending delete final', (t) async {
      seed(['Alpha', 'Bravo']);
      await open(t);
      await selectMode(t);
      await t.tap(find.text('Bravo'));
      await t.pump();
      await t.tap(find.byTooltip('Delete selected'));
      await t.pump();
      expect(ws.waypoints.length, 2);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(ws.waypoints.map((w) => w.name), ['Alpha']);
      expect(find.text('UNDO'), findsNothing, reason: 'the UNDO bar goes with the screen');
    });

    testWidgets('"Select all" skips the MOB; deleting a ticked MOB asks first', (t) async {
      seed(['Alpha']);
      final mob = ws.addEmergency(54, 18);
      await open(t);
      await selectMode(t);
      await t.tap(find.byTooltip('Select all (MOB points only by ticking them)'));
      await t.pump();
      expect(find.text('1 selected'), findsOneWidget, reason: 'MOB not in "all"');

      await t.tap(find.text(mob.name)); // explicit tick
      await t.pump();
      expect(find.text('2 selected'), findsOneWidget);
      await t.tap(find.byTooltip('Delete selected'));
      await t.pumpAndSettle();
      expect(find.text('Delete the active MOB?'), findsOneWidget);

      await t.tap(find.byKey(const ValueKey('wpDeleteMobCancel')));
      await t.pumpAndSettle();
      expect(find.text('2 selected'), findsOneWidget, reason: 'Keep changes nothing');
      expect(ws.emergencyId, mob.id);

      await t.tap(find.byTooltip('Delete selected'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('wpDeleteMobConfirm')));
      await t.pumpAndSettle();
      expect(find.text(mob.name), findsNothing);
      expect(ws.emergencyId, mob.id, reason: 'still undoable');
      await t.tap(find.text('UNDO'));
      await t.pumpAndSettle();
      expect(find.text(mob.name), findsOneWidget);
      expect(ws.emergencyId, mob.id);
    });

    testWidgets('deleting only regular points does not ask', (t) async {
      seed(['Alpha']);
      await open(t);
      await selectMode(t);
      await t.tap(find.text('Alpha'));
      await t.pump();
      await t.tap(find.byTooltip('Delete selected'));
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Deleted 1 waypoint.'), findsOneWidget);
    });
  });

  testWidgets('tapping the active waypoint stops navigation with UNDO', (t) async {
    seed(['Alpha']);
    final id = ws.waypoints.single.id;
    ws.setActive(id);
    await open(t);
    await t.tap(find.text('Alpha'));
    await t.pumpAndSettle();
    expect(find.text('dash'), findsOneWidget, reason: 'back on the dashboard');
    expect(ws.activeId, isNull);
    expect(find.text('Navigation stopped.'), findsOneWidget);
    await t.tap(find.text('UNDO'));
    await t.pumpAndSettle();
    expect(ws.activeId, id);
  });

  group('add sheet', () {
    testWidgets('"Use current position" fills the last known fix', (t) async {
      LivePosition.notifier.value = _pos(49.12345, 20.54321);
      await open(t);
      await t.tap(find.byTooltip('Add waypoint'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('wpUseCurrentPosition')));
      await t.pump();
      expect(find.text(formatLatF(49.12345, CoordFormat.degDec)), findsOneWidget);
      expect(find.text(formatLonF(20.54321, CoordFormat.degDec)), findsOneWidget);
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      expect(ws.waypoints.single.lat, closeTo(49.12345, 1e-4));
    });

    testWidgets('falls back to the fix the screen opened with; off without one', (t) async {
      await open(t, pos: _pos(10, 20));
      await t.tap(find.byTooltip('Add waypoint'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('wpUseCurrentPosition')));
      await t.pump();
      expect(find.text(formatLatF(10, CoordFormat.degDec)), findsOneWidget);
    });

    testWidgets('no fix at all: the button is disabled and says why', (t) async {
      await open(t);
      expect(find.textContaining('Tap MOB'), findsNothing, reason: 'empty state no longer recommends MOB');
      await t.tap(find.byTooltip('Add waypoint'));
      await t.pumpAndSettle();
      final b = t.widget<TextButton>(find.byKey(const ValueKey('wpUseCurrentPosition')));
      expect(b.onPressed, isNull);
      expect(find.text('Use current position (no GPS fix yet)'), findsOneWidget);
    });
  });

  group('elapsed ticker', () {
    dynamic state(WidgetTester t) => t.state(find.byType(WaypointsScreen));

    testWidgets('1 s only while a point is under an hour old, else 1 min, none when empty', (t) async {
      await open(t);
      expect(state(t).tickPeriod, isNull, reason: 'empty list: no timer');
      await t.pageBack();
      await t.pumpAndSettle();

      seed(['Old'], age: const Duration(hours: 3));
      await open(t);
      expect(state(t).tickPeriod, const Duration(minutes: 1));
      await t.pageBack();
      await t.pumpAndSettle();

      seed(['Fresh']);
      await open(t);
      expect(state(t).tickPeriod, const Duration(seconds: 1));

      // Paused app: no timer; resumed: back.
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      expect(state(t).tickPeriod, isNull);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(state(t).tickPeriod, const Duration(seconds: 1));
      await t.pageBack();
      await t.pumpAndSettle();
    });

    testWidgets('a tick rebuilds the elapsed text, not the list rows', (t) async {
      seed(['Fresh']);
      await open(t);
      // (DateTime.now() is the real clock in widget tests, so the text itself
      // is not compared; the period and the rebuild scope are.)
      expect(find.textContaining(RegExp(r'^\d+s$')), findsOneWidget);
      final tile = t.widget<ListTile>(find.byType(ListTile));
      await t.pump(const Duration(seconds: 2));
      expect(identical(t.widget<ListTile>(find.byType(ListTile)), tile), isTrue,
          reason: 'the ListTile was not rebuilt');
      await t.pageBack();
      await t.pumpAndSettle();
    });
  });

  group('layout and colours', () {
    for (final scale in [1.0, 1.3]) {
      for (final day in [true, false]) {
        testWidgets('360 dp, scale $scale, ${day ? 'day' : 'night'}: no overflow, menu buttons ≥48 dp',
            (t) async {
          seed(['A waypoint with a fairly long name to wrap', 'Bravo', 'Charlie']);
          ws.addEmergency(54.1, 18.2);
          await open(t, day: day, scale: scale, pos: _pos(50, 19));
          expect(t.takeException(), isNull);
          expect(find.text('Menu'), findsOneWidget);
          expect(find.text('WAYPOINTS'), findsOneWidget);
          for (final k in ['menuMap', 'menuNearby', 'menuBandplan']) {
            final s = t.getSize(find.byKey(ValueKey(k)));
            expect(s.height, greaterThanOrEqualTo(48), reason: k);
          }
          final anchor = t.getSize(find.byKey(const ValueKey('wpAnchor')));
          expect(anchor.width, greaterThanOrEqualTo(48));
          for (final e in find.byType(ReorderableDragStartListener).evaluate()) {
            expect(t.getSize(find.byWidget(e.widget)).height, greaterThanOrEqualTo(48));
          }
          // Select mode too (checkboxes in the rows).
          await selectMode(t);
          expect(t.takeException(), isNull);
          await t.tap(find.text('Bravo'));
          await t.pump();
          expect(t.takeException(), isNull);

          if (!day) {
            final leaks = <String>[];
            for (final e in find.byType(RichText).evaluate()) {
              final rt = e.widget as RichText;
              rt.text.visitChildren((s) {
                final c = s.style?.color;
                if (c != null && (c.g != 0 || c.b != 0)) leaks.add('${s.toPlainText()} $c');
                return true;
              });
            }
            expect(leaks, isEmpty);
          }
        });
      }
    }

    testWidgets('add sheet at 360 dp × 1.3: symbol buttons ≥48 dp, no overflow', (t) async {
      t.view.physicalSize = const Size(360, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        builder: (c, child) =>
            MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: const TextScaler.linear(1.3)), child: child!),
        home: const WaypointsScreen(
          currentPosition: null,
          speedUnit: SpeedUnit.metric,
          coordFormat: CoordFormat.degMinSec,
          locatorType: LocatorType.maidenhead,
          timeUtc: true,
          dayMode: false,
        ),
      ));
      await t.tap(find.byTooltip('Add waypoint'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      final deg = t.getSize(find.widgetWithText(TextButton, '°'));
      expect(deg.width, greaterThanOrEqualTo(48));
      expect(deg.height, greaterThanOrEqualTo(48));
    });
  });
}
