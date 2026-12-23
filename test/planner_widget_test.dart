import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/activation_zone.dart';
import 'package:qth_dashboard/map/basemap_layer.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/map/zone_geometry.dart' show commonArea;
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/planner/poi_details.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/widgets/pinned_zones_ui.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/widgets/ref_detail_sheet.dart';
import 'package:qth_dashboard/refdata/basemap.dart';

import 'planner_test_support.dart';
import 'zone_fixtures.dart';

class _Bundle extends CachingAssetBundle {
  final Map<String, Uint8List> files;
  _Bundle(this.files);
  @override
  Future<ByteData> load(String key) async => ByteData.sublistView(files[key]!);
}

BasemapStore _basemap() {
  final bin = encodeBasemap([
    BasemapSourceLayer(kind: BasemapKind.land, minZoom: 0, maxZoom: 255, scale: 10000, features: [
      BasemapSourceFeature([
        [10, 45, 25, 45, 25, 55, 10, 55]
      ]),
    ]),
  ]);
  return BasemapStore(
    bundle: _Bundle({
      'bm/manifest.json': utf8.encode(jsonEncode({
        'files': [
          {'file': 'w.bin', 'minZoom': 0, 'maxZoom': 255}
        ]
      })),
      'bm/w.bin': bin,
    }),
    assetDir: 'bm/',
    decodeInBackground: false,
  );
}

