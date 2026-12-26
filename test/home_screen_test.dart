import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:geolocator/geolocator.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/main.dart' show QthHelperApp;
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/theme/palette.dart';
import 'package:qth_dashboard/widgets/compass_painters.dart' show MarkerShape;
import 'package:qth_dashboard/screens/home_screen.dart';
import 'package:qth_dashboard/services/anchor_service.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/city_service.dart';
import 'package:qth_dashboard/services/overlay_service.dart';
import 'package:qth_dashboard/services/poi_service.dart';
import 'package:qth_dashboard/services/waypoint_service.dart';
import 'package:qth_dashboard/widgets/city_section.dart';
import 'package:qth_dashboard/widgets/coords_section.dart';
import 'package:qth_dashboard/widgets/heading_section.dart';
import 'package:qth_dashboard/widgets/waypoint_sections.dart';

// The dashboard screen itself (HomeScreen) with a fake geolocator and mocked
// native channels: first-run states and their buttons, the compass → rebuild
// contract (compass events rebuild the dial / readout / arrows, never the
// dashboard), the 1 Hz tick, and the background keep-alive policy driven by
// the lifecycle + the native screen on/off events.

class _FakeGeo extends GeolocatorPlatform {
  LocationPermission permission = LocationPermission.whileInUse;
  LocationPermission afterRequest = LocationPermission.whileInUse;
  bool services = true;
  int requests = 0, appSettings = 0, locationSettings = 0, currentCalls = 0;
  int streamListens = 0, streamCancels = 0;
  final List<LocationSettings?> streamSettings = [];
  StreamController<Position>? _ctl;

  void emit(Position p) => _ctl?.add(p);
  bool get streaming => _ctl != null && _ctl!.hasListener;

  @override
  Future<LocationPermission> checkPermission() async => permission;
  @override
  Future<LocationPermission> requestPermission() async {
    requests++;
    return permission = afterRequest;
  }

  @override
  Future<bool> isLocationServiceEnabled() async => services;
  @override
  Future<bool> openAppSettings() async {
    appSettings++;
    return true;
  }

  @override
  Future<bool> openLocationSettings() async {
    locationSettings++;
    return true;
  }

  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) {
    currentCalls++;
    return Completer<Position>().future; // never answers (GPS lost)
  }

  @override
  Stream<Position> getPositionStream({LocationSettings? locationSettings}) {
    streamSettings.add(locationSettings);
    final c = StreamController<Position>.broadcast();
    c.onListen = () => streamListens++;
    c.onCancel = () {
      streamCancels++;
      if (identical(_ctl, c)) _ctl = null;
    };
    _ctl = c;
    return c.stream;
  }
}

Position _fix({double lat = 50.08, double lon = 19.94}) => Position(
    latitude: lat,
    longitude: lon,
    timestamp: DateTime.now(),
    accuracy: 5,
    altitude: 250,
    altitudeAccuracy: 3,
    heading: 0,
    headingAccuracy: 0,
    speed: 0,
    speedAccuracy: 0);

