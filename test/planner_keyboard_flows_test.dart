// Keyboard sequences a fast typist sends, end to end in the planner shell:
// at most one frame between keys (a browser may give none at all when no
// frame is scheduled — those cases send keys with no pump in between).
// Every flow checks that its keys stayed in the open UI (no map pan).
import 'dart:io';

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart' show MapCamera;
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/map/search_area_layer.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/planner/planner_widgets.dart';
import 'package:qth_dashboard/planner/poi_details.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/bandplan_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/services/program_guide_service.dart';
import 'package:qth_dashboard/widgets/bandplan_screen.dart';
import 'package:qth_dashboard/widgets/program_guide_screen.dart';

import 'planner_keyboard_test.dart' show press, type;
import 'planner_test_support.dart';

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

FocusNode? get focused => FocusManager.instance.primaryFocus;

/// Enter as a browser delivers it in a text field: the key event, then (if
/// the field still has the text input) its text input action.
Future<void> enterKey(WidgetTester t) async {
  await t.sendKeyEvent(LogicalKeyboardKey.enter);
  if (t.testTextInput.hasAnyClients) await t.testTextInput.receiveAction(TextInputAction.search);
  await t.pump();
}

Future<void> ctrl(WidgetTester t, LogicalKeyboardKey k) async {
  await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await t.sendKeyEvent(k);
  await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await t.pump();
}

