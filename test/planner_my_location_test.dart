// "Use my location" in the web planner: optional, off by default, behind an
// injected GeoSource (no browser here). Controller logic + the real app shell.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart' show MapCamera;
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/nav_layers.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/planner/planner_geo.dart';
import 'package:qth_dashboard/planner/planner_my_location.dart';
import 'package:qth_dashboard/planner/planner_shortcuts.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/theme/palette.dart';

import 'planner_shortcuts_test.dart' show FakeHost;
import 'planner_test_support.dart';

class FakeWatch implements GeoWatch {
  bool cancelled = false;
  @override
  void cancel() => cancelled = true;
}

/// Stands in for navigator.geolocation + the Permissions API; counts calls.
class FakeGeo implements GeoSource {
  String? reason;
  GeoPermission perm;
  int permissionCalls = 0;
  final watches = <FakeWatch>[];
  final options = <GeoOptions>[];
  void Function(GeoFix)? _onFix;
  void Function(GeoErrorKind)? _onError;

  FakeGeo({this.reason, this.perm = GeoPermission.prompt});

  int get calls => permissionCalls + watches.length;
  FakeWatch? get live => watches.where((w) => !w.cancelled).firstOrNull;

  @override
  String? get unavailableReason => reason;

  @override
  Future<GeoPermission> permission() async {
    permissionCalls++;
    return perm;
  }

  @override
  GeoWatch watch(GeoOptions o,
      {required void Function(GeoFix fix) onFix, required void Function(GeoErrorKind kind) onError}) {
    options.add(o);
    _onFix = onFix;
    _onError = onError;
    final w = FakeWatch();
    watches.add(w);
    return w;
  }

  void fix(GeoFix f) => _onFix?.call(f);
  void error(GeoErrorKind k) => _onError?.call(k);
}

bool _pureRed(Color c) => (c.g * 255).round() == 0 && (c.b * 255).round() == 0;

