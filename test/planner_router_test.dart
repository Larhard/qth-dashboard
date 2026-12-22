import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/planner/planner_router.dart';
import 'package:qth_dashboard/planner/poi_details.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/widgets/bandplan_screen.dart';
import 'package:qth_dashboard/widgets/program_guide_screen.dart';

import 'planner_test_support.dart';

/// A browser history for the planner's router: records what Flutter reports
/// (pushState / replaceState via SystemNavigator.routeInformationUpdated)
/// and plays Back / Forward as the engine does (pushRouteInformation with
/// the entry's state, i.e. popstate).
class FakeBrowser {
  final List<(String, Object?)> entries;
  int index = 0;
  final WidgetTester tester;
  FakeBrowser(this.tester, String initial) : entries = [(initial, null)] {
    tester.binding.platformDispatcher.defaultRouteNameTestValue = initial;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.navigation, (call) async {
      if (call.method == 'routeInformationUpdated') {
        final a = call.arguments as Map;
        final e = (a['uri'] as String, a['state']);
        if (a['replace'] == true) {
          entries[index] = e;
        } else {
          entries.removeRange(index + 1, entries.length);
          entries.add(e);
          index++;
        }
      }
      return null;
    });
    addTearDown(() {
      tester.binding.platformDispatcher.clearDefaultRouteNameTestValue();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.navigation, null);
    });
  }

  String get url => entries[index].$1;
  List<String> get urls => [for (final e in entries) e.$1];

  /// What the planner calls for an in-app close (history.back()).
  void back() => _go(index - 1);
  void forward() => _go(index + 1);

  void _go(int i) {
    if (i < 0 || i >= entries.length) return;
    index = i;
    final (uri, state) = entries[i];
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/navigation',
        SystemChannels.navigation.codec
            .encodeMethodCall(MethodCall('pushRouteInformation', {'location': uri, 'state': state})),
        (_) {});
  }
}