void main() {
  setUpAll(initPlannerStorage);

  late PlannerController controller;

  Future<void> open(WidgetTester tester, {Size size = const Size(1280, 800), String? address, bool bar = false}) async {
    await tester.pumpWidget(const SizedBox());
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    if (address != null) {
      tester.binding.platformDispatcher.defaultRouteNameTestValue = address;
      addTearDown(tester.binding.platformDispatcher.clearDefaultRouteNameTestValue);
    }
    clearWaypoints();
    await GetStorage().write(PlannerController.tilesKey, PlannerTiles.basemap.name);
    await GetStorage().remove(PlannerController.enabledKey);
    await GetStorage().remove('planner_palette_recent');
    await GetStorage().remove(PlannerController.barKey);
    await GetStorage().write(PlannerController.dayModeKey, true);
    await GetStorage().write(PlannerController.viewKey, {'lat': 49.6, 'lon': 20.0, 'zoom': 9.0});
    final data = FakePlannerData(tables: {
      PoiCategory.sota: fakeTable([
        ('SP/MA-001', 'Krakowska Góra', 49.70, 19.80),
        ('SP/MA-002', 'Kopiec Kraków', 50.04, 19.89),
        ('SP/BZ-005', 'Turbacz', 49.54278, 20.11139),
      ]),
      PoiCategory.gma: fakeTable([('SP/BZ-005', 'Turbacz (GMA)', 49.54, 20.11)]),
      PoiCategory.wwff: fakeTable([('SPFF-0001', 'Babia Góra NP', 49.57, 19.53)]),
      PoiCategory.pota: fakeTable([('PL-0001', 'Babia Góra Park', 49.57, 19.53)]),
      if (bar) PoiCategory.port: fakeTable([('P1', 'Marina', 54.4, 18.6)]),
      if (bar) PoiCategory.playground: fakeTable([('K1', 'Plac zabaw', 50.0, 19.9)]),
    }, cities: {
      PoiCategory.cityLarge: [const City(name: 'Kraków', country: 'PL', lat: 50.06, lon: 19.94)],
      if (bar) PoiCategory.cityLocal: [const City(name: 'Zakopane', country: 'PL', lat: 49.3, lon: 19.95)],
    });
    controller = PlannerController(data: data);
    await tester.pumpWidget(PlannerApp(
      controller: controller,
      basemapStore: fakeBasemapStore(),
      zoneService: ActivationZoneService(summits: SummitZones((_) async => null)),
      pinnedZones: PinnedZones(store: MemoryPinStore()),
    ));
    await settle(tester);
  }

  MapCamera camera(WidgetTester t) => t.widget<QthMap>(find.byType(QthMap, skipOffstage: false)).controller!.camera;
  PlannerSearchBoxState box(WidgetTester t) => t.state<PlannerSearchBoxState>(find.byType(PlannerSearchBox));
  EditableText searchField(WidgetTester t) => t.widget<EditableText>(
      find.descendant(of: find.byKey(const ValueKey('planner_search')), matching: find.byType(EditableText)));

  /// The title of result row [i].
  String rowTitle(WidgetTester t, int i) =>
      t.widget<Text>(find.descendant(of: find.byKey(ValueKey('search_result_$i')), matching: find.byType(Text)).first).data!;

  group('search', () {
    testWidgets('clicking results one after another: each centres the map and opens its details, the list stays',
        (tester) async {
      await open(tester);
      await type(tester, '/');
      tester.testTextInput.enterText('kraków');
      await tester.pump();
      await enterKey(tester);
      await tester.pump();
      final second = rowTitle(tester, 1);
      await tester.tap(find.byKey(const ValueKey('search_result_0')));
      await settle(tester);
      expect(find.byKey(const ValueKey('poi_details_nonmodal')), findsOneWidget);
      final c0 = camera(tester).center;
      await tester.tap(find.byKey(const ValueKey('search_result_1')));
      await settle(tester);
      expect(find.byKey(const ValueKey('poi_details_nonmodal')), findsOneWidget, reason: 'replaced, not stacked');
      expect(controller.selectedPoi!.label, contains(second.split(' ').last));
      expect(camera(tester).center, isNot(c0), reason: 'centred on the second');
      expect(find.byKey(const ValueKey('search_result_2')), findsOneWidget, reason: 'the list stays');
      // Esc: the details first, the list still there.
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byKey(const ValueKey('poi_details_nonmodal')), findsNothing);
      expect(find.byKey(const ValueKey('search_result_0')), findsOneWidget);
    });

    testWidgets('/kraków Enter ↓ Enter opens the first result (fly-to + details), the map never pans; Esc, ↓ Enter '
        'opens the next; Esc: highlight, then the results', (tester) async {
      await open(tester);
      await type(tester, '/');
      expect(searchField(tester).focusNode.hasFocus, isTrue, reason: '/ focuses the field at once');
      tester.testTextInput.enterText('kraków');
      await tester.pump();
      await enterKey(tester);
      await tester.pump();
      expect(find.byKey(const ValueKey('search_result_2')), findsOneWidget, reason: 'three results listed');
      final first = rowTitle(tester, 0), second = rowTitle(tester, 1);
      final before = camera(tester).center;
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(box(tester).hasSelection, isTrue, reason: '↓ highlighted the first result (not a pan)');
      await press(tester, LogicalKeyboardKey.enter);
      await settle(tester);
      expect(find.byType(PlannerPoiDetails), findsOneWidget, reason: 'Enter opened its details');
      expect(controller.selectedPoi!.label, contains(first.split(' ').last));
      expect(camera(tester).center, isNot(before));
      // Flew to it: centred in the part of the map above the details sheet
      // (non-modal, the result list stays usable).
      final cam = camera(tester);
      final at = cam.latLngToScreenOffset(LatLng(controller.selectedPoi!.lat, controller.selectedPoi!.lon));
      expect(at.dx, closeTo(cam.nonRotatedSize.width / 2, 2), reason: 'flew to it');
      expect(at.dy, closeTo(cam.nonRotatedSize.height * (1 - 0.45) / 2, 2), reason: 'above the sheet');
      expect(find.byKey(const ValueKey('poi_details_nonmodal')), findsOneWidget);
      expect(find.byKey(const ValueKey('search_result_1')), findsOneWidget, reason: 'the list stays');
      // Details closed: ↓ Enter opens the next result.
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byType(PlannerPoiDetails), findsNothing);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.enter);
      await settle(tester);
      expect(find.byType(PlannerPoiDetails), findsOneWidget);
      expect(controller.selectedPoi!.label, contains(second.split(' ').last));
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
      // Esc on the map: the highlight, then the results.
      await press(tester, LogicalKeyboardKey.escape);
      await tester.pump();
      expect(box(tester).hasSelection, isFalse);
      expect(box(tester).hasResults, isTrue);
      final c0 = camera(tester).center;
      await press(tester, LogicalKeyboardKey.escape);
      await tester.pump();
      expect(box(tester).hasResults, isFalse);
      // With no results, ↓ pans again.
      await press(tester, LogicalKeyboardKey.arrowDown);
      await settle(tester);
      expect(camera(tester).center, isNot(c0));
    });

    testWidgets('↓ / ↑ / Ctrl+N / Ctrl+P on the map move the highlight (no pan); h j k l still pan; Ctrl+K is the '
        'palette', (tester) async {
      await open(tester);
      await type(tester, '/');
      tester.testTextInput.enterText('krak');
      await tester.pump();
      await enterKey(tester);
      await settle(tester);
      expect(searchField(tester).focusNode.hasFocus, isFalse, reason: 'Enter hands the keyboard to the map');
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await ctrl(tester, LogicalKeyboardKey.keyN);
      await press(tester, LogicalKeyboardKey.arrowUp);
      await ctrl(tester, LogicalKeyboardKey.keyP);
      await settle(tester);
      final c0 = camera(tester).center;
      expect(c0.latitude, closeTo(_titleLat(rowTitle(tester, 0)), 1e-3), reason: 'centred on the first, not panned');
      await type(tester, 'j');
      await settle(tester);
      expect(camera(tester).center, isNot(c0), reason: 'j pans');
      await ctrl(tester, LogicalKeyboardKey.keyK);
      await settle(tester);
      expect(find.byKey(const ValueKey('planner_palette')), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
    });

    testWidgets('back in the field (/): ↓ Enter opens a result; Esc clears the highlight, Esc leaves the field and n '
        'still cycles', (tester) async {
      await open(tester);
      await type(tester, '/');
      tester.testTextInput.enterText('krak');
      await tester.pump();
      await enterKey(tester);
      await settle(tester);
      await type(tester, '/');
      expect(searchField(tester).focusNode.hasFocus, isTrue);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(box(tester).hasSelection, isTrue);
      await press(tester, LogicalKeyboardKey.escape);
      expect(box(tester).hasSelection, isFalse);
      expect(searchField(tester).focusNode.hasFocus, isTrue, reason: 'the first Esc only cleared the highlight');
      await press(tester, LogicalKeyboardKey.escape);
      await tester.pump();
      expect(searchField(tester).focusNode.hasFocus, isFalse);
      expect(box(tester).hasResults, isTrue);
      await type(tester, 'n');
      await type(tester, 'n');
      await settle(tester);
      expect(camera(tester).center.latitude, closeTo(_titleLat(rowTitle(tester, 1)), 1e-3));
      await type(tester, '/');
      await ctrl(tester, LogicalKeyboardKey.keyJ);
      await enterKey(tester);
      await settle(tester);
      expect(find.byType(PlannerPoiDetails), findsOneWidget, reason: 'Ctrl+J then Enter in the field opens it');
      expect(controller.selectedPoi!.lat, closeTo(_titleLat(rowTitle(tester, 2)), 1e-3));
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
    });

    testWidgets('one result: Enter opens it directly', (tester) async {
      await open(tester);
      await type(tester, '/');
      tester.testTextInput.enterText('Kopiec');
      await tester.pump();
      await enterKey(tester);
      await settle(tester);
      expect(find.byType(PlannerPoiDetails), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
    });

    testWidgets('a locator: its square drawn and fitted, every format to copy, Add as waypoint; '
        'cleared with the search', (tester) async {
      await open(tester);
      await type(tester, '/');
      tester.testTextInput.enterText('jo90xb');
      await tester.pump();
      await enterKey(tester);
      await settle(tester);
      final layer = tester.widget<SearchAreaLayer>(find.byType(SearchAreaLayer));
      final a = layer.area;
      expect(a.label, 'JO90xb');
      final vb = camera(tester).visibleBounds;
      expect(vb.south <= a.south && vb.north >= a.north && vb.west <= a.west && vb.east >= a.east, isTrue,
          reason: 'the whole subsquare in view');
      expect(camera(tester).zoom, greaterThan(10), reason: 'fitted to ~6 × 5 km');
      expect(find.byKey(const ValueKey('plannerPositionTitle')), findsOneWidget);
      expect(find.textContaining('5′ × 2.5′'), findsWidgets);
      for (final k in ['Lat, lon', 'Locator', 'Locator (10)', 'MGRS', 'Degrees', 'Deg min', 'Deg min sec']) {
        expect(find.byKey(ValueKey('positionRow_$k')), findsOneWidget, reason: k);
      }
      await tester.tap(find.byKey(const ValueKey('plannerPositionAdd')));
      await settle(tester);
      expect(controller.waypoints.single.name, 'JO90xb');
      expect(controller.waypoints.single.lat, closeTo(a.lat, 1e-9));
      // Clearing the search removes the area.
      box(tester).clear();
      await settle(tester);
      expect(find.byType(SearchAreaLayer), findsNothing);
    });

    testWidgets('coarse coordinates: the area of their precision (one result opens at once)', (tester) async {
      await open(tester);
      await type(tester, '/');
      tester.testTextInput.enterText('49.5 N 20.1 E');
      await tester.pump();
      await enterKey(tester);
      await settle(tester);
      expect(find.byType(SearchAreaLayer), findsOneWidget);
      expect(tester.widget<SearchAreaLayer>(find.byType(SearchAreaLayer)).area.precision, '±0.05°');
    });
  });

  group('palette', () {
    testWidgets(': typed right away, Enter (key + text action) runs the command once', (tester) async {
      await open(tester);
      await type(tester, ':');
      expect(focused?.debugLabel, 'palette', reason: 'the field has the keyboard one frame after :');
      tester.testTextInput.enterText('night');
      await tester.pump();
      await enterKey(tester);
      await settle(tester);
      expect(find.byKey(const ValueKey('planner_palette')), findsNothing);
      expect(controller.dayMode, isFalse, reason: 'ran once (twice would not toggle back with d anyway)');
      await type(tester, ':');
      tester.testTextInput.enterText('day');
      await tester.pump();
      await enterKey(tester);
      await settle(tester);
      expect(controller.dayMode, isTrue);
    });

    testWidgets(': ↓ ↓ Enter runs the third row; the map keys work after', (tester) async {
      await open(tester);
      final c0 = camera(tester).center;
      await type(tester, ':');
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(find.byKey(const ValueKey('planner_palette')), findsOneWidget);
      final third = tester.widget<Text>(find
              .descendant(of: find.byKey(const ValueKey('palette_row_2')), matching: find.byType(Text))
              .first)
          .data;
      expect(third, isNotNull);
      await press(tester, LogicalKeyboardKey.enter);
      await settle(tester);
      expect(find.byKey(const ValueKey('planner_palette')), findsNothing);
      expect(camera(tester).center, c0, reason: 'no arrow reached the map');
      // Close whatever it opened.
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
    });
  });

  group('program picker', () {
    testWidgets('p, type at once (no /), ↓ Space toggles, Enter closes; Esc clears the filter, then closes',
        (tester) async {
      await open(tester);
      final c0 = camera(tester).center;
      await type(tester, 'p');
      expect(focused?.debugLabel, 'program filter', reason: 'typing filters at once');
      tester.testTextInput.enterText('ba'); // Babia (WWFF, POTA, …) — fuzzy
      await tester.pump();
      tester.testTextInput.enterText('wwff');
      await tester.pump();
      final on = controller.isEnabled(PoiCategory.wwff);
      await press(tester, LogicalKeyboardKey.arrowDown); // one row only: stays on it
      await type(tester, ' ');
      expect(controller.isEnabled(PoiCategory.wwff), !on);
      await press(tester, LogicalKeyboardKey.enter);
      await settle(tester);
      expect(find.byKey(const ValueKey('planner_program_picker')), findsNothing);
      expect(camera(tester).center, c0);

      await type(tester, 'p');
      tester.testTextInput.enterText('zzz');
      await tester.pump();
      await press(tester, LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(const ValueKey('planner_program_picker')), findsOneWidget, reason: 'Esc cleared the filter');
      expect(tester.widget<EditableText>(find.descendant(
              of: find.byKey(const ValueKey('picker_field')), matching: find.byType(EditableText))).controller.text,
          isEmpty);
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byKey(const ValueKey('planner_program_picker')), findsNothing);
    });

    testWidgets('Ctrl+A all listed on, Ctrl+D all listed off, Ctrl+O only this; the footer shows the keys',
        (tester) async {
      await open(tester);
      await type(tester, 'p');
      expect(find.byKey(const ValueKey('picker_keys_hint')), findsOneWidget);
      await ctrl(tester, LogicalKeyboardKey.keyA);
      expect(controller.categories.every(controller.isEnabled), isTrue);
      await ctrl(tester, LogicalKeyboardKey.keyD);
      expect(controller.enabledSet, isEmpty);
      tester.testTextInput.enterText('gma');
      await tester.pump();
      await ctrl(tester, LogicalKeyboardKey.keyO);
      expect(controller.enabledSet, {PoiCategory.gma});
      await press(tester, LogicalKeyboardKey.escape);
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
    });

    testWidgets('phone Programs sheet: a typed letter starts the filter; ↓ Space toggles; Esc clears, Esc closes',
        (tester) async {
      await open(tester, size: const Size(400, 800));
      await tester.tap(find.byKey(const ValueKey('planner_programs_button')));
      await settle(tester);
      final sheet = find.byKey(const ValueKey('planner_programs_sheet'));
      expect(sheet, findsOneWidget);
      // 6 programs here: no filter field (it shows from 9); ↓ Space works.
      final second = controller.categories[1];
      final on = controller.isEnabled(second);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await type(tester, ' ');
      expect(controller.isEnabled(second), !on, reason: 'first ↓ selects the first row, second ↓ the second');
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
      expect(sheet, findsNothing);
    });
  });

  group('waypoints, menu, add mode', () {
    testWidgets('W ↓ with no frame in between: the list moves, the map does not pan; Enter flies, Esc back', (tester) async {
      await open(tester);
      controller.addWaypoint(49.5, 20.0, name: 'A');
      controller.addWaypoint(49.6, 20.1, name: 'B');
      controller.addWaypoint(49.7, 20.2, name: 'C');
      controller.selectWaypoint(null);
      await settle(tester);
      final c0 = camera(tester).center;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyW, character: 'W');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyW);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyJ, character: 'j');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyJ);
      await tester.pump();
      expect(focused?.debugLabel, 'waypoint ${controller.waypoints[2].id}', reason: 'W ↓ j: the third');
      await settle(tester);
      expect(camera(tester).center, c0, reason: 'no pan');
      await press(tester, LogicalKeyboardKey.enter);
      await settle(tester);
      expect(controller.selectedWaypointId, controller.waypoints[2].id);
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
      expect(focused?.debugLabel, 'planner map');
    });

    testWidgets('m opens the menu (j / ↓ move, no pan), Enter picks; Esc closes the dialog back to the map; . is '
        'my location', (tester) async {
      await open(tester);
      final c0 = camera(tester).center;
      await type(tester, 'm');
      expect(find.text('Keyboard shortcuts'), findsOneWidget, reason: 'm = menu');
      // j down to "Keyboard shortcuts".
      bool onShortcuts() =>
          Focus.maybeOf(tester.element(find.text('Keyboard shortcuts')))?.hasPrimaryFocus ?? false;
      for (var i = 0; i < 20 && !onShortcuts(); i++) {
        await type(tester, 'j');
      }
      expect(onShortcuts(), isTrue);
      await press(tester, LogicalKeyboardKey.enter);
      await settle(tester);
      expect(find.byKey(const ValueKey('planner_help')), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byKey(const ValueKey('planner_help')), findsNothing);
      expect(camera(tester).center, c0, reason: 'j / ↓ in the menu never panned');
      await type(tester, 'd');
      await settle(tester);
      expect(controller.dayMode, isFalse, reason: 'the map has the keys again');
      await type(tester, 'D');
      await settle(tester);
      // . (go to my location) is covered in planner_my_location_test.dart
      // (it needs the browser's geolocation).
    });

    testWidgets('add mode: a, arrows pan, Enter places at the centre', (tester) async {
      await open(tester);
      await type(tester, 'a');
      final c0 = camera(tester).center;
      await press(tester, LogicalKeyboardKey.arrowRight);
      await settle(tester);
      final c1 = camera(tester).center;
      expect(c1, isNot(c0), reason: 'arrows pan in add mode');
      await press(tester, LogicalKeyboardKey.enter);
      await settle(tester);
      expect(controller.waypoints.single.lon, closeTo(c1.longitude, 1e-6));
      expect(controller.addMode, isFalse);
    });

    testWidgets('the /poi program chooser: ↓ Enter picks the second', (tester) async {
      await open(tester, address: '/poi/SP/BZ-005');
      expect(find.byKey(const ValueKey('poi_program_chooser')), findsOneWidget);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.enter);
      await settle(tester);
      expect(find.byType(PlannerPoiDetails), findsOneWidget);
      expect(controller.isEnabled(PoiCategory.gma), isTrue);
    });
  });

  group('screens', () {
    BandplanService bandplan() =>
        BandplanService(store: MemoryGuideStore(), loadText: (p) async => File(p).readAsStringSync());

    Future<BandplanService> openBandplan(WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final svc = bandplan();
      await tester.pumpWidget(MaterialApp(home: BandplanScreen(dayMode: true, service: svc, lat: 50.06, lon: 19.94)));
      return svc;
    }

    testWidgets('bandplan as a list: the first band highlighted; ↓ ↓ (typed while it loads) Enter opens the third; '
        'h / Esc close it', (tester) async {
      final svc = await openBandplan(tester);
      // Keys before the plan is in: kept.
      await press(tester, LogicalKeyboardKey.arrowDown);
      await type(tester, 'j');
      await tester.pumpAndSettle();
      final bands = (await svc.resolve(lat: 50.06, lon: 19.94)).view.availableBands;
      expect(focused?.debugLabel, 'band ${bands[2].id}', reason: 'first band highlighted, ↓ j: the third');
      await press(tester, LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('bandDetail_${bands[2].id}')), findsOneWidget);
      await type(tester, 'h');
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('bandDetail_${bands[2].id}')), findsNothing);
      await type(tester, 'l');
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('bandDetail_${bands[2].id}')), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('bandDetail_${bands[2].id}')), findsNothing);
      // ↑ back, and the field is never reached by arrows.
      await press(tester, LogicalKeyboardKey.arrowUp);
      await press(tester, LogicalKeyboardKey.arrowUp);
      await press(tester, LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(focused?.debugLabel, 'band ${bands[0].id}');
    });

    testWidgets('bandplan: in an open band ↓ scrolls its detail, then goes on to the next band (opened)',
        (tester) async {
      final svc = await openBandplan(tester);
      tester.view.physicalSize = const Size(800, 300); // details taller than the view
      await tester.pumpAndSettle();
      final bands = (await svc.resolve(lat: 50.06, lon: 19.94)).view.availableBands;
      await press(tester, LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('bandDetail_${bands[0].id}'), skipOffstage: false), findsOneWidget);
      ScrollPosition pos() => tester
          .state<ScrollableState>(
              find.descendant(of: find.byKey(const ValueKey('bandplanList')), matching: find.byType(Scrollable)).first)
          .position;
      final p0 = pos().pixels;
      await press(tester, LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(pos().pixels, greaterThan(p0), reason: 'scrolled within the open band');
      expect(focused?.debugLabel, 'band ${bands[0].id}', reason: 'still on it');
      for (var i = 0; i < 40 && focused?.debugLabel == 'band ${bands[0].id}'; i++) {
        await press(tester, LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(focused?.debugLabel, 'band ${bands[1].id}', reason: 'never stuck: on to the next band');
      expect(find.byKey(ValueKey('bandDetail_${bands[1].id}'), skipOffstage: false), findsOneWidget, reason: 'reading on: it opened');
      expect(find.byKey(ValueKey('bandDetail_${bands[0].id}'), skipOffstage: false), findsNothing);
    });

    testWidgets('bandplan: / 14.2 Enter → the 20 m band highlighted and open; ↓ goes on from it', (tester) async {
      final svc = await openBandplan(tester);
      await tester.pumpAndSettle();
      final bands = (await svc.resolve(lat: 50.06, lon: 19.94)).view.availableBands;
      final at = bands.indexWhere((b) => b.fromHz <= 14200000 && b.toHz >= 14200000);
      expect(at, greaterThanOrEqualTo(0));
      await type(tester, '/');
      tester.testTextInput.enterText('14.2');
      await tester.pump();
      await enterKey(tester);
      await tester.pumpAndSettle();
      expect(focused?.debugLabel, 'band ${bands[at].id}');
      expect(find.byKey(ValueKey('bandDetail_${bands[at].id}')), findsOneWidget);
      await type(tester, 'h');
      await type(tester, 'j');
      await tester.pumpAndSettle();
      expect(focused?.debugLabel, 'band ${bands[at + 1].id}');
    });

    Future<List<PoiCategory>> openGuides(WidgetTester tester, {ValueChanged<PoiCategory>? onOpen}) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final svc = ProgramGuideService(
          store: MemoryGuideStore(), loadText: () async => File('assets/guides/program_guides.json').readAsStringSync());
      await tester.pumpWidget(MaterialApp(home: ProgramListScreen(dayMode: true, service: svc, onOpen: onOpen)));
      await tester.pumpAndSettle();
      return [for (final g in (await svc.load()).ordered) if (g.category case final c?) c];
    }

    testWidgets('guides: the first ↓ highlights the first program; ↓ Enter opens the second', (tester) async {
      final opened = <PoiCategory>[];
      final order = await openGuides(tester, onOpen: opened.add);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(focused?.debugLabel, 'guide ${order[1].id}');
      await press(tester, LogicalKeyboardKey.enter);
      expect(opened, [order[1]]);
    });

    testWidgets('guides: typing filters at once (w w f Enter → WWFF); Esc clears, the field shows no keyboard by '
        'itself', (tester) async {
      final opened = <PoiCategory>[];
      await openGuides(tester, onOpen: opened.add);
      final field = find.byKey(const ValueKey('programGuideFilter'));
      expect(field, findsOneWidget, reason: 'a visible filter field (phone too)');
      EditableText edit() => tester.widget<EditableText>(find.descendant(of: field, matching: find.byType(EditableText)));
      expect(edit().focusNode.hasFocus, isFalse, reason: 'not focused by itself');
      await type(tester, 'w');
      expect(edit().focusNode.hasFocus, isTrue);
      expect(edit().controller.text, 'w');
      tester.testTextInput.enterText('wwf');
      await tester.pump();
      expect(find.byKey(const ValueKey('programGuide_wwff')), findsOneWidget);
      expect(find.byKey(const ValueKey('programGuide_sota')), findsNothing);
      await enterKey(tester);
      expect(opened, [PoiCategory.wwff], reason: 'opened once (key + text action)');
      await press(tester, LogicalKeyboardKey.escape);
      expect(edit().controller.text, isEmpty);
      expect(find.byKey(const ValueKey('programGuide_sota')), findsOneWidget);
      // Names match too: "parks" → POTA.
      await type(tester, 'p');
      tester.testTextInput.enterText('parks');
      await tester.pump();
      expect(find.byKey(const ValueKey('programGuide_pota')), findsOneWidget);
      expect(filterGuidePrograms(PoiCategory.values.toList(), 'light').map((c) => c.id), contains('arlhs'));
    });
  });

  group('bar programs', () {
    List<String> chips(WidgetTester t) => [
          for (final e in find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
              (w.key as ValueKey<String>).value.startsWith('chip_') &&
              !(w.key as ValueKey<String>).value.startsWith('chip_key_') &&
              !(w.key as ValueKey<String>).value.startsWith('chip_emerged_') &&
              !(w.key as ValueKey<String>).value.startsWith('chip_menu_')).evaluate())
            (e.widget.key as ValueKey<String>).value.substring(5),
        ];
    String digit(WidgetTester t, PoiCategory c) =>
        (t.widget<RichText>(find.byKey(ValueKey('chip_key_${c.id}'))).text as TextSpan).text!;
    const town = PoiCategory.cityLocal, port = PoiCategory.port, sota = PoiCategory.sota, play = PoiCategory.playground;

    Future<void> digitKey(WidgetTester t, String d) async {
      await type(t, d);
      await t.pump(const Duration(milliseconds: 500)); // the 0.4 s digit wait
    }

    testWidgets('default: the bar and its digits are unchanged (every program, program order)', (tester) async {
      await open(tester, bar: true);
      expect(chips(tester), [for (final c in controller.categories) c.id]);
      expect(digit(tester, controller.categories[0]), '1');
      final second = controller.categories[1];
      final on = controller.isEnabled(second);
      await digitKey(tester, '2');
      expect(controller.isEnabled(second), !on);
    });

    testWidgets('pin TOWN PORT SOTA PLAY in the picker (Ctrl+B): 1–4 toggle them, 5 nothing; a program turned on by '
        't + letter emerges after a divider as "tw WWFF" (no digit), off: gone; Ctrl+B pins it between SOTA and PLAY; '
        'Alt+↑ reorders; persisted; help shows it',
        (tester) async {
      await open(tester, bar: true);
      controller.setEnabledSet({});
      await settle(tester);
      // Unpin everything with the mouse pins, then pin four with Ctrl+B.
      await type(tester, 'p');
      await settle(tester);
      for (final c in [...controller.categories]) {
        await tester.tap(find.byKey(ValueKey('bar_pin_${c.id}')));
        await tester.pump();
      }
      expect(controller.pinnedCategories, isEmpty);
      for (final (q, c) in [('town', town), ('port', port), ('sota', sota), ('play', play)]) {
        tester.testTextInput.enterText(q);
        await tester.pump();
        final shown = find.byKey(ValueKey('picker_row_${c.id}'));
        expect(shown, findsOneWidget);
        await ctrl(tester, LogicalKeyboardKey.keyB);
      }
      expect(controller.pinnedCategories, [town, port, sota, play]);
      await press(tester, LogicalKeyboardKey.escape); // clear the filter
      await press(tester, LogicalKeyboardKey.escape); // close
      await settle(tester);
      expect(chips(tester), ['city_local', 'port', 'sota', 'playground']);
      expect([for (final c in [town, port, sota, play]) digit(tester, c)], ['1', '2', '3', '4']);
      for (final (d, c) in [('1', town), ('2', port), ('3', sota), ('4', play)]) {
        await digitKey(tester, d);
        expect(controller.isEnabled(c), isTrue, reason: '$d toggles ${c.id}');
      }
      final before = controller.enabledSet;
      await digitKey(tester, '5');
      expect(controller.enabledSet, before, reason: '5: nothing on the bar there');
      controller.setEnabledSet({});
      await settle(tester);

      // An off-bar program turned on (t w): emerges after a divider with its
      // letters (no digit); the pinned digits stay.
      await type(tester, 't');
      await type(tester, 'w');
      await settle(tester);
      expect(controller.isEnabled(PoiCategory.wwff), isTrue, reason: 'unpinned programs still toggle via t + letter');
      expect(chips(tester), ['city_local', 'port', 'sota', 'playground', 'wwff']);
      expect(find.byKey(const ValueKey('bar_divider')), findsOneWidget);
      expect(digit(tester, PoiCategory.wwff), 'tw', reason: 'emerged: its t + letter, no digit');
      expect(find.byKey(const ValueKey('chip_emerged_wwff')), findsOneWidget, reason: 'drawn as on, not pinned');
      expect([for (final c in [town, port, sota, play]) digit(tester, c)], ['1', '2', '3', '4'],
          reason: 'pinned digits never shift');
      await digitKey(tester, '5');
      expect(controller.isEnabled(PoiCategory.wwff), isTrue, reason: '5: emerged chips have no digit');
      await type(tester, 't');
      await type(tester, 'w');
      await settle(tester);
      expect(controller.isEnabled(PoiCategory.wwff), isFalse);
      expect(chips(tester), ['city_local', 'port', 'sota', 'playground'], reason: 'off: its chip is gone');
      expect(find.byKey(const ValueKey('bar_divider')), findsNothing);

      // Pin an emerged one from the picker (WWFF on, then Ctrl+B): it lands
      // at its program-order place, between SOTA and PLAY; PLAY becomes 5.
      await type(tester, 'p');
      tester.testTextInput.enterText('wwff');
      await tester.pump();
      await type(tester, ' ');
      await ctrl(tester, LogicalKeyboardKey.keyB);
      expect(controller.pinnedCategories, [town, port, sota, PoiCategory.wwff, play]);
      // Reorder: SOTA first (Alt+↑ twice, then Shift+↑ works too) — digits follow.
      tester.testTextInput.enterText('sota');
      await tester.pump();
      await press(tester, LogicalKeyboardKey.arrowUp, mod: LogicalKeyboardKey.altLeft);
      await press(tester, LogicalKeyboardKey.arrowUp, mod: LogicalKeyboardKey.shiftLeft);
      expect(controller.pinnedCategories, [sota, town, port, PoiCategory.wwff, play]);
      await press(tester, LogicalKeyboardKey.escape);
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
      expect(digit(tester, sota), '1');
      expect(digit(tester, town), '2');
      expect(digit(tester, PoiCategory.wwff), '4');
      expect(digit(tester, play), '5');
      expect(find.byKey(const ValueKey('chip_emerged_wwff')), findsNothing, reason: 'pinned: permanent');
      controller.setEnabled(PoiCategory.wwff, false);
      await settle(tester);
      expect(chips(tester), ['sota', 'city_local', 'port', 'wwff', 'playground']);

      // Help lists the mapping.
      await type(tester, '?');
      await settle(tester);
      final row = find.byKey(ValueKey('help_${'layer_${sota.id}'}_0'));
      expect(find.descendant(of: row, matching: find.text('1')), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);

      // A reload keeps the bar.
      expect(GetStorage().read<List>(PlannerController.barKey), ['sota', 'city_local', 'port', 'wwff', 'playground']);
    });

    testWidgets('right-click on a chip: pin an emerged one / remove a pinned one from the bar', (tester) async {
      await open(tester, bar: true);
      controller.setPinned(PoiCategory.wwff, false);
      controller.setEnabled(PoiCategory.wwff, true);
      await settle(tester);
      expect(find.byKey(const ValueKey('chip_emerged_wwff')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('chip_wwff')), buttons: kSecondaryButton);
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('chip_menu_pin_wwff')));
      await settle(tester);
      expect(controller.isPinned(PoiCategory.wwff), isTrue);
      await tester.tap(find.byKey(const ValueKey('chip_sota')), buttons: kSecondaryButton);
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('chip_menu_pin_sota')));
      await settle(tester);
      expect(controller.isPinned(PoiCategory.sota), isFalse);
    });
  });
}

/// The latitude of a fixture row by its title.
double _titleLat(String title) {
  if (title.contains('Krakowska')) return 49.70;
  if (title.contains('Kopiec')) return 50.04;
  return 50.06; // the city
}