void main() {
  setUpAll(initPlannerStorage);

  group('MyLocationController', () {
    late FakeGeo geo;
    bool? saved;
    final messages = <String>[];
    MyLocationController make({bool savedOn = false}) {
      saved = savedOn;
      messages.clear();
      return MyLocationController(source: geo, readOn: () => saved ?? false, writeOn: (v) => saved = v)
        ..onMessage = messages.add;
    }

    setUp(() => geo = FakeGeo());

    test('off by default: init makes no geolocation call at all', () async {
      final l = make();
      await l.init();
      expect(geo.calls, 0);
      expect(l.state, MyLocationState.off);
      expect(l.subtitle, 'Your position stays in this browser');
      l.dispose();
    });

    test('on: one high-accuracy watch with the tuning options, saved; off cancels it at once', () {
      final l = make();
      l.setOn(true);
      expect(geo.watches, hasLength(1));
      expect(geo.options.single,
          (highAccuracy: true, maxAgeMs: PlannerTuning.locationMaxAgeMs, timeoutMs: PlannerTuning.locationTimeoutMs));
      expect(saved, isTrue);
      expect(l.state, MyLocationState.starting);
      l.setOn(true); // still one watch
      expect(geo.watches, hasLength(1));
      geo.fix(const GeoFix(50, 20, 10));
      expect(l.state, MyLocationState.on);
      expect(l.fix.value, const GeoFix(50, 20, 10));
      l.setOn(false);
      expect(geo.watches.single.cancelled, isTrue);
      expect(l.fix.value, isNull);
      expect(saved, isFalse);
      geo.fix(const GeoFix(51, 20, 10)); // late callback after off: ignored
      expect(l.fix.value, isNull);
      l.dispose();
    });

    test('resume: granted starts without a prompt; prompt / unknown wait; denied → off + hint', () async {
      for (final (p, state, watches) in [
        (GeoPermission.granted, MyLocationState.starting, 1),
        (GeoPermission.prompt, MyLocationState.paused, 0),
        (GeoPermission.unknown, MyLocationState.paused, 0),
        (GeoPermission.denied, MyLocationState.denied, 0),
      ]) {
        geo = FakeGeo(perm: p);
        final l = make(savedOn: true);
        await l.init();
        expect(l.state, state, reason: '$p');
        expect(geo.watches.length, watches, reason: '$p');
        if (p == GeoPermission.denied) {
          expect(saved, isFalse);
          expect(l.isOn, isFalse);
          expect(l.subtitle, contains('Blocked'));
        }
        if (state == MyLocationState.paused) {
          l.toggle(); // the user's action resumes it
          expect(geo.watches, hasLength(1));
        }
        l.dispose();
      }
    });

    test('a user action while the permission state is pending wins', () async {
      geo = FakeGeo(perm: GeoPermission.granted);
      final l = make(savedOn: true);
      final f = l.init();
      l.setOn(false);
      await f;
      expect(geo.watches, isEmpty);
      expect(l.state, MyLocationState.off);
      l.dispose();
    });

    test('denied while watching → off, saved off, one message; timeout / unavailable said once, still watching', () {
      final l = make();
      l.setOn(true);
      geo.error(GeoErrorKind.timeout);
      geo.error(GeoErrorKind.timeout);
      expect(messages, ['No position yet (timed out) — still trying']);
      geo.error(GeoErrorKind.unavailable);
      expect(messages, hasLength(2));
      expect(l.isOn, isTrue);
      expect(geo.live, isNotNull);
      geo.error(GeoErrorKind.denied);
      expect(l.state, MyLocationState.denied);
      expect(l.isOn, isFalse);
      expect(saved, isFalse);
      expect(geo.watches.single.cancelled, isTrue);
      expect(messages.last, contains('denied'));
      l.dispose();
    });

    test('fixes moving < 1 m with the same accuracy are dropped; accuracy changes are not', () {
      final l = make();
      l.setOn(true);
      var updates = 0;
      l.fix.addListener(() => updates++);
      geo.fix(const GeoFix(50, 20, 10));
      geo.fix(const GeoFix(50.000003, 20, 10)); // ~0.3 m
      geo.fix(const GeoFix(50.000003, 20, 10.5)); // accuracy changed < 1 m
      expect(updates, 1);
      geo.fix(const GeoFix(50.000003, 20, 25)); // accuracy changed
      expect(updates, 2);
      geo.fix(const GeoFix(50.0001, 20, 25)); // ~11 m
      expect(updates, 3);
      l.dispose();
    });

    test('centre once on the first fix only when asked; otherwise never', () {
      final l = make();
      final centred = <GeoFix>[];
      l.onCentre = centred.add;
      l.setOn(true);
      geo.fix(const GeoFix(50, 20, 10));
      expect(centred, isEmpty); // no auto-follow
      l.setOn(false);
      l.setOn(true, centre: true);
      geo.fix(const GeoFix(50, 20, 10));
      geo.fix(const GeoFix(50.01, 20, 10));
      expect(centred, [const GeoFix(50, 20, 10)]);
      expect(l.goTo(), isTrue);
      expect(centred, hasLength(2));
      l.dispose();
    });

    test('insecure context / no source: unavailable, nothing can turn it on', () {
      geo = FakeGeo(reason: 'needs a secure page (https or localhost)');
      final l = make(savedOn: true);
      expect(l.state, MyLocationState.unavailable);
      expect(l.offered, isTrue);
      expect(l.available, isFalse);
      expect(l.subtitle, 'Unavailable: needs a secure page (https or localhost)');
      l.setOn(true);
      expect(geo.calls, 0);
      l.dispose();
      final none = MyLocationController(source: null, readOn: () => true, writeOn: (_) {});
      expect(none.offered, isFalse);
      none.dispose();
    });
  });

  group('registry', () {
    test('. (here) = go to my location (map only); m is the menu, no conflict; the toggle is in the palette; both need canLocate', () {
      final host = FakeHost();
      final cmds = plannerCommands(host);
      final d = PlannerKeyDispatcher(commands: cmds);
      addTearDown(d.dispose);
      expect(d.lookup(const KeyChord.char('.'), KeyContext.map)?.id, Cmd.goToMyLocation);
      expect(d.lookup(const KeyChord.char('.'), KeyContext.screen), isNull);
      expect(d.lookup(const KeyChord.char('m'), KeyContext.map)?.id, Cmd.menu);
      expect(d.lookup(const KeyChord.char('M'), KeyContext.map), isNull, reason: 'M is free (no unrelated pair)');
      d.handle(const KeyChord.char('.'), KeyContext.map);
      expect(host.calls, ['go_my_location']);
      final toggle = cmds.firstWhere((c) => c.id == Cmd.myLocation);
      expect(toggle.inPalette, isTrue);
      expect(toggle.aliases, contains('gps'));
      host.locate = false;
      expect(d.handle(const KeyChord.char('.'), KeyContext.map), KeyEventResult.ignored);
      expect(toggle.isAvailable, isFalse);
    });
  });

  group('in the planner', () {
    late PlannerController controller;
    late FakeGeo geo;
    late List<String> urls;

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> open(WidgetTester tester, {FakeGeo? fake, bool? savedOn, bool day = true}) async {
      await tester.pumpWidget(const SizedBox());
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      urls = [];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.navigation, (call) async {
        if (call.method == 'routeInformationUpdated') urls.add((call.arguments as Map)['uri'] as String);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.navigation, null));
      clearWaypoints();
      final s = GetStorage();
      await s.write(PlannerController.tilesKey, PlannerTiles.basemap.name);
      await s.write(PlannerController.dayModeKey, day);
      await s.write(PlannerController.viewKey, {'lat': 49.6, 'lon': 20.0, 'zoom': 9.0});
      await s.write(PlannerController.enabledKey, ['sota']);
      savedOn == null ? await s.remove(MyLocationController.storageKey) : await s.write(MyLocationController.storageKey, savedOn);
      geo = fake ?? FakeGeo();
      controller = PlannerController(
          data: FakePlannerData(tables: {
        PoiCategory.sota: fakeTable([('SP/BZ-005', 'Turbacz', 49.54278, 20.11139)]),
      }));
      await tester.pumpWidget(PlannerApp(
        controller: controller,
        basemapStore: fakeBasemapStore(),
        zoneService: ActivationZoneService(summits: SummitZones((_) async => null)),
        pinnedZones: PinnedZones(store: MemoryPinStore()),
        geo: geo,
      ));
      await settle(tester);
    }

    MapCamera camera(WidgetTester t) => t.widget<QthMap>(find.byType(QthMap)).controller!.camera;

    Future<void> openMenu(WidgetTester tester) async {
      await tester.tap(find.byKey(const ValueKey('planner_more_menu')));
      await settle(tester);
    }

    Future<void> typeM(WidgetTester tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.period, character: '.');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.period);
      await settle(tester);
    }

    final layer = find.byKey(const ValueKey('planner_my_location_layer'));

    testWidgets('off by default: no geolocation call, no marker; menu shows it off with the privacy note',
        (tester) async {
      await open(tester);
      expect(geo.calls, 0);
      expect(layer, findsNothing);
      expect(find.byKey(const ValueKey('planner_my_location_button')), findsOneWidget);
      await openMenu(tester);
      expect(find.byKey(const ValueKey('planner_my_location_toggle')), findsOneWidget);
      expect(find.text('Your position stays in this browser'), findsOneWidget);
      expect(find.byIcon(Icons.check_box_outline_blank), findsOneWidget);
      await tester.tapAt(const Offset(5, 5)); // close the menu
      await settle(tester);
      // `m` while off: a hint, still no call.
      await typeM(tester);
      expect(find.textContaining('My location is off'), findsOneWidget);
      expect(geo.calls, 0);
    });

    testWidgets('the menu toggle turns it on (saved), draws the marker without rebuilding the map; off stops it',
        (tester) async {
      await open(tester);
      await openMenu(tester);
      await tester.tap(find.byKey(const ValueKey('planner_my_location_toggle')));
      await settle(tester);
      expect(geo.watches, hasLength(1));
      expect(GetStorage().read<bool>(MyLocationController.storageKey), isTrue);
      final c0 = camera(tester).center;
      geo.fix(const GeoFix(49.9, 19.9, 30));
      await tester.pump();
      expect(layer, findsOneWidget);
      final nav = tester.widget<NavLayer>(layer).nav;
      expect(nav.position!.latitude, 49.9);
      expect(nav.accuracyM, 30);
      expect(camera(tester).center, c0, reason: 'no auto-follow');
      // Later fixes rebuild the position layer only (the first one switched
      // the state starting → on, once).
      final map0 = tester.widget<QthMap>(find.byType(QthMap));
      geo.fix(const GeoFix(49.91, 19.9, 30));
      await tester.pump();
      expect(tester.widget<NavLayer>(layer).nav.position!.latitude, 49.91);
      expect(identical(tester.widget<QthMap>(find.byType(QthMap)), map0), isTrue, reason: 'only the layer rebuilds');
      expect(camera(tester).center, c0, reason: 'no auto-follow');

      await openMenu(tester);
      expect(find.byIcon(Icons.check_box), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('planner_my_location_toggle')));
      await settle(tester);
      expect(geo.watches.single.cancelled, isTrue);
      expect(layer, findsNothing);
      expect(GetStorage().read<bool>(MyLocationController.storageKey), isFalse);
    });

    testWidgets('resumes on a later visit only when granted; prompt waits for the user', (tester) async {
      await open(tester, fake: FakeGeo(perm: GeoPermission.granted), savedOn: true);
      expect(geo.watches, hasLength(1));
      await open(tester, fake: FakeGeo(perm: GeoPermission.prompt), savedOn: true);
      expect(geo.watches, isEmpty);
      await openMenu(tester);
      expect(find.textContaining('select to resume'), findsOneWidget);
    });

    testWidgets('denied: off with a hint on resume; a denial while on → off + a one-line message', (tester) async {
      await open(tester, fake: FakeGeo(perm: GeoPermission.denied), savedOn: true);
      expect(geo.watches, isEmpty);
      await openMenu(tester);
      expect(find.text('Blocked in this browser\'s site settings'), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await settle(tester);

      await open(tester);
      await tester.tap(find.byKey(const ValueKey('planner_my_location_button')));
      await settle(tester);
      expect(geo.watches, hasLength(1));
      geo.error(GeoErrorKind.denied);
      await settle(tester);
      expect(find.textContaining('Location permission denied'), findsOneWidget);
      expect(geo.watches.single.cancelled, isTrue);
      expect(GetStorage().read<bool>(MyLocationController.storageKey), isFalse);
    });

    testWidgets('go to: the button turns it on and centres on the first fix only; m centres; no position in the address',
        (tester) async {
      await open(tester);
      await tester.tap(find.byKey(const ValueKey('planner_my_location_button')));
      await settle(tester);
      expect(geo.watches, hasLength(1));
      geo.fix(const GeoFix(50.5, 18.5, 20));
      await settle(tester);
      expect(camera(tester).center.latitude, closeTo(50.5, 1e-6));
      expect(camera(tester).zoom, greaterThanOrEqualTo(PlannerTuning.locationGoToZoom));
      geo.fix(const GeoFix(50.6, 18.6, 20)); // no follow
      await settle(tester);
      expect(camera(tester).center.latitude, closeTo(50.5, 1e-6));
      await typeM(tester);
      expect(camera(tester).center.latitude, closeTo(50.6, 1e-6));
      await tester.pump(const Duration(milliseconds: PlannerTuning.cameraSaveDelayMs + 100));
      await settle(tester);
      expect(urls.where((u) => u.contains('50.5') || u.contains('50.6') || u.contains('18.6')), isEmpty,
          reason: '$urls');
      // Moving the map away writes its view again (the check above is not vacuous).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyH, character: 'h');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyH);
      await tester.pump(const Duration(milliseconds: PlannerTuning.cameraSaveDelayMs + 400));
      await settle(tester);
      expect(urls.where((u) => u.startsWith('/map?')), isNotEmpty, reason: '$urls');
    });

    testWidgets('the detail sheet shows bearing / distance from my location', (tester) async {
      tester.binding.platformDispatcher.defaultRouteNameTestValue = '/poi/sota/SP/BZ-005';
      addTearDown(tester.binding.platformDispatcher.clearDefaultRouteNameTestValue);
      await open(tester, fake: FakeGeo(perm: GeoPermission.granted), savedOn: true);
      // The address opened before any fix: no distance row.
      expect(find.textContaining('180°'), findsNothing);
      await tester.tapAt(const Offset(640, 100)); // close the sheet
      await settle(tester);
      geo.fix(const GeoFix(49.6, 20.11139, 10)); // due north of Turbacz, ~6.4 km
      await settle(tester);
      tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'flutter/navigation',
          SystemChannels.navigation.codec.encodeMethodCall(
              const MethodCall('pushRouteInformation', {'location': '/poi/sota/SP/BZ-005', 'state': null})),
          (_) {});
      await settle(tester);
      expect(find.textContaining('180°'), findsOneWidget);
    });

    test('fromHere / position: unchanged without a fix, rebased with one', () {
      final g = FakeGeo();
      final l = MyLocationController(source: g, readOn: () => false, writeOn: (_) {});
      final t = fakeTable([('SP/BZ-005', 'Turbacz', 49.54278, 20.11139)]);
      final r = t.row(0);
      final hit = PoiHit.ref(PoiCategory.sota, r, r.lat, r.lon);
      expect(l.fromHere(hit), same(hit));
      expect(l.position, isNull);
      l.setOn(true);
      g.fix(const GeoFix(49.6, 20.11139, 12));
      final h = l.fromHere(hit);
      expect(h.distKm, closeTo(6.36, 0.05));
      expect(h.bearingDeg.round(), 180);
      expect(l.position!.latitude, 49.6);
      expect(l.position!.accuracy, 12);
      expect(l.position!.altitude, 0, reason: 'no summit-zone estimate from a browser altitude');
      l.dispose();
    });

    testWidgets('insecure page: the menu shows it unavailable with the reason, no button, m does nothing',
        (tester) async {
      await open(tester, fake: FakeGeo(reason: 'needs a secure page (https or localhost)'), savedOn: true);
      expect(find.byKey(const ValueKey('planner_my_location_button')), findsNothing);
      await openMenu(tester);
      expect(find.text('Unavailable: needs a secure page (https or localhost)'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('planner_my_location_toggle')));
      await settle(tester);
      expect(geo.calls, 0);
    });

    testWidgets('help lists "Go to my location" with .', (tester) async {
      await open(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.slash, character: '?');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.slash);
      await settle(tester);
      final row = find.byKey(const ValueKey('help_${Cmd.goToMyLocation}_0'));
      expect(row, findsOneWidget);
      expect(find.descendant(of: row, matching: find.text('.')), findsOneWidget);
      expect(find.text('Go to my location'), findsWidgets);
    });

    testWidgets('night: marker, accuracy disc, button and menu entry are pure red', (tester) async {
      await open(tester, fake: FakeGeo(perm: GeoPermission.granted), savedOn: true, day: false);
      geo.fix(const GeoFix(49.6, 20, 50));
      await tester.pump();
      expect(tester.widget<NavLayer>(layer).dayMode, isFalse);
      final p = Palette.of(false);
      expect(_pureRed(p.mapPosition), isTrue);
      expect(_pureRed(p.mapAccuracy), isTrue);
      final icon = tester.widget<Icon>(
          find.descendant(of: find.byKey(const ValueKey('planner_my_location_button')), matching: find.byType(Icon)));
      expect(_pureRed(icon.color!), isTrue);
      await openMenu(tester);
      final sub = tester.widget<Text>(find.byKey(const ValueKey('planner_my_location_subtitle')));
      expect(_pureRed(sub.style!.color!), isTrue);
    });
  });
}