void main() {
  setUpAll(initPlannerStorage);

  late PlannerController controller;
  late FakeBrowser browser;

  /// Frames + the timers between them (category loads wait one 16 ms tick,
  /// the view save / address update 600 ms).
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// The planner opened at [address] (a fresh page load).
  Future<void> open(WidgetTester tester, String address) async {
    await tester.pumpWidget(const SizedBox()); // a new page load, not an update
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    clearWaypoints();
    await GetStorage().write(PlannerController.tilesKey, PlannerTiles.basemap.name);
    await GetStorage().remove(PlannerController.enabledKey);
    await GetStorage().write(PlannerController.dayModeKey, true);
    await GetStorage().write(PlannerController.viewKey, {'lat': 49.6, 'lon': 20.0, 'zoom': 9.0});
    browser = FakeBrowser(tester, address);

    controller = PlannerController(
        data: FakePlannerData(
      tables: {
        PoiCategory.sota: fakeTable([
          ('SP/BZ-005', 'Turbacz', 49.54278, 20.11139),
          ('SP/BZ-001', 'Babia Góra', 49.57306, 19.52944),
        ]),
        PoiCategory.gma: fakeTable([('GMA/1', 'Hill', 48.0, 18.0), ('SP/BZ-005', 'Turbacz (GMA)', 49.54, 20.11)]),
        PoiCategory.bota: fakeTable([('B/SP-0001', 'Bunker', 50.0, 19.0)]),
      },
      cities: {
        PoiCategory.cityLarge: [const City(name: 'Kraków', country: 'PL', lat: 50.06, lon: 19.94)],
      },
    ));
    await tester.pumpWidget(PlannerApp(
        controller: controller,
        basemapStore: fakeBasemapStore(),
        zoneService: ActivationZoneService(summits: SummitZones((_) async => null)),
        pinnedZones: PinnedZones(store: MemoryPinStore()),
        historyBack: () => browser.back));
    await settle(tester);
  }

  QthMap map(WidgetTester t) => t.widget<QthMap>(find.byType(QthMap));

  testWidgets('/ → the map at the saved view; the address stays "/"', (tester) async {
    await open(tester, '/');
    expect(find.byType(QthMap), findsOneWidget);
    expect(map(tester).initialCenter.latitude, 49.6);
    expect(browser.urls, ['/'], reason: 'state attached by replace, no new entry');
  });

  testWidgets('/map?lat&lon&z → the map there (and saved); pans rewrite the address after the debounce', (tester) async {
    await open(tester, '/map?lat=50.1&lon=19.5&z=11');
    expect(map(tester).initialCenter.latitude, 50.1);
    expect(map(tester).initialCenter.longitude, 19.5);
    expect(map(tester).initialZoom, 11);
    expect(GetStorage().read(PlannerController.viewKey), {'lat': 50.1, 'lon': 19.5, 'zoom': 11.0});
    expect(browser.urls, ['/map?lat=50.1&lon=19.5&z=11']);

    // A pan: nothing while it moves / right after; one replace once it rests.
    await tester.drag(find.byType(QthMap), const Offset(-300, 0));
    await tester.pump(const Duration(milliseconds: 300));
    expect(browser.url, '/map?lat=50.1&lon=19.5&z=11');
    await tester.pump(const Duration(milliseconds: 400));
    final after = parsePlannerLocation(Uri.parse(browser.url)) as MapLocation;
    expect(after.lat, closeTo(50.1, 0.01));
    expect(after.lon, greaterThan(19.5), reason: 'dragged left → east');
    expect(after.zoom, 11);
    expect(browser.entries, hasLength(1), reason: 'pans never add history entries');
    await settle(tester);
  });

  testWidgets('a pan from "/" turns the address into /map?…', (tester) async {
    await open(tester, '/');
    await tester.drag(find.byType(QthMap), const Offset(0, 200));
    await settle(tester);
    expect(browser.url, startsWith('/map?lat='));
    expect(browser.entries, hasLength(1));
  });

  testWidgets('/bandplan?band=20m&region=r2 → bandplan, 20 m open, region 2; back arrow, Back / Forward; menu → Bandplan', (tester) async {
    await open(tester, '/bandplan?band=20m&region=r2');
    expect(find.byType(BandplanScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('bandDetail_20m')), findsOneWidget);
    expect(find.byKey(const ValueKey('bandDetail_40m')), findsNothing);
    // Scrolled to the band (the list's header is above, out of view)…
    final list = find.byKey(const ValueKey('bandplanList'));
    expect(tester.getTopLeft(find.byKey(const ValueKey('bandRow_20m'))).dy,
        lessThan(tester.getBottomLeft(list).dy / 2));
    // …which says the region came from the address.
    await tester.scrollUntilVisible(find.byKey(const ValueKey('bandplanReason')), -200,
        scrollable: find.descendant(of: list, matching: find.byType(Scrollable)).first);
    expect(find.textContaining('Region 2 (from the address)'), findsOneWidget);

    // Opened directly: no earlier entry, so the back arrow opens the map (new entry).
    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(find.byType(BandplanScreen), findsNothing);
    expect(browser.urls, ['/bandplan?band=20m&region=r2', '/']);
    // Browser Back → the bandplan again, Forward → the map.
    browser.back();
    await settle(tester);
    expect(find.byType(BandplanScreen), findsOneWidget);
    browser.forward();
    await settle(tester);
    expect(find.byType(BandplanScreen), findsNothing);
    expect(tester.takeException(), isNull);

    // From the menu (same test: the bandplan service caches its loads per
    // test zone): a new entry; the back arrow goes BACK; Forward reopens.
    await open(tester, '/');
    await tester.tap(find.byKey(const ValueKey('planner_more_menu')));
    await settle(tester);
    await tester.tap(find.text('Bandplan'));
    await settle(tester);
    expect(find.byType(BandplanScreen), findsOneWidget);
    expect(find.textContaining('from the map centre'), findsOneWidget);
    expect(browser.urls, ['/', '/bandplan']);

    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(find.byType(BandplanScreen), findsNothing);
    expect(browser.urls, ['/', '/bandplan'], reason: 'history.back(), not a new entry');
    expect(browser.index, 0);

    browser.forward();
    await settle(tester);
    expect(find.byType(BandplanScreen), findsOneWidget);
    // Android / desktop back (the system back button) closes it the same way.
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(BandplanScreen), findsNothing);
    expect(browser.index, 0);
  });

  testWidgets('/guides → list; a program → /guides/sota (entry); back arrow → list', (tester) async {
    await open(tester, '/guides');
    expect(find.byType(ProgramListScreen), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('programGuide_sota')));
    await settle(tester);
    expect(find.text('SOTA guide'), findsOneWidget);
    expect(browser.urls, ['/guides', '/guides/sota']);
    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(find.text('SOTA guide'), findsNothing);
    expect(find.byType(ProgramListScreen), findsOneWidget);
    expect(browser.index, 0);
  });

  testWidgets('/guides/sota opened directly; its back arrow leads to the list', (tester) async {
    await open(tester, '/guides/sota');
    expect(find.text('SOTA guide'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(find.byType(ProgramListScreen), findsOneWidget);
    expect(browser.urls, ['/guides/sota', '/guides']);
  });

  testWidgets('Back into an entry of an earlier page load (another session) starts the list afresh', (tester) async {
    await open(tester, '/');
    browser.entries.insert(0, ('/guides', {'qth': 'earlier', 'n': 3}));
    browser.index = 1;
    browser.back();
    await settle(tester);
    expect(find.byType(ProgramListScreen), findsOneWidget);
    // Not this session's entry: the back arrow opens the parent (new entry).
    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(find.byType(ProgramListScreen), findsNothing);
    expect(browser.urls, ['/guides', '/']);
    expect(browser.index, 1);
  });

  testWidgets('/poi/sota/SP/BZ-005 → centred, details open; closing → "/"; Back reopens it', (tester) async {
    await open(tester, '/poi/sota/SP/BZ-005');
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    expect(find.textContaining('Turbacz'), findsWidgets);
    expect(controller.selectedPoi?.ref?.ref, 'SP/BZ-005');
    expect(controller.selectedPoi?.category, PoiCategory.sota);
    Navigator.of(tester.element(find.byType(PlannerPoiDetails))).pop();
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsNothing);
    expect(browser.urls, ['/poi/sota/SP/BZ-005', '/']);
    browser.back();
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    browser.forward();
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsNothing, reason: 'Forward to the map closes the details');
  });

  testWidgets('/poi/GMA/sp/bz-005: that program (switched on), letter case ignored, address kept', (tester) async {
    await open(tester, '/poi/GMA/sp/bz-005');
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    expect(controller.selectedPoi?.category, PoiCategory.gma);
    expect(controller.selectedPoi?.ref?.name, 'Turbacz (GMA)');
    expect(controller.isEnabled(PoiCategory.gma), isTrue);
    expect(browser.urls, ['/poi/GMA/sp/bz-005'], reason: 'already a full address: not rewritten');
  });

  testWidgets('/poi/<ref> in ONE program (even a hidden one) → opened, address rewritten to /poi/<program>/<ref>',
      (tester) async {
    await open(tester, '/poi/b/sp-0001'); // BOTA is not shown by default
    expect(find.byKey(const ValueKey('poi_program_chooser')), findsNothing);
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    expect(controller.selectedPoi?.category, PoiCategory.bota);
    expect(controller.isEnabled(PoiCategory.bota), isTrue);
    expect(browser.urls, ['/poi/bota/B/SP-0001'], reason: 'replaceState, no new entry');
    expect(controller.isEnabled(PoiCategory.gma), isFalse, reason: 'looked in, not left switched on');
  });

  testWidgets('/poi/<ref> in SEVERAL programs → the user picks (never guessed); dismiss → map', (tester) async {
    await open(tester, '/poi/SP/BZ-005'); // SOTA and GMA
    expect(find.byKey(const ValueKey('poi_program_chooser')), findsOneWidget);
    expect(find.byType(PlannerPoiDetails), findsNothing);
    expect(find.byKey(const ValueKey('poi_program_sota')), findsOneWidget);
    expect(find.byKey(const ValueKey('poi_program_gma')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('poi_program_gma')));
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    expect(controller.selectedPoi?.category, PoiCategory.gma);
    expect(controller.isEnabled(PoiCategory.gma), isTrue);
    expect(browser.urls, ['/poi/gma/SP/BZ-005']);

    await open(tester, '/poi/sp/bz-005');
    expect(find.byKey(const ValueKey('poi_program_chooser')), findsOneWidget);
    Navigator.of(tester.element(find.byKey(const ValueKey('poi_program_chooser')))).pop();
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsNothing);
    expect(browser.urls, ['/']);
  });

  testWidgets('unknown reference / program without data / unknown program → the map + a note', (tester) async {
    await open(tester, '/poi/XX/NOPE-1');
    expect(find.byType(PlannerPoiDetails), findsNothing);
    expect(find.text('Reference XX/NOPE-1 not found'), findsOneWidget);
    expect(browser.urls, ['/']);
    for (final c in [PoiCategory.gma, PoiCategory.bota]) {
      expect(controller.isEnabled(c), isFalse, reason: '${c.id}: looked in, not left switched on');
    }

    await open(tester, '/poi/hema/SP/BZ-005'); // no HEMA data in this build
    expect(find.byType(PlannerPoiDetails), findsNothing);
    expect(find.text('Reference SP/BZ-005 not found in HEMA'), findsOneWidget);
    expect(browser.urls, ['/']);

    await open(tester, '/poi/nope/SP/BZ-005'); // "nope/SP/BZ-005" as a code
    expect(find.text('Reference nope/SP/BZ-005 not found'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unknown address → the map + "Unknown address", address "/"', (tester) async {
    await open(tester, '/nope/x');
    expect(find.byType(QthMap), findsOneWidget);
    expect(find.text('Unknown address: /nope/x'), findsOneWidget);
    expect(browser.urls, ['/']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('search: typed → /search?q= entry; single hit → /poi entry; Back → search, Back → map', (tester) async {
    await open(tester, '/');
    await tester.enterText(find.byKey(const ValueKey('planner_search')), 'sp/bz-005');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    expect(browser.urls, ['/', '/search?q=sp%2Fbz-005', '/poi/sota/SP/BZ-005']);
    browser.back();
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsNothing);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('planner_search'))).controller!.text, 'sp/bz-005');
    browser.back();
    await settle(tester);
    expect(browser.index, 0);
    expect(find.byType(PlannerPoiDetails), findsNothing);
    // In-app close of the details goes back too (no new entry).
    browser.forward();
    browser.forward();
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    Navigator.of(tester.element(find.byType(PlannerPoiDetails))).pop();
    await settle(tester);
    expect(browser.index, 1);
    expect(browser.entries, hasLength(3));
  });

  testWidgets('/search?q=Babia → the box has the query and its result is shown', (tester) async {
    await open(tester, '/search?q=Babia');
    expect(tester.widget<TextField>(find.byKey(const ValueKey('planner_search'))).controller!.text, 'Babia');
    expect(find.byType(PlannerPoiDetails), findsOneWidget, reason: 'one hit → its details');
    expect(controller.selectedPoi?.ref?.ref, 'SP/BZ-001');
  });

  test('the phone app never reaches the router, the browser history or the path strategy', () {
    final seen = <String>{};
    final directive = RegExp(r'''^\s*(?:import|export)\s+'([^']+)'((?:\s+if\s*\([^)]*\)\s*'[^']+')*)''', multiLine: true);
    final ioBranch = RegExp(r"if\s*\(\s*dart\.library\.io\s*\)\s*'([^']+)'");
    final targets = <String>{};
    void visit(String path, {required bool io}) {
      final norm = File(path).absolute.uri.normalizePath().toFilePath();
      if (!seen.add(norm)) return;
      for (final m in directive.allMatches(File(norm).readAsStringSync())) {
        var t = m.group(1)!;
        if (io) t = ioBranch.firstMatch(m.group(2) ?? '')?.group(1) ?? t;
        targets.add(t);
        String? next;
        if (t.startsWith('package:qth_dashboard/')) {
          next = 'lib/${t.substring('package:qth_dashboard/'.length)}';
        } else if (!t.contains(':')) {
          next = File(norm).parent.uri.resolve(t).toFilePath();
        }
        if (next != null && File(next).existsSync()) visit(next, io: io);
      }
    }

    visit('lib/main.dart', io: true);
    final files = seen.map((f) => f.replaceAll('\\', '/'));
    expect(files.where((f) => f.contains('lib/planner/')), isEmpty);
    expect(targets.where((t) => t.startsWith('package:flutter_web_plugins') || t.startsWith('package:web/')), isEmpty);

    seen.clear();
    targets.clear();
    visit('lib/main_planner.dart', io: false);
    final planner = seen.map((f) => f.replaceAll('\\', '/'));
    expect(planner.any((f) => f.endsWith('lib/planner/planner_history_web.dart')), isTrue);
    expect(planner.any((f) => f.endsWith('lib/planner/planner_history_io.dart')), isFalse);
    expect(targets.contains('package:flutter_web_plugins/url_strategy.dart'), isTrue);
    // The route model stays pure Dart.
    expect(File('lib/planner/planner_routes.dart').readAsStringSync().contains("import 'package:flutter"), isFalse);
  });
}
