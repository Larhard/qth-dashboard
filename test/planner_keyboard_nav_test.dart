// Keyboard-only use of the web planner (the rework after S30): help and
// palette scrolling, t / T program letters, solo / restore, 0, the picker
// with many programs, every dialog walked by keys (open → move → act →
// close, focus back), waypoints, add mode, controls, the ⋮ menu, pushed
// pages, the phone's Programs sheet, the bandplan and the program guides.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart' show MapCamera;
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/map/tile_cache/tile_cache_backend.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/planner/poi_details.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/bandplan_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/services/program_guide_service.dart';
import 'package:qth_dashboard/widgets/bandplan_screen.dart';
import 'package:qth_dashboard/widgets/program_guide_screen.dart';

import 'planner_keyboard_test.dart' show press, type;
import 'planner_offline_test.dart' show FakeBridge;
import 'planner_test_support.dart';

class _Cache implements TileCacheAdmin {
  static const _s = TileCacheStats(200 * 1000 * 1000, 1000, {});
  @override
  Future<TileCacheStats?> stats() async => _s;
  @override
  Future<TileCacheStats?> setCap(int bytes) async => _s;
  @override
  Future<TileCacheStats?> clear() async => _s;
}

/// Frames for a while (not pumpAndSettle: spinners may keep animating).
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

FocusNode? get focused => FocusManager.instance.primaryFocus;

Future<void> shiftDigit(WidgetTester t, int n, String ch) async {
  await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  final k = LogicalKeyboardKey(LogicalKeyboardKey.digit0.keyId + n);
  await t.sendKeyDownEvent(k, character: ch);
  await t.sendKeyUpEvent(k);
  await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await t.pump();
}