/// Real Roboto (as in dashboard_glance_test) so text widths match the phone.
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
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final tmp = Directory.systemTemp.createTempSync('qth_home_test');
  messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  // Native channels (mocks are cleared after each test: installed per test,
  // inside the test body so the event stream runs in the test's fake zone).
  var interactive = true;
  final overlayCalls = <String>[];
  final overlayFrames = <Map>[]; // 'update' arguments
  var overlayUp = true; // what native answers to ping / update (window up?)
  void mockChannels() {
    messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/screen'), (c) async {
      if (c.method == 'isInteractive') return interactive;
      return null;
    });
    messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/geomagnetic'), (_) async => 0.0);
    messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/anchor_alarm'), (c) async {
      if (c.method == 'isCharging') return false;
      return null;
    });
    messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/file_picker'), (_) async => null);
    messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/overlay'), (c) async {
      overlayCalls.add(c.method);
      if (c.method == 'update') overlayFrames.add(c.arguments as Map);
      if (c.method == 'ping' || c.method == 'update') return overlayUp;
      return c.method == 'show' ? true : null;
    });
  }

  // Compass event channel: counts native listen / cancel, pushes headings.
  var compassListens = 0, compassCancels = 0;
  MockStreamHandlerEventSink? compassSink;
  void mockCompass() => messenger.setMockStreamHandler(
      const EventChannel('qth_helper/compass'),
      MockStreamHandler.inline(onListen: (_, sink) {
        compassListens++;
        compassSink = sink;
      }, onCancel: (_) {
        compassCancels++;
        compassSink = null;
      }));
  bool compassOn() => compassSink != null;

  Future<void> screenEvent(bool on) async {
    interactive = on;
    await messenger.handlePlatformMessage(
        'qth_helper/screen', const StandardMethodCodec().encodeMethodCall(MethodCall('screen', {'on': on})), (_) {});
  }

  late _FakeGeo geo;

  setUpAll(() async {
    await _loadRoboto();
    await GetStorage.init();
    WaypointService.instance.load();
    CityService.instance.startLazy();
    await CityService.instance.ensureMode(CityMode.large); // the bundled large-city list (nearest POI)
    PoiService.instance.init();
    ActivationService.instance.init();
  });

  setUp(() {
    compassSink = null;
    geo = _FakeGeo();
    GeolocatorPlatform.instance = geo;
    interactive = true;
    overlayCalls.clear();
    overlayFrames.clear();
    overlayUp = true;
    GetStorage().write('overlay_enabled', false);
    GetStorage().write('gps_on_lock', false);
    GetStorage().write('heading_source_mode', 0); // MAG primary
    WaypointService.instance
      ..clearEmergency()
      ..deactivate();
  });

  Future<void> pumpHome(WidgetTester t) async {
    mockChannels();
    mockCompass();
    t.view.physicalSize = const Size(360, 728);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(home: HomeScreen()));
    await t.pump();
    await t.pump();
  }

  Future<void> disposeHome(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 2));
  }

  group('anchor alarm overlay (app shell)', () {
    testWidgets('a ringing alarm shows above "Acquiring GPS…" (no fix yet)', (t) async {
      mockChannels();
      mockCompass();
      t.view.physicalSize = const Size(360, 728);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      addTearDown(AnchorService.instance.debugReset);
      await t.pumpWidget(const QthHelperApp()); // main.dart: host in MaterialApp.builder
      await t.pump();
      await t.pump();
      expect(find.text('Acquiring GPS…'), findsOneWidget);
      AnchorService.instance
        ..debugSetActive()
        ..applySnapshot({'active': true, 'level': 2, 'dragLevel': 2, 'distanceM': 80.0});
      await t.pump();
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsOneWidget);
      expect(find.text('Dragging 80 m (radius 50 m)'), findsOneWidget);
      AnchorService.instance.debugReset();
      await t.pump();
      expect(find.byKey(const ValueKey('anchorAlarmOverlay')), findsNothing);
      await disposeHome(t);
    });
  });

  group('anchor WARNING banner never covers MOB', () {
    // 360×800 dp and 1600×720 px @ 320 dpi (800×360 dp), portrait + landscape,
    // text scale 1.0 / 1.3, day + night: MOB stays fully on screen ABOVE the
    // banner and receives taps; nothing overflows.
    final screens = <(String, Size, double)>[
      ('360x800dp', const Size(360, 800), 1),
      ('1600x720px@320dpi', const Size(720, 1600), 2),
    ];
    for (final (name, portraitPx, dpr) in screens) {
      for (final landscape in [false, true]) {
        for (final scale in [1.0, 1.3]) {
          for (final day in [true, false]) {
            final label = '$name ${landscape ? 'landscape' : 'portrait'} ×$scale ${day ? 'day' : 'night'}';
            testWidgets(label, (t) async {
              mockChannels();
              mockCompass();
              GetStorage().write('day_mode', day);
              addTearDown(() => GetStorage().write('day_mode', true));
              t.view.physicalSize = landscape ? portraitPx.flipped : portraitPx;
              t.view.devicePixelRatio = dpr;
              t.view.padding = FakeViewPadding(top: 24 * dpr, bottom: 16 * dpr);
              t.platformDispatcher.textScaleFactorTestValue = scale;
              addTearDown(t.view.reset);
              addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
              addTearDown(AnchorService.instance.debugReset);
              // Every layout error (overflow included) fails the test.
              final errors = <String>[];
              final prevOnError = FlutterError.onError;
              FlutterError.onError = (d) => errors.add(d.toString());
              addTearDown(() => FlutterError.onError = prevOnError);
              await t.pumpWidget(const QthHelperApp());
              await t.pump();
              geo.emit(_fix());
              await t.pump();
              await t.pump();
              AnchorService.instance
                ..debugSetActive(lat: 50.08, lon: 19.94, radiusM: 60)
                ..applySnapshot({'active': true, 'level': 1, 'dragLevel': 1, 'distanceM': 58.0, 'hasFix': true});
              await t.pump();
              await t.pump();
              final banner = find.byKey(const ValueKey('anchorWarningBanner'));
              expect(banner, findsOneWidget);
              expect(find.text('Near the limit: 58 m of 60 m'), findsOneWidget);
              final mob = find.byKey(const ValueKey('mobButton'));
              expect(mob, findsOneWidget);
              expect(t.getRect(mob).bottom, lessThanOrEqualTo(t.getRect(banner).top + 0.01),
                  reason: 'MOB must be fully above the banner');
              expect(mob.hitTestable(), findsOneWidget);
              FlutterError.onError = prevOnError; // restore before expect: a failure reports cleanly
              expect(errors, isEmpty);
              AnchorService.instance.debugReset();
              await t.pump();
              expect(banner, findsNothing);
              await disposeHome(t);
            });
          }
        }
      }
    }
  });

  group('nearest-POI block fits without the banner (no overflow)', () {
    // Same screens / orientations / text scales as above, with no anchor
    // (full city layout) and with an anchor set but quiet (compact city row,
    // no WARNING banner). The banner case is the group above.
    final screens = <(String, Size, double)>[
      ('360x800dp', const Size(360, 800), 1),
      ('1600x720px@320dpi', const Size(720, 1600), 2),
    ];
    for (final (name, portraitPx, dpr) in screens) {
      for (final landscape in [false, true]) {
        for (final scale in [1.0, 1.3]) {
          for (final anchored in [false, true]) {
            final label = '$name ${landscape ? 'landscape' : 'portrait'} ×$scale '
                '${anchored ? 'anchor, no banner' : 'no anchor'}';
            testWidgets(label, (t) async {
              mockChannels();
              mockCompass();
              t.view.physicalSize = landscape ? portraitPx.flipped : portraitPx;
              t.view.devicePixelRatio = dpr;
              t.view.padding = FakeViewPadding(top: 24 * dpr, bottom: 16 * dpr);
              t.platformDispatcher.textScaleFactorTestValue = scale;
              addTearDown(t.view.reset);
              addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
              addTearDown(AnchorService.instance.debugReset);
              final errors = <String>[];
              final prevOnError = FlutterError.onError;
              FlutterError.onError = (d) => errors.add(d.toString());
              addTearDown(() => FlutterError.onError = prevOnError);
              await t.pumpWidget(const QthHelperApp());
              await t.pump();
              geo.emit(_fix());
              await t.pump();
              await t.pump();
              if (anchored) {
                AnchorService.instance
                  ..debugSetActive(lat: 50.08, lon: 19.94, radiusM: 60)
                  ..applySnapshot({'active': true, 'level': 0, 'dragLevel': 0, 'distanceM': 5.0, 'hasFix': true});
                await t.pump();
                await t.pump();
              }
              final city = find.byType(CitySection);
              expect(city, findsOneWidget);
              final expected = anchored
                  ? CityVariant.compact
                  : (landscape ? CityVariant.landscape : CityVariant.portrait);
              expect(t.widget<CitySection>(city).variant, expected);
              expect(find.byKey(const ValueKey('anchorWarningBanner')), findsNothing);
              expect(find.byKey(const ValueKey('mobButton')).hitTestable(), findsOneWidget);
              FlutterError.onError = prevOnError; // restore before expect: a failure reports cleanly
              expect(errors, isEmpty);
              AnchorService.instance.debugReset();
              await t.pump();
              await disposeHome(t);
            });
          }
        }
      }
    }
  });

  group('first run: no dead end', () {
    testWidgets('permission denied: says so, Open app settings + Retry, top icons stay', (t) async {
      geo.permission = LocationPermission.denied;
      geo.afterRequest = LocationPermission.denied;
      await pumpHome(t);
      expect(geo.requests, 1, reason: 'asked once at start');
      expect(find.text('Location permission required'), findsOneWidget);
      expect(find.byKey(const ValueKey('topWaypoints')), findsOneWidget);
      expect(find.byKey(const ValueKey('topDayNight')), findsOneWidget);
      // The Menu (waypoints, Map / Nearby / Bandplan): labelled, ≥ 48 dp.
      expect(find.bySemanticsLabel('Menu'), findsOneWidget);
      expect(t.getSize(find.byKey(const ValueKey('topWaypoints'))), const Size(48, 48));

      await t.tap(find.byKey(const ValueKey('gpsOpenSettings')));
      await t.pump();
      expect(geo.appSettings, 1);

      // Retry asks again; granted → waiting for a fix.
      geo.afterRequest = LocationPermission.whileInUse;
      await t.tap(find.byKey(const ValueKey('gpsRetry')));
      await t.pump();
      await t.pump();
      expect(geo.requests, 2);
      expect(find.text('Acquiring GPS…'), findsOneWidget);
      expect(geo.streaming, isTrue);

      // A tap on the hold-only day/night icon explains itself.
      await t.tap(find.byKey(const ValueKey('topDayNight')));
      await t.pump();
      expect(find.textContaining('Hold to switch'), findsOneWidget);
      await disposeHome(t);
    });

    testWidgets('a resume re-checks without asking again (no permission-dialog loop)', (t) async {
      geo.permission = LocationPermission.denied;
      geo.afterRequest = LocationPermission.denied;
      await pumpHome(t);
      expect(geo.requests, 1);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      await t.pump();
      expect(geo.requests, 1);
      // Granted in the system settings meanwhile → the next resume picks it up.
      geo.permission = LocationPermission.whileInUse;
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      await t.pump();
      expect(find.text('Acquiring GPS…'), findsOneWidget);
      await disposeHome(t);
    });

    testWidgets('location services off: "Location is off" with Turn on', (t) async {
      geo.services = false;
      await pumpHome(t);
      expect(find.text('Location is off'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('gpsTurnOn')));
      await t.pump();
      expect(geo.locationSettings, 1);
      geo.services = true;
      await t.tap(find.byKey(const ValueKey('gpsRetry')));
      await t.pump();
      await t.pump();
      expect(find.text('Acquiring GPS…'), findsOneWidget);
      await disposeHome(t);
    });
  });

  group('compass and tick rebuild only what shows them', () {
    testWidgets('compass events rebuild the dial / readout / arrows, never the dashboard', (t) async {
      await pumpHome(t);
      geo.emit(_fix());
      await t.pump();
      WaypointService.instance.addEmergency(50.07, 19.93);
      await t.pump();
      expect(find.byType(HeadingSection), findsOneWidget);
      expect(compassOn(), isTrue);

      final rebuilt = <Type>[];
      debugOnRebuildDirtyWidget = (e, _) => rebuilt.add(e.widget.runtimeType);
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      for (final h in [10.0, 40.0, 90.0]) {
        compassSink!.success([h, 15.0, 0.0]);
        await t.pump(const Duration(milliseconds: 150)); // past the 100 ms throttle
      }
      final shown = t.widget<Text>(find.byKey(const ValueKey('dashHeading'))).data;
      expect(shown, '90°', reason: 'MAG primary readout follows the compass');
      expect(find.byType(CitySection), findsOneWidget, reason: 'nearest city shown');
      for (final type in [HomeScreen, HeadingSection, CoordsSection, MobSection, CitySection]) {
        expect(rebuilt, isNot(contains(type)), reason: '$type must not rebuild on a compass event');
      }
      expect(rebuilt, contains(ValueListenableBuilder<double>));

      // Sub-threshold jitter: nothing at all.
      rebuilt.clear();
      compassSink!.success([90.2, 15.0, 0.0]);
      await t.pump(const Duration(milliseconds: 150));
      expect(rebuilt, isEmpty);
      await disposeHome(t);
    });

    testWidgets('the 1 Hz tick rebuilds the clock / stale rows, not the dashboard', (t) async {
      await pumpHome(t);
      geo.emit(_fix());
      await t.pump();
      final rebuilt = <Type>[];
      debugOnRebuildDirtyWidget = (e, _) => rebuilt.add(e.widget.runtimeType);
      addTearDown(() => debugOnRebuildDirtyWidget = null);
      await t.pump(const Duration(seconds: 3));
      expect(rebuilt, isNot(contains(HomeScreen)));
      expect(rebuilt, isNot(contains(CoordsSection)));
      expect(rebuilt, isNotEmpty, reason: 'the clock row did tick');
      await disposeHome(t);
    });
  });

  group('dashboard POI sheet', () {
    testWidgets('ⓘ opens the details with "Navigate here", which sets the nav target', (t) async {
      await pumpHome(t);
      geo.emit(_fix());
      await t.pump();
      await t.pump();
      expect(find.byType(CitySection), findsOneWidget);
      final target = t.getRect(find.byKey(const ValueKey('poiInfoTarget')));
      await t.tapAt(Offset(target.left + 3, target.top + 3));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('dashNavigateHere')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('dashNavigateHere')));
      await t.pumpAndSettle();
      final nav = WaypointService.instance.active;
      expect(nav, isNotNull);
      expect(find.byType(NavWaypointCard), findsOneWidget, reason: 'the dashboard shows the new target');
      expect(find.textContaining('Navigating to'), findsOneWidget);
      await disposeHome(t);
    });
  });

  group('second POI row (Settings > Dashboard)', () {
    // First row: the nearest large city; second: the nearest port.
    Future<void> ready(WidgetTester t) async {
      await GetStorage().write('poi_current', PoiCategory.cityLarge.id);
      await GetStorage().write('poi_second_on', true);
      await GetStorage().write('poi_second', PoiCategory.port.id);
      await t.runAsync(() => CityService.instance.ensureMode(CityMode.port));
      PoiService.instance.init();
      addTearDown(() async {
        await GetStorage().write('poi_second_on', false);
        PoiService.instance.init();
      });
    }

    Finder rowOf({required bool second}) => find.byWidgetPredicate((w) => w is CitySection && w.secondary == second);

    testWidgets('shows below the first row, follows fixes, its own ring marker; long-press cycles only it; '
        'one line while anchoring', (t) async {
      await ready(t);
      await pumpHome(t);
      geo.emit(_fix());
      await t.pump();
      await t.pump();
      expect(find.byKey(const ValueKey('dashSecondPoi')), findsOneWidget);
      final first = t.widget<CitySection>(rowOf(second: false)), second = t.widget<CitySection>(rowOf(second: true));
      expect(first.hit.category, PoiCategory.cityLarge);
      expect(second.hit.category, PoiCategory.port);
      expect(second.variant, CityVariant.second);
      expect(t.getRect(rowOf(second: true)).top, greaterThan(t.getRect(rowOf(second: false)).bottom - 1));
      // Ring: the first row's circle and the second row's square.
      final shapes = t.widget<HeadingSection>(find.byType(HeadingSection)).vm.markers.map((m) => m.shape);
      expect(shapes, containsAll([MarkerShape.circle, MarkerShape.square]));
      // A fix 25 km away: the second row follows (regression: the stream path).
      String dist() => t.widget<Text>(find.byKey(const ValueKey('poi2Distance'))).data!;
      final d1 = dist();
      geo.emit(_fix(lat: 50.3));
      await t.pump();
      await t.pump();
      expect(dist(), isNot(d1));
      // Long-press on the second row: its next category; the first row stays.
      await t.longPress(find.byKey(const ValueKey('poi2Distance')));
      await t.pump();
      expect(PoiService.instance.secondOrNull, isNot(PoiCategory.port));
      expect(PoiService.instance.current, PoiCategory.cityLarge);
      expect(t.widget<CitySection>(rowOf(second: false)).hit.category, PoiCategory.cityLarge);
      // Back to the port (bounded: rows independent, any category may come);
      // anchoring: both rows one line, MOB reachable.
      for (var i = 0; i < 40 && PoiService.instance.secondOrNull != PoiCategory.port; i++) {
        PoiService.instance.cycleSecond();
      }
      expect(PoiService.instance.secondOrNull, PoiCategory.port);
      addTearDown(AnchorService.instance.debugReset);
      AnchorService.instance
        ..debugSetActive(lat: 50.3, lon: 19.94, radiusM: 60)
        ..applySnapshot({'active': true, 'level': 0, 'dragLevel': 0, 'distanceM': 5.0, 'hasFix': true});
      geo.emit(_fix(lat: 50.31));
      await t.pump();
      await t.pump();
      expect(t.takeException(), isNull);
      expect(t.widget<CitySection>(rowOf(second: true)).variant, CityVariant.compact);
      expect(find.byKey(const ValueKey('mobButton')).hitTestable(), findsOneWidget);
      AnchorService.instance.debugReset();
      await t.pump();
      await disposeHome(t);
    });

    testWidgets('floating overlay: a line and a marker for each row, in their own colours', (t) async {
      GetStorage().write('overlay_enabled', true);
      await ready(t);
      await pumpHome(t);
      geo.emit(_fix());
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      geo.emit(_fix(lat: 50.3));
      await t.pump(const Duration(seconds: 2));
      expect(overlayFrames, isNotEmpty);
      final f = overlayFrames.last;
      final labels = (f['lineLabels'] as List).cast<String>();
      final colors = (f['lineColors'] as List).cast<int>();
      expect(labels, hasLength(2), reason: 'city + port (no nav / MOB)');
      expect(labels[0], isNot(labels[1]));
      final pal = Palette.of(GetStorage().read<bool>('day_mode') ?? true);
      expect(colors[0], pal.poi(PoiCategory.cityLarge).toARGB32());
      expect(colors[1], pal.poi(PoiCategory.port).toARGB32());
      expect((f['markerBearings'] as List), hasLength(2));
      // Shapes as on the dashboard ring: first row a circle, second a square,
      // and each line led by its marker's shape.
      expect(f['markerShapes'], unorderedEquals([MarkerShape.circle.index, MarkerShape.square.index]));
      expect(f['lineShapes'], [MarkerShape.circle.index, MarkerShape.square.index]);
      // The dashboard dial's colours; a translucent pill (by day; night
      // nearly opaque so what is behind barely tints the pure red).
      expect(f['ringColor'], pal.dialRing.toARGB32());
      expect(f['northColor'], pal.dialNorth.toARGB32());
      expect((f['bgColor'] as int) >>> 24, (DisplayTuning.overlayBgAlphaDay * 255).round());
      // An anchor watch adds a line led by the anchor glyph (no ring marker).
      addTearDown(AnchorService.instance.debugReset);
      AnchorService.instance
        ..debugSetActive(lat: 50.3, lon: 19.94, radiusM: 60)
        ..applySnapshot({'active': true, 'level': 0, 'dragLevel': 0, 'distanceM': 5.0, 'hasFix': true});
      geo.emit(_fix(lat: 50.3001));
      await t.pump(const Duration(seconds: 2));
      final g = overlayFrames.last;
      expect((g['lineLabels'] as List).last, 'Anchor OK');
      expect((g['lineLabels'] as List).join(), isNot(contains('⚓')), reason: 'colour emoji at night');
      expect(g['lineShapes'], [MarkerShape.circle.index, MarkerShape.square.index, 10], reason: 'anchor glyph');
      for (final b in (g['markerBearings'] as List).cast<double>()) {
        expect(b * 2, b * 2.roundToDouble(), reason: 'bearings to 0.5°: no redraw per GPS jitter');
      }
      AnchorService.instance.debugReset();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      await disposeHome(t);
    });
  });

  group('background keep-alive (§5.5 / §9)', () {
    testWidgets('no consumer: compass, GPS and tick stop when paused', (t) async {
      await pumpHome(t);
      expect(compassOn(), isTrue);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      await t.pump();
      expect(compassOn(), isFalse);
      expect(geo.streaming, isFalse);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(compassOn(), isTrue);
      expect(geo.streaming, isTrue);
      await disposeHome(t);
    });

    testWidgets('overlay only: runs while another app is in front, stops with the screen off', (t) async {
      GetStorage().write('overlay_enabled', true);
      await pumpHome(t);
      geo.emit(_fix());
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      await t.pump();
      expect(OverlayController.instance.isShown, isTrue);
      expect(compassOn(), isTrue, reason: 'overlay visible over another app');
      expect(geo.streaming, isTrue);

      final listensBefore = compassListens;
      await screenEvent(false);
      await t.pump();
      expect(compassOn(), isFalse, reason: 'screen off: nothing visible');
      expect(geo.streaming, isFalse);
      final sentOff = overlayCalls.length;
      await t.pump(const Duration(seconds: 3));
      expect(overlayCalls.length, sentOff, reason: 'no overlay frames / pings with the screen off');

      await screenEvent(true);
      await t.pump();
      expect(compassOn(), isTrue, reason: 'screen on again over the other app');
      expect(compassListens, listensBefore + 1);
      expect(geo.streaming, isTrue);

      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      await disposeHome(t);
      expect(compassCancels, greaterThan(0));
    });

    testWidgets('overlay window gone (native: no window): stops feeding it, sensors released', (t) async {
      GetStorage().write('overlay_enabled', true);
      await pumpHome(t);
      geo.emit(_fix());
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      await t.pump();
      expect(OverlayController.instance.isShown, isTrue);
      expect(compassOn(), isTrue);
      overlayUp = false; // e.g. permission revoked, or the watchdog closed it
      await t.pump(const Duration(seconds: 2));
      await t.pump();
      expect(OverlayController.instance.isShown, isFalse);
      expect(compassOn(), isFalse, reason: 'nothing to feed');
      expect(geo.streaming, isFalse);
      final sent = overlayCalls.length;
      await t.pump(const Duration(seconds: 3));
      expect(overlayCalls.length, sent, reason: 'no more frames / pings');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      await disposeHome(t);
    });

    testWidgets('screen locked from the dashboard: no overlay (nor sensors) until unlocked', (t) async {
      GetStorage().write('overlay_enabled', true);
      await pumpHome(t);
      geo.emit(_fix());
      await t.pump();
      interactive = false; // the pause comes from the screen going off
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      await t.pump();
      expect(overlayCalls, isNot(contains('show')));
      expect(compassOn(), isFalse);
      // Unlocked over another app (native sends "on" only when unlocked).
      await screenEvent(true);
      await t.pump();
      await t.pump();
      expect(overlayCalls, contains('show'));
      expect(OverlayController.instance.isShown, isTrue);
      expect(compassOn(), isTrue);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      await disposeHome(t);
    });

    testWidgets('GPS-on-lock: background GPS survives the screen off, compass does not run', (t) async {
      GetStorage().write('gps_on_lock', true);
      await pumpHome(t);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await screenEvent(false);
      await t.pump();
      expect(geo.streaming, isTrue);
      expect(compassOn(), isFalse);
      final last = geo.streamSettings.last as AndroidSettings;
      expect(last.foregroundNotificationConfig, isNotNull);
      expect(last.foregroundNotificationConfig!.enableWakeLock, isFalse,
          reason: 'no untimed PARTIAL_WAKE_LOCK for background GPS');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      await disposeHome(t);
    });
  });
}