void main() {
  setUpAll(initPlannerStorage);

  late PlannerController controller;
  late FakePlannerData data;

  Future<void> pumpPlanner(WidgetTester tester,
      {ActivationZoneService? zoneService, PinnedZones? pinnedZones, List<(String, String, double, double)> extraSota = const []}) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    clearWaypoints();
    // No network in tests: "Basemap only" (NoTiles + fake bundled basemap).
    await GetStorage().write(PlannerController.tilesKey, PlannerTiles.basemap.name);
    await GetStorage().remove(PlannerController.enabledKey);
    await GetStorage().write(PlannerController.dayModeKey, true);
    await GetStorage().write(PlannerController.viewKey, {'lat': 49.6, 'lon': 20.0, 'zoom': 9.0});
    data = FakePlannerData(
      tables: {
        PoiCategory.sota: fakeTable([
          ('SP/BZ-005', 'Turbacz', 49.54278, 20.11139),
          ('SP/BZ-001', 'Babia Góra', 49.57306, 19.52944),
          ...extraSota,
        ]),
        PoiCategory.gma: fakeTable([('GMA/1', 'Hill', 48.0, 18.0)]),
      },
      cities: {
        PoiCategory.cityLarge: [const City(name: 'Kraków', country: 'PL', lat: 50.06, lon: 19.94)],
      },
      referenceDate: DateTime(2026, 11, 9),
    );
    controller = PlannerController(data: data);
    await tester.pumpWidget(PlannerApp(
        controller: controller,
        basemapStore: _basemap(),
        zoneService: zoneService ?? ActivationZoneService(summits: SummitZones((_) async => null)),
        pinnedZones: pinnedZones ?? PinnedZones(store: MemoryPinStore())));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(controller.anyLoading, isFalse);
  }

  Future<void> settle(WidgetTester tester) => tester.pumpAndSettle();

  testWidgets('layout: map, chips for categories with data, legend with counts, ref date', (tester) async {
    await pumpPlanner(tester);
    expect(find.byType(QthMap), findsOneWidget);
    expect(find.text('QTH Planner'), findsOneWidget);
    for (final c in [PoiCategory.cityLarge, PoiCategory.sota, PoiCategory.gma]) {
      expect(find.byKey(ValueKey('chip_${c.id}')), findsOneWidget);
    }
    expect(find.byKey(const ValueKey('chip_pota')), findsNothing); // no data → no chip
    // Legend: METRO 1, SOTA 2 (default set); GMA off.
    expect(find.text('SOTA'), findsNWidgets(2)); // chip + legend
    expect(find.text('2'), findsOneWidget);
    expect(find.text('GMA'), findsOneWidget); // chip only
    expect(find.textContaining('2026-11-09'), findsOneWidget);
    expect(find.text('Waypoints (0)'), findsOneWidget);

    // Enable a second program: both visible together.
    await tester.tap(find.byKey(const ValueKey('chip_gma')));
    await settle(tester);
    expect(controller.sources.map((s) => s.category),
        [PoiCategory.cityLarge, PoiCategory.sota, PoiCategory.gma]);
    expect(find.text('GMA'), findsNWidgets(2));
  });

  testWidgets('search by reference → details → Add as waypoint', (tester) async {
    await pumpPlanner(tester);
    await tester.enterText(find.byKey(const ValueKey('planner_search')), 'sp/bz-005');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    // The phone's detail sheet (rules, points, link) with "Add as waypoint".
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    expect(find.byType(RefDetailSheet), findsOneWidget);
    expect(find.textContaining('Turbacz'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('poi_add')));
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsNothing); // sheet closed
    expect(find.text('Waypoints (1)'), findsOneWidget);
    expect(find.text('SP/BZ-005 Turbacz'), findsOneWidget);
  });

  testWidgets('selected summit: zone drawn while selected, removed when the selection clears', (tester) async {
    final files = summitFixtureFiles();
    await pumpPlanner(tester,
        zoneService: ActivationZoneService(
            summits: SummitZones((n) async => files[n]),
            parks: ParkBoundaryOnline(isOnline: () async => false, cache: MemoryParkCache())));
    QthMap map() => tester.widget<QthMap>(find.byType(QthMap));
    expect(map().zone, isNull);
    await tester.enterText(find.byKey(const ValueKey('planner_search')), 'sp/bz-005');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    expect(controller.selectedPoi, isNotNull);
    expect(map().zone, isNull, reason: 'SP/BZ-005 has no zone in the fixture: nothing drawn');
    Navigator.of(tester.element(find.byType(PlannerPoiDetails))).pop();
    await settle(tester);

    controller.selectPoi(PoiHit.ref(
        PoiCategory.sota, const HamRef(ref: 'SP/TA-001', name: 'T', lat: 49.2, lon: 19.9), 49.2, 19.9));
    await settle(tester);
    expect(map().zone?.source, ZoneSource.summit);
    expect(find.byType(ActivationZoneLayer), findsOneWidget);
    controller.selectPoi(null);
    await settle(tester);
    expect(map().zone, isNull);
    expect(find.byType(ActivationZoneLayer), findsNothing);
  });

  testWidgets('pin a zone in the details → stays after closing; 2 pins → common area; night pure red', (tester) async {
    final files = summitFixtureFiles();
    final service = ActivationZoneService(
        summits: SummitZones((n) async => files[n]),
        parks: ParkBoundaryOnline(isOnline: () async => false, cache: MemoryParkCache()));
    final pins = PinnedZones(store: MemoryPinStore(), service: service, runner: (z, _) async => commonArea(z));
    await pumpPlanner(tester,
        zoneService: service, pinnedZones: pins, extraSota: [('SP/TA-001', 'Tatra test', 49.2, 19.9)]);
    QthMap map() => tester.widget<QthMap>(find.byType(QthMap));
    await tester.enterText(find.byKey(const ValueKey('planner_search')), 'sp/ta-001');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    expect(map().zone?.source, ZoneSource.summit);
    final sheetList = find.descendant(of: find.byType(RefDetailSheet), matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(find.byKey(const ValueKey('zonePinButton')), 150, scrollable: sheetList);
    await tester.tap(find.byKey(const ValueKey('zonePinButton')));
    await settle(tester);
    expect(pins.pins.single.ref, 'SP/TA-001');
    Navigator.of(tester.element(find.byType(PlannerPoiDetails))).pop();
    await settle(tester);
    expect(controller.selectedPoi, isNull);
    expect(map().zone, isNull);
    expect(map().pinnedZones.single.source, ZoneSource.summit, reason: 'kept after the details close');
    expect(find.byType(ZonesBar), findsOneWidget);

    pins.pin(PoiHit.ref(PoiCategory.bota, const HamRef(ref: 'B/SP-0001', name: 'B', lat: 49.2, lon: 19.9), 49.2, 19.9));
    await settle(tester);
    expect(map().commonArea, isNotEmpty);
    expect(find.textContaining('Common area ≈'), findsOneWidget);
    expect(find.textContaining('from you'), findsNothing, reason: 'no own position on the PC');

    controller.toggleDayMode(); // night
    await settle(tester);
    final c = PinnedZonesLayer.commonColors(false);
    expect(c.fill.g + c.fill.b + c.border.g + c.border.b, 0);
    expect(map().dayMode, isFalse);

    // The list: "Show on map", no Navigate on the PC.
    await tester.tap(find.byKey(const ValueKey('zonesBarOpen')));
    await settle(tester);
    expect(find.byKey(const ValueKey('zonesNavigateCommon')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('zonesShowCommon')));
    await settle(tester);
    expect(find.text('Pinned zones (2 of ${ZoneTuning.maxPinned})'), findsNothing);
    controller.toggleDayMode();
    await settle(tester);
  });

  testWidgets('search by name opens the details; no match shows a message', (tester) async {
    await pumpPlanner(tester);
    await tester.enterText(find.byKey(const ValueKey('planner_search')), 'gora');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsOneWidget); // single hit → details
    expect(controller.selectedPoi?.name, 'Babia Góra');
    Navigator.of(tester.element(find.byType(PlannerPoiDetails))).pop();
    await settle(tester);
    expect(controller.selectedPoi, isNull);
    await tester.enterText(find.byKey(const ValueKey('planner_search')), 'b');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.text('Nothing found in the enabled categories'), findsOneWidget);
  });

  testWidgets('Add mode: click the map places a waypoint; Esc cancels', (tester) async {
    await pumpPlanner(tester);
    await tester.tap(find.byKey(const ValueKey('wpt_add')));
    await settle(tester);
    expect(find.text('Click the map to place a waypoint'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(controller.addMode, isFalse);

    await tester.tap(find.byKey(const ValueKey('wpt_add')));
    await settle(tester);
    final map = tester.getRect(find.byType(QthMap));
    await tester.tapAt(map.center + const Offset(-200, 120));
    await settle(tester);
    expect(controller.addMode, isFalse);
    expect(controller.waypoints, hasLength(1));
    expect(find.text('Waypoints (1)'), findsOneWidget);

    // Right-click adds directly (no Add mode).
    await tester.tapAt(map.center + const Offset(-150, 60),
        buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
    await settle(tester);
    expect(controller.waypoints, hasLength(2));
    // A drag is not a click.
    await tester.dragFrom(map.center + const Offset(-100, 0), const Offset(80, 40));
    await settle(tester);
    expect(controller.waypoints, hasLength(2));
  });

  testWidgets('rename and edit coordinates via the waypoint menu', (tester) async {
    await pumpPlanner(tester);
    final w = controller.addWaypoint(50, 20);
    await settle(tester);

    await tester.tap(find.byTooltip('More'));
    await settle(tester);
    await tester.tap(find.text('Rename'));
    await settle(tester);
    await tester.enterText(find.byKey(const ValueKey('dialog_field')), 'Camp');
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect(find.text('Camp'), findsOneWidget);

    await tester.tap(find.byTooltip('More'));
    await settle(tester);
    await tester.tap(find.text('Edit coordinates'));
    await settle(tester);
    await tester.enterText(find.byKey(const ValueKey('dialog_field')), 'nonsense');
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect(find.text('Not a valid position'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('dialog_field')), 'N49 30.000 E019 15.000');
    await tester.tap(find.text('Save'));
    await settle(tester);
    final moved = controller.waypoints.single;
    expect(moved.id, w.id);
    expect(moved.lat, closeTo(49.5, 1e-9));
    expect(moved.lon, closeTo(19.25, 1e-9));
  });

  testWidgets('reopening restores the saved map view; moving the map saves it', (tester) async {
    await pumpPlanner(tester);
    final map = tester.widget<QthMap>(find.byType(QthMap));
    expect(map.initialCenter.latitude, 49.6);
    expect(map.initialZoom, 9.0);

    await tester.dragFrom(tester.getRect(find.byType(QthMap)).center, const Offset(0, 200));
    await tester.pump(const Duration(seconds: 1));
    final saved = decodePlannerView(GetStorage().read(PlannerController.viewKey))!;
    expect(saved.lat, greaterThan(49.6)); // dragged down → view moved north
    expect(saved.zoom, 9.0);
  });

  testWidgets('night mode toggles and persists', (tester) async {
    await pumpPlanner(tester);
    await tester.tap(find.byTooltip('Night mode (red) (d)'));
    await settle(tester);
    expect(controller.dayMode, isFalse);
    expect(GetStorage().read<bool>(PlannerController.dayModeKey), isFalse);
    expect(find.byTooltip('Day mode (Shift+D)'), findsOneWidget);
  });

  testWidgets('narrow window: panel collapsed by default and can be opened', (tester) async {
    tester.view.physicalSize = const Size(800, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await GetStorage().write(PlannerController.tilesKey, PlannerTiles.basemap.name);
    controller = PlannerController(data: FakePlannerData(tables: {PoiCategory.sota: fakeTable([])}));
    await tester.pumpWidget(PlannerApp(controller: controller, basemapStore: _basemap()));
    await settle(tester);
    expect(find.textContaining('Waypoints ('), findsNothing);
    await tester.tap(find.byTooltip('Show waypoints'));
    await settle(tester);
    expect(find.textContaining('Waypoints ('), findsOneWidget);
  });

  testWidgets('rating filter Favourites: persisted, combined with Show, legend counts the rest as hidden',
      (tester) async {
    final act = ActivationService.instance;
    await act.setFavourite(PoiCategory.sota, 'sp/bz-005', true);
    addTearDown(() async {
      await act.setRatingFilter(PoiRatingFilter.normal);
      await act.setFavourite(PoiCategory.sota, 'SP/BZ-005', false);
    });
    await pumpPlanner(tester);
    QthMap map() => tester.widget<QthMap>(find.byType(QthMap));
    expect(map().activation?.ratingFilter, PoiRatingFilter.normal);
    expect(identical(map().activation?.user, act.user), isTrue);
    expect(find.text('2'), findsOneWidget); // legend SOTA count

    await tester.tap(find.byKey(const ValueKey('planner_rating_filter')));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('ratingFilter_favourites')));
    await settle(tester);
    expect(act.favouritesOnly, isTrue);
    expect(GetStorage().read<String>(ActivationService.ratingFilterKey), 'favourites');
    expect(map().activation?.ratingFilter, PoiRatingFilter.favourites);
    expect(find.text('Show: All'), findsOneWidget, reason: 'the Show menu stays');
    expect(find.text('1 (1 hidden)'), findsOneWidget);
    expect(find.text('0 (1 hidden)'), findsWidgets, reason: 'GMA / Kraków: no favourites');
  });

  testWidgets('avoid rating: Default hides it (legend counts it as hidden), All shows it again', (tester) async {
    final act = ActivationService.instance;
    await act.setAvoided(PoiCategory.sota, 'sp/bz-005', true);
    addTearDown(() async {
      await act.setRatingFilter(PoiRatingFilter.normal);
      await act.setAvoided(PoiCategory.sota, 'SP/BZ-005', false);
    });
    await act.setRatingFilter(PoiRatingFilter.normal);
    await pumpPlanner(tester);
    QthMap map() => tester.widget<QthMap>(find.byType(QthMap));
    expect(map().activation?.ratingFilter, PoiRatingFilter.normal);
    expect(find.text('1 (1 hidden)'), findsOneWidget, reason: 'SOTA: 2 points, the avoided one hidden');

    await tester.tap(find.byKey(const ValueKey('planner_rating_filter')));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('ratingFilter_all')));
    await settle(tester);
    expect(map().activation?.ratingFilter, PoiRatingFilter.all);
    expect(find.text('2'), findsOneWidget, reason: 'All: nothing hidden');
    expect(find.text('1 (1 hidden)'), findsNothing);
  });

  testWidgets('attribution: OSM tiles link to the OSM copyright page; basemap has none', (tester) async {
    await pumpPlanner(tester);
    QthMap map() => tester.widget<QthMap>(find.byType(QthMap));
    expect(map().onAttributionTap, isNull);
    controller.setTiles(PlannerTiles.osm);
    await tester.pump();
    expect(map().onAttributionTap, isNotNull);
    controller.setTiles(PlannerTiles.basemap);
    await tester.pump();
  });

  testWidgets('search finds a POI by its note (single hit → its details with the note)', (tester) async {
    final act = ActivationService.instance;
    await act.setNote(PoiCategory.sota, 'SP/BZ-001', 'Parking at Krowiarki pass');
    addTearDown(() => act.setNote(PoiCategory.sota, 'SP/BZ-001', ''));
    await pumpPlanner(tester);
    await tester.enterText(find.byKey(const ValueKey('planner_search')), 'krowiarki');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.byType(RefDetailSheet), findsOneWidget);
    expect(find.text('SP/BZ-001'), findsWidgets);
    expect(find.text('Parking at Krowiarki pass'), findsOneWidget);
  });

  testWidgets('Show filter: persisted, passed to the map, legend counts hidden POIs', (tester) async {
    final act = ActivationService.instance;
    await GetStorage().remove(ActivationService.filterKey);
    await GetStorage().write(ActivationService.activationsKey, {
      'sota|SP/BZ-005': [dayKey(DateTime.now())],
    });
    act.init();
    addTearDown(() async {
      await act.setFilter(ActivationFilter.all);
      await act.clearActivations(PoiCategory.sota, 'SP/BZ-005');
    });
    await pumpPlanner(tester);
    QthMap map() => tester.widget<QthMap>(find.byType(QthMap));
    expect(map().clusterCellPx, PlannerTuning.clusterCellPx);
    expect(map().activation?.filter, ActivationFilter.all);
    expect(find.text('Show: All'), findsOneWidget);
    expect(find.text('2'), findsOneWidget); // legend SOTA count, nothing hidden

    await tester.tap(find.byKey(const ValueKey('planner_show_menu')));
    await settle(tester);
    // Same labels as the phone's Nearby list.
    for (final f in ActivationFilter.values) {
      expect(find.text(f.label), findsWidgets);
    }
    await tester.tap(find.text(ActivationFilter.notLast12Months.label).last);
    await settle(tester);
    expect(act.filter, ActivationFilter.notLast12Months);
    expect(GetStorage().read<String>(ActivationService.filterKey), ActivationFilter.notLast12Months.id);
    expect(map().activation?.filter, ActivationFilter.notLast12Months);
    expect(identical(map().activation?.log, act.log), isTrue);
    expect(find.text('Show: ${ActivationFilter.notLast12Months.label}'), findsOneWidget);
    expect(find.text('1 (1 hidden)'), findsOneWidget);

    // Marking from the sheet bumps the revision the map is rebuilt with.
    final rev = map().activation!.revision;
    await act.addActivation(PoiCategory.sota, 'SP/BZ-001', DateTime.now());
    await tester.pump();
    expect(map().activation!.revision, greaterThan(rev));
    expect(find.text('0 (2 hidden)'), findsOneWidget);
    await act.clearActivations(PoiCategory.sota, 'SP/BZ-001');

    // A fresh start reads the persisted filter.
    act.init();
    expect(act.filter, ActivationFilter.notLast12Months);
  });

  testWidgets('narrow window with a long Show label lays out without overflow', (tester) async {
    tester.view.physicalSize = const Size(800, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final act = ActivationService.instance;
    await act.setFilter(ActivationFilter.notThisCalendarYear);
    addTearDown(() => act.setFilter(ActivationFilter.all));
    await GetStorage().write(PlannerController.tilesKey, PlannerTiles.basemap.name);
    controller = PlannerController(data: FakePlannerData(tables: {PoiCategory.sota: fakeTable([])}));
    await tester.pumpWidget(PlannerApp(controller: controller, basemapStore: _basemap()));
    await settle(tester);
    expect(find.text('Show: Not this calendar year'), findsNothing, reason: 'icon only when narrow');
    expect(find.byTooltip('Show: Not this calendar year'), findsOneWidget);
    expect(tester.takeException(), isNull);
 
    // Just wide enough for labels: both long labels still fit.
    tester.view.physicalSize = const Size(PlannerTuning.showLabelMinWidth, 700);
    await settle(tester);
    expect(find.text('Show: Not this calendar year'), findsOneWidget);
    expect(find.text(PlannerTiles.basemap.label), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