void main() {
  setUpAll(initPlannerStorage);

  late PlannerController controller;

  /// Many programs (the picker and palette must scroll).
  Future<void> open(WidgetTester tester,
      {Size size = const Size(1280, 800), FakeBridge? offline, TileCacheAdmin? tileCache, String? address}) async {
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
    await GetStorage().write(PlannerController.enabledKey, ['sota', 'pota']);
    await GetStorage().remove('planner_palette_recent');
    await GetStorage().write(PlannerController.dayModeKey, true);
    await GetStorage().write(PlannerController.viewKey, {'lat': 49.6, 'lon': 20.0, 'zoom': 9.0});
    final t = fakeTable([('SP/BZ-005', 'Turbacz', 49.54278, 20.11139)]);
    final data = FakePlannerData(tables: {
      for (final c in [
        PoiCategory.sota,
        PoiCategory.gma,
        PoiCategory.hema,
        PoiCategory.sbw,
        PoiCategory.pota,
        PoiCategory.wwff,
        PoiCategory.zlota,
        PoiCategory.iota,
        PoiCategory.gia,
        PoiCategory.llota,
        PoiCategory.bota,
        PoiCategory.tota,
        PoiCategory.wca,
        PoiCategory.mota,
        PoiCategory.siota,
        PoiCategory.arlhs,
        PoiCategory.wlota,
      ])
        c: c == PoiCategory.gma ? fakeTable([('SP/BZ-005', 'Turbacz (GMA)', 49.54, 20.11)]) : t,
    }, cities: {
      PoiCategory.cityLarge: [const City(name: 'Kraków', country: 'PL', lat: 50.06, lon: 19.94)],
    });
    controller = PlannerController(data: data);
    await tester.pumpWidget(PlannerApp(
      controller: controller,
      basemapStore: fakeBasemapStore(),
      zoneService: ActivationZoneService(summits: SummitZones((_) async => null)),
      pinnedZones: PinnedZones(store: MemoryPinStore()),
      offline: offline,
      tileCache: tileCache,
    ));
    await settle(tester);
  }

  MapCamera camera(WidgetTester t) => t.widget<QthMap>(find.byType(QthMap, skipOffstage: false)).controller!.camera;

  Future<void> palette(WidgetTester tester, String query) async {
    await type(tester, ':');
    await settle(tester);
    await tester.enterText(find.byKey(const ValueKey('palette_field')), query);
    await tester.pump();
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
  }

  /// The map has the keyboard again: d turns night on, Shift+D off.
  Future<void> expectMapKeys(WidgetTester tester) async {
    expect(controller.dayMode, isTrue);
    await type(tester, 'd');
    await settle(tester);
    expect(controller.dayMode, isFalse, reason: 'map keys work again');
    await type(tester, 'D');
    await settle(tester);
    expect(controller.dayMode, isTrue);
  }

  testWidgets('palette: ↓ / Ctrl+N keep the selected row in view; ↑ back to the top', (tester) async {
    await open(tester);
    await type(tester, ':');
    await settle(tester);
    final list = find.byKey(const ValueKey('palette_list'));
    for (var i = 0; i < 25; i++) {
      await press(tester, i.isEven ? LogicalKeyboardKey.arrowDown : LogicalKeyboardKey.keyN,
          mod: i.isEven ? null : LogicalKeyboardKey.controlLeft);
    }
    final row = find.byKey(const ValueKey('palette_row_25'));
    expect(row, findsOneWidget);
    final r = tester.getRect(row), v = tester.getRect(list);
    expect(r.top, greaterThanOrEqualTo(v.top - 0.5));
    expect(r.bottom, lessThanOrEqualTo(v.bottom + 0.5));
    for (var i = 0; i < 25; i++) {
      await press(tester, LogicalKeyboardKey.arrowUp);
    }
    expect(tester.getRect(find.byKey(const ValueKey('palette_row_0'))).top, greaterThanOrEqualTo(v.top - 0.5));
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    await expectMapKeys(tester);
  });

  testWidgets('help: j k, Ctrl+D / Ctrl+U, PgDn, G / g, Home / End scroll it; q closes, the map keeps the keys',
      (tester) async {
    await open(tester);
    await type(tester, '?');
    await settle(tester);
    ScrollPosition pos() => tester
        .state<ScrollableState>(
            find.descendant(of: find.byKey(const ValueKey('planner_help_scroll')), matching: find.byType(Scrollable)))
        .position;
    expect(pos().pixels, 0);
    expect(pos().maxScrollExtent, greaterThan(500), reason: 'a long list');
    await type(tester, 'j');
    final line = pos().pixels;
    expect(line, greaterThan(0));
    await press(tester, LogicalKeyboardKey.arrowDown);
    expect(pos().pixels, closeTo(2 * line, 0.5));
    await type(tester, 'k');
    expect(pos().pixels, closeTo(line, 0.5));
    await press(tester, LogicalKeyboardKey.keyD, mod: LogicalKeyboardKey.controlLeft);
    expect(pos().pixels, closeTo(line + pos().viewportDimension / 2, 0.5));
    await press(tester, LogicalKeyboardKey.keyU, mod: LogicalKeyboardKey.controlLeft);
    expect(pos().pixels, closeTo(line, 0.5));
    await press(tester, LogicalKeyboardKey.pageDown);
    expect(pos().pixels, closeTo(line + pos().viewportDimension / 2, 0.5));
    await type(tester, 'G');
    expect(pos().pixels, pos().maxScrollExtent);
    await type(tester, 'g');
    expect(pos().pixels, 0);
    await press(tester, LogicalKeyboardKey.end);
    expect(pos().pixels, pos().maxScrollExtent);
    await press(tester, LogicalKeyboardKey.home);
    expect(pos().pixels, 0);
    await type(tester, 'q');
    await settle(tester);
    expect(find.byKey(const ValueKey('planner_help')), findsNothing);
    await expectMapKeys(tester);
  });

  testWidgets('t + letter toggles a program (any of them, not only 1–9); T / Shift+digit only it, again back; 0',
      (tester) async {
    await open(tester);
    expect(controller.enabledSet, {PoiCategory.sota, PoiCategory.pota});
    // WLOTA is far beyond the 9 digit keys.
    expect(controller.categories.indexOf(PoiCategory.wlota), greaterThan(8));
    await type(tester, 't');
    expect(find.byKey(const ValueKey('planner_count_hint')), findsOneWidget, reason: 'pending "t" shown');
    await type(tester, 'f');
    await settle(tester);
    expect(controller.isEnabled(PoiCategory.wlota), isTrue);
    await type(tester, 't');
    await type(tester, 'f');
    await settle(tester);
    expect(controller.isEnabled(PoiCategory.wlota), isFalse);
    await type(tester, 't');
    await type(tester, 'u');
    await type(tester, 'm');
    await settle(tester);
    expect(controller.isEnabled(PoiCategory.cityLarge), isTrue, reason: 't u m: large cities');
    final usual = controller.enabledSet;

    // Solo and back.
    await type(tester, 'T');
    await type(tester, 'w');
    await settle(tester);
    expect(controller.enabledSet, {PoiCategory.wwff});
    await type(tester, 'T');
    await type(tester, 'g'); // hop to another solo: the original set is kept
    await settle(tester);
    expect(controller.enabledSet, {PoiCategory.gma});
    await type(tester, 'T');
    await type(tester, 'g');
    await settle(tester);
    expect(controller.enabledSet, usual, reason: 'the same again: back to the set from before');
    final second = controller.categories[1];
    await shiftDigit(tester, 2, '@');
    await settle(tester);
    expect(controller.enabledSet, {second});
    await shiftDigit(tester, 2, '@');
    await settle(tester);
    expect(controller.enabledSet, usual);

    // 0: every award program, then back.
    await type(tester, '0');
    await settle(tester);
    expect(controller.categories.where((c) => c.isReference).every(controller.isEnabled), isTrue);
    expect(controller.isEnabled(PoiCategory.cityLarge), isTrue, reason: 'places as they were');
    await type(tester, '0');
    await settle(tester);
    expect(controller.enabledSet, usual);
  });

  testWidgets('picker with many programs: the selection scrolls into view (short window)', (tester) async {
    await open(tester, size: const Size(1280, 420));
    await type(tester, 'p');
    await settle(tester);
    final list = find.byKey(const ValueKey('picker_list'));
    final n = controller.categories.length;
    for (var i = 0; i < n - 1; i++) {
      await press(tester, LogicalKeyboardKey.arrowDown);
    }
    await settle(tester);
    final last = find.byKey(ValueKey('picker_row_${controller.categories.last.id}'));
    expect(last, findsOneWidget);
    var r = tester.getRect(last), v = tester.getRect(list);
    expect(r.bottom, lessThanOrEqualTo(v.bottom + 0.5));
    expect(r.top, greaterThanOrEqualTo(v.top - 0.5));
    await press(tester, LogicalKeyboardKey.home);
    await settle(tester);
    r = tester.getRect(find.byKey(ValueKey('picker_row_${controller.categories.first.id}')));
    expect(r.top, greaterThanOrEqualTo(v.top - 0.5));
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    await expectMapKeys(tester);
  });

  testWidgets('offline dialog by keys: opens focused, j moves (focus ring), d downloads, q closes, focus back',
      (tester) async {
    final bridge = FakeBridge();
    await open(tester, offline: bridge);
    await palette(tester, 'offline');
    expect(find.text('Make available offline'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const ValueKey('offline_start')), matching: find.text('d')), findsOneWidget,
        reason: 'the key shows on the button');
    final start = focused;
    await type(tester, 'j');
    await settle(tester);
    expect(focused, isNot(start));
    expect(find.byKey(const ValueKey('focus_ring')), findsOneWidget);
    await type(tester, 'k');
    await type(tester, 'l');
    await settle(tester);
    expect(find.byKey(const ValueKey('focus_ring')), findsOneWidget);
    final before = bridge.calls.length;
    await type(tester, 'd');
    await settle(tester);
    expect(bridge.calls.skip(before), isNotEmpty, reason: 'd started the download');
    await type(tester, 'q');
    await settle(tester);
    expect(find.text('Make available offline'), findsNothing);
    await expectMapKeys(tester);
  });

  testWidgets('tile cache dialog by keys: j reaches the sizes, c asks to clear (Cancel focused, Enter = Cancel), Esc',
      (tester) async {
    await open(tester, tileCache: _Cache());
    await palette(tester, 'cache');
    expect(find.text('Online map cache'), findsOneWidget);
    await type(tester, 'j');
    await settle(tester);
    expect(find.byKey(const ValueKey('focus_ring')), findsOneWidget);
    await type(tester, 'c');
    await settle(tester);
    expect(find.text('Clear the map cache?'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(find.text('Clear the map cache?'), findsNothing);
    expect(find.text('Online map cache'), findsOneWidget, reason: 'Enter pressed the focused Cancel');
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.text('Online map cache'), findsNothing);
    await expectMapKeys(tester);
  });

  testWidgets('the /poi program chooser: first option focused, its digit picks; POI details: a adds a waypoint',
      (tester) async {
    await open(tester, address: '/poi/SP/BZ-005');
    final chooser = find.byKey(const ValueKey('poi_program_chooser'));
    expect(chooser, findsOneWidget);
    expect(find.byKey(const ValueKey('focus_ring')), findsNothing, reason: 'no keyboard used yet');
    await type(tester, '2');
    await settle(tester);
    expect(chooser, findsNothing);
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    expect(controller.isEnabled(PoiCategory.gma), isTrue, reason: 'the second program (GMA) was picked');
    await type(tester, 'a');
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsNothing);
    expect(controller.waypoints.single.name, contains('Turbacz (GMA)'));
  });

  testWidgets('waypoints by keys: W focuses the list, j / k move, J / K reorder, f target, x asks (Cancel focused), Esc',
      (tester) async {
    await open(tester);
    controller.addWaypoint(49.5, 20.0, name: 'A');
    controller.addWaypoint(49.6, 20.1, name: 'B');
    controller.selectWaypoint(null);
    await settle(tester);
    final names = controller.waypoints.map((w) => w.name).toList();
    await type(tester, 'W');
    await settle(tester);
    expect(focused?.debugLabel, 'waypoint ${controller.waypoints[0].id}');
    expect(find.byKey(const ValueKey('focus_ring')), findsOneWidget);
    await type(tester, 'j');
    await settle(tester);
    expect(focused?.debugLabel, 'waypoint ${controller.waypoints[1].id}');
    final c0 = camera(tester).center;
    await type(tester, 'K');
    await settle(tester);
    expect(controller.waypoints.map((w) => w.name), names.reversed, reason: 'K moved the second one up');
    expect(camera(tester).center, c0, reason: 'K did not pan the map');
    expect(focused?.debugLabel, 'waypoint ${controller.waypoints[0].id}', reason: 'focus stays on B');
    await type(tester, 'f');
    await settle(tester);
    expect(controller.active?.name, names[1]);
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(controller.selectedWaypointId, controller.waypoints[0].id, reason: 'Enter: select + fly to');
    await type(tester, 'x');
    await settle(tester);
    expect(find.text('Delete waypoint?'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(controller.waypoints, hasLength(2), reason: 'Cancel had the focus');
    expect(focused?.debugLabel, 'waypoint ${controller.waypoints[0].id}', reason: 'focus restored after the dialog');
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    await expectMapKeys(tester);
  });

  testWidgets('add mode by keys: a, the centre cross, Enter adds there; a again cancels', (tester) async {
    await open(tester);
    await type(tester, 'a');
    await settle(tester);
    expect(controller.addMode, isTrue);
    expect(find.byKey(const ValueKey('planner_add_crosshair')), findsOneWidget);
    final c = camera(tester).center;
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(controller.addMode, isFalse);
    expect(controller.waypoints.single.lat, closeTo(c.latitude, 1e-6));
    expect(controller.waypoints.single.lon, closeTo(c.longitude, 1e-6));
    await type(tester, 'a');
    await type(tester, 'a');
    await settle(tester);
    expect(controller.addMode, isFalse);
  });

  testWidgets('Tab reaches the controls: arrows / h j k l move between them (no pan), Esc back to the map',
      (tester) async {
    await open(tester);
    await press(tester, LogicalKeyboardKey.tab);
    await settle(tester);
    expect(find.byKey(const ValueKey('focus_ring')), findsOneWidget);
    final c0 = camera(tester).center;
    final f0 = focused;
    await type(tester, 'l');
    await type(tester, 'j');
    await settle(tester);
    expect(camera(tester).center, c0, reason: 'no pan while a control has the keyboard');
    expect(focused, isNot(f0));
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byKey(const ValueKey('focus_ring')), findsNothing);
    await type(tester, 'l');
    await settle(tester);
    expect(camera(tester).center, isNot(c0), reason: 'the map pans again');
  });

  testWidgets('m opens the ⋮ menu (j / k move, Esc closes); a pushed page (licences): q goes back', (tester) async {
    await open(tester);
    await type(tester, 'm');
    await settle(tester);
    expect(find.text('Keyboard shortcuts'), findsOneWidget);
    await type(tester, 'j');
    await settle(tester);
    expect(find.byKey(const ValueKey('focus_ring')), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.text('Keyboard shortcuts'), findsNothing);

    await palette(tester, 'licences');
    expect(find.byType(LicensePage), findsOneWidget);
    final c0 = camera(tester).center;
    await type(tester, 'h');
    await settle(tester);
    expect(camera(tester).center, c0, reason: 'map keys do not act behind a page');
    await type(tester, 'q');
    await settle(tester);
    expect(find.byType(LicensePage), findsNothing);
    await expectMapKeys(tester);
  });

  testWidgets('phone Programs sheet: no selection for touch; ↓ / Space / Ctrl+D / Ctrl+A work, a letter filters, Esc',
      (tester) async {
    await open(tester, size: const Size(400, 800));
    await tester.tap(find.byKey(const ValueKey('planner_programs_button')));
    await settle(tester);
    final sheet = find.byKey(const ValueKey('planner_programs_sheet'));
    expect(sheet, findsOneWidget);
    final second = controller.categories[1];
    final on = controller.isEnabled(second);
    await press(tester, LogicalKeyboardKey.arrowDown); // shows the selection on the first row
    await press(tester, LogicalKeyboardKey.arrowDown);
    await type(tester, ' ');
    await settle(tester);
    expect(controller.isEnabled(second), !on);
    await press(tester, LogicalKeyboardKey.keyD, mod: LogicalKeyboardKey.controlLeft);
    await settle(tester);
    expect(controller.enabledSet, isEmpty);
    await press(tester, LogicalKeyboardKey.keyA, mod: LogicalKeyboardKey.controlLeft);
    await settle(tester);
    expect(controller.categories.every(controller.isEnabled), isTrue);
    // A letter typed in the list starts the filter (the field takes the keyboard).
    await type(tester, 'w');
    await settle(tester);
    final filter = find.descendant(of: find.byKey(const ValueKey('programs_filter')), matching: find.byType(EditableText));
    expect(tester.widget<EditableText>(filter).controller.text, 'w');
    expect(tester.widget<EditableText>(filter).focusNode.hasFocus, isTrue);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(sheet, findsOneWidget, reason: 'Esc cleared the filter first');
    expect(tester.widget<EditableText>(filter).controller.text, isEmpty);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(sheet, findsNothing);
  });

  group('screens', () {
    BandplanService bandplan() =>
        BandplanService(store: MemoryGuideStore(), loadText: (p) async => File(p).readAsStringSync());

    testWidgets('bandplan as a list: ↓ / j move (focused, in view), Enter / l open, h closes, r region, a all, / '
        'frequency', (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final svc = bandplan();
      await tester.pumpWidget(MaterialApp(home: BandplanScreen(dayMode: true, service: svc, lat: 50.06, lon: 19.94)));
      await tester.pumpAndSettle();
      final first = (await svc.resolve(lat: 50.06, lon: 19.94)).view.availableBands;
      expect(focused?.debugLabel, 'band ${first[0].id}', reason: 'the first band is highlighted from the start');
      await type(tester, 'l');
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('bandDetail_${first[0].id}')), findsOneWidget);
      await type(tester, 'h');
      await type(tester, 'j');
      await type(tester, 'j');
      await tester.pumpAndSettle();
      expect(focused?.debugLabel, 'band ${first[2].id}');
      await press(tester, LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('bandDetail_${first[0].id}')), findsNothing);
      expect(find.byKey(ValueKey('bandDetail_${first[2].id}')), findsOneWidget);
      await press(tester, LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('bandDetail_${first[2].id}')), findsNothing);
      // Far down the list: built, focused and in view.
      await press(tester, LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
      final lastRow = find.byKey(ValueKey('bandRow_${first.last.id}'));
      expect(lastRow, findsOneWidget);
      expect(tester.getRect(lastRow).top, inInclusiveRange(0, 600));
      expect(focused?.debugLabel, 'band ${first.last.id}');
      ScrollPosition pos() =>
          tester.state<ScrollableState>(find.descendant(of: find.byKey(const ValueKey('bandplanList')), matching: find.byType(Scrollable)).first).position;
      await press(tester, LogicalKeyboardKey.home);
      await tester.pumpAndSettle();
      expect(pos().pixels, 0);
      expect(focused?.debugLabel, 'band ${first[0].id}');
      // r: next region (this view).
      await type(tester, 'r');
      await tester.pumpAndSettle();
      expect(find.textContaining('Region 2 (picked with r)'), findsOneWidget);
      await type(tester, 'r');
      await tester.pumpAndSettle();
      expect(find.textContaining('Region 3 (picked with r)'), findsOneWidget);
      // / → the frequency field; letters there are text (no band switch).
      await type(tester, '/');
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('bandplanLookup'));
      expect(tester.widget<EditableText>(find.descendant(of: field, matching: find.byType(EditableText))).focusNode.hasFocus,
          isTrue);
    });

    testWidgets('program list: j focuses rows, Enter / l open; guide: l / h next program, j scrolls, c / a role',
        (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final svc = ProgramGuideService(
          store: MemoryGuideStore(), loadText: () async => File('assets/guides/program_guides.json').readAsStringSync());
      await tester.pumpWidget(MaterialApp(home: ProgramListScreen(dayMode: true, service: svc)));
      await tester.pumpAndSettle();
      final order = [for (final g in (await svc.load()).ordered) if (g.category case final c?) c];
      await type(tester, 'j');
      await type(tester, 'j');
      await tester.pumpAndSettle();
      expect(focused?.debugLabel, 'guide ${order[1].id}');
      await type(tester, 'l');
      await tester.pumpAndSettle();
      expect(find.text('${order[1].tag} guide'), findsOneWidget);
      await type(tester, 'l');
      await tester.pumpAndSettle();
      expect(find.text('${order[2].tag} guide'), findsOneWidget, reason: 'l: the next program');
      await press(tester, LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(find.text('${order[1].tag} guide'), findsOneWidget);
      ScrollPosition pos() =>
          tester.state<ScrollableState>(find.descendant(of: find.byKey(const ValueKey('guideList')), matching: find.byType(Scrollable))).position;
      await type(tester, 'j');
      expect(pos().pixels, greaterThan(0));
      await type(tester, 'G');
      await tester.pumpAndSettle();
      expect(pos().pixels, pos().maxScrollExtent, reason: 'the true end of a lazy list');
      await press(tester, LogicalKeyboardKey.home);
      await tester.pumpAndSettle();
      expect(pos().pixels, 0);
      await type(tester, 'c');
      await tester.pumpAndSettle();
      expect(find.text('CHASING'), findsOneWidget);
      await type(tester, 'a');
      await tester.pumpAndSettle();
      expect(find.text('CHASING'), findsNothing);
    });
  });
}
