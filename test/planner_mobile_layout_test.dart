// The web planner on phone-sized windows (portrait 360×740, landscape
// 844×390) at text scale 1.0 and 1.3: no overflow, key controls reachable and
// at least 48 dp, the map attribution never covered, dialogs inside the
// screen. The wide (desktop) layout is covered by planner_widget_test etc.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/map/qth_map.dart' show MapAttribution;
import 'package:qth_dashboard/map/tile_cache/tile_cache_backend.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/planner/planner_my_location.dart';
import 'package:qth_dashboard/planner/planner_widgets.dart';
import 'package:qth_dashboard/planner/poi_details.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';

import 'planner_my_location_test.dart' show FakeGeo;
import 'planner_offline_test.dart' show FakeBridge;
import 'planner_test_support.dart';

const _portrait = Size(360, 740);
const _landscape = Size(844, 390);

/// Programs with data in the fake build (more than fit a short legend).
const _cats = [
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
  PoiCategory.playground,
];

class _FakeTileCache implements TileCacheAdmin {
  var _s = const TileCacheStats(100 * 1000 * 1000, 0, {});
  @override
  Future<TileCacheStats?> stats() async => _s;
  @override
  Future<TileCacheStats?> setCap(int bytes) async => _s = TileCacheStats(bytes, 0, const {});
  @override
  Future<TileCacheStats?> clear() async => _s;
}

void main() {
  setUpAll(initPlannerStorage);

  late PlannerController controller;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> pumpAt(WidgetTester tester, Size size,
      {double textScale = 1.0, List<PoiCategory> enabled = const [PoiCategory.sota, PoiCategory.playground]}) async {
    await tester.pumpWidget(const SizedBox());
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    clearWaypoints();
    final s = GetStorage();
    await s.write(PlannerController.tilesKey, PlannerTiles.basemap.name);
    await s.write(PlannerController.dayModeKey, true);
    await s.write(PlannerController.viewKey, {'lat': 49.6, 'lon': 20.0, 'zoom': 9.0});
    await s.write(PlannerController.enabledKey, [for (final c in enabled) c.id]);
    await s.write(MyLocationController.storageKey, false);
    await s.remove('planner_legend_folded'); // not chosen: folded on a phone
    controller = PlannerController(
        data: FakePlannerData(tables: {
      for (final c in _cats)
        c: fakeTable(c == PoiCategory.sota
            ? [('SP/BZ-005', 'Turbacz', 49.54278, 20.11139), ('SP/BZ-001', 'Babia Góra', 49.57306, 19.52944)]
            : [('${c.tag}/1', 'Point', 49.5, 20.0)]),
    }));
    await tester.pumpWidget(PlannerApp(
      controller: controller,
      basemapStore: fakeBasemapStore(),
      zoneService: ActivationZoneService(summits: SummitZones((_) async => null)),
      pinnedZones: PinnedZones(store: MemoryPinStore()),
      offline: FakeBridge(),
      tileCache: _FakeTileCache(),
      geo: FakeGeo(),
    ));
    await settle(tester);
  }

  Rect screen(WidgetTester t) => Offset.zero & t.view.physicalSize;

  /// Hit-testable, inside the screen and a full touch target.
  void expectTouchTarget(WidgetTester tester, Finder f, {String? reason}) {
    expect(f.hitTestable(), findsOneWidget, reason: reason);
    final r = tester.getRect(f);
    expect(r.width, greaterThanOrEqualTo(48), reason: '$reason width');
    expect(r.height, greaterThanOrEqualTo(48), reason: '$reason height');
    expect(screen(tester).contains(r.topLeft) && screen(tester).contains(r.bottomRight - const Offset(0.1, 0.1)),
        isTrue,
        reason: '$reason inside the screen: $r');
  }

  /// The attribution line is drawn, tappable at its centre (nothing on top)
  /// and no overlay overlaps it.
  void expectAttributionClear(WidgetTester tester) {
    final attr = find.byType(MapAttribution);
    expect(attr, findsOneWidget);
    final text = find.descendant(of: attr, matching: find.byType(Text));
    expect(text.hitTestable(), findsOneWidget, reason: 'attribution covered');
    final a = tester.getRect(text);
    expect(screen(tester).contains(a.bottomRight - const Offset(0.1, 0.1)), isTrue, reason: 'attribution on screen');
    for (final f in [
      find.byType(MapLegend),
      find.byKey(const ValueKey('planner_my_location_button')),
      find.byKey(const ValueKey('planner_programs_button')),
      find.byKey(const ValueKey('planner_search')),
    ]) {
      if (f.evaluate().isEmpty) continue;
      expect(tester.getRect(f.first).overlaps(a), isFalse, reason: '$f overlaps the attribution');
    }
  }

  void expectInside(WidgetTester tester, Finder f, {String? reason}) {
    final r = tester.getRect(f);
    final s = screen(tester).inflate(0.5);
    expect(s.contains(r.topLeft) && s.contains(r.bottomRight), isTrue, reason: '${reason ?? f} outside: $r');
  }

  for (final scale in [1.0, 1.3]) {
    group('portrait 360×740, text ×$scale', () {
      testWidgets('phone layout: no chips, Programs button, short toolbar, controls ≥ 48 dp', (tester) async {
        await pumpAt(tester, _portrait, textScale: scale);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('chip_sota')), findsNothing, reason: 'chips collapse');
        expect(find.byKey(const ValueKey('planner_help_button')), findsNothing, reason: '? in the menu only');
        expect(find.byKey(const ValueKey('planner_bandplan_button')), findsNothing);
        expect(find.text('Programs (2 on)'), findsOneWidget);
        for (final k in [
          'planner_programs_button',
          'planner_more_menu',
          'planner_night_button',
          'planner_panel_button',
          'planner_my_location_button',
          'planner_search',
        ]) {
          expectTouchTarget(tester, find.byKey(ValueKey(k)), reason: k);
        }
        // The map takes most of the screen.
        final map = tester.getRect(find.byType(MapAttribution));
        expect(map.bottom, greaterThan(_portrait.height - 30));
        expect(tester.getRect(find.byKey(const ValueKey('planner_compact_tools'))).bottom, lessThan(140));
        expectAttributionClear(tester);
      });

      testWidgets('Programs sheet: fits, rows ≥ 48 dp toggle programs, All / None, filter', (tester) async {
        await pumpAt(tester, _portrait, textScale: scale);
        await tester.tap(find.byKey(const ValueKey('planner_programs_button')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expectInside(tester, find.byKey(const ValueKey('planner_programs_sheet')));
        final gma = find.byKey(const ValueKey('programs_row_gma'));
        expectTouchTarget(tester, gma, reason: 'program row');
        await tester.tap(gma);
        await tester.pump();
        expect(controller.isEnabled(PoiCategory.gma), isTrue);
        await tester.enterText(find.byKey(const ValueKey('programs_filter')), 'hema');
        await tester.pump();
        expect(find.byKey(const ValueKey('programs_row_sota')), findsNothing);
        expect(find.byKey(const ValueKey('programs_row_hema')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('programs_all'))); // the filtered ones only
        await tester.pump();
        expect(controller.isEnabled(PoiCategory.hema), isTrue);
        expect(controller.isEnabled(PoiCategory.pota), isFalse);
        await tester.tap(find.byKey(const ValueKey('programs_close')));
        await tester.pumpAndSettle();
        expect(find.text('Programs (4 on)'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('menu holds bandplan, guides, GPX, location, offline, shortcuts — inside the screen',
          (tester) async {
        await pumpAt(tester, _portrait, textScale: scale);
        await tester.tap(find.byKey(const ValueKey('planner_more_menu')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        for (final t in [
          'Program guides',
          'Bandplan',
          'Open GPX (adds its waypoints)…',
          'Save GPX (download)',
          'Use my location',
          'Make available offline…',
          'Keyboard shortcuts',
        ]) {
          expect(find.text(t), findsOneWidget, reason: t);
        }
        final row = find.ancestor(of: find.text('Bandplan'), matching: find.byType(InkWell)).first;
        expect(tester.getRect(row).height, greaterThanOrEqualTo(48));
        expectInside(tester, row);
        // The menu scrolls when it is taller than the screen (large text).
        await tester.ensureVisible(find.text('Keyboard shortcuts'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Keyboard shortcuts'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expectInside(tester, find.byType(AlertDialog), reason: 'help dialog');
      });

      testWidgets('offline and tile cache dialogs fit; cache choices are 48 dp rows', (tester) async {
        await pumpAt(tester, _portrait, textScale: scale);
        for (final (item, close) in [('Make available offline…', 'Close'), ('Map tile cache…', 'Close')]) {
          await tester.tap(find.byKey(const ValueKey('planner_more_menu')));
          await tester.pumpAndSettle();
          await tester.tap(find.text(item));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: item);
          expectInside(tester, find.byType(AlertDialog), reason: item);
          if (item.startsWith('Map')) {
            await tester.ensureVisible(find.byKey(const ValueKey('tileCacheCap250')));
            await tester.pumpAndSettle();
            expectTouchTarget(tester, find.byKey(const ValueKey('tileCacheCap250')), reason: 'cache choice');
          }
          await tester.tap(find.text(close).last);
          await tester.pumpAndSettle();
        }
      });

      testWidgets('POI details and the command palette fit the screen', (tester) async {
        await pumpAt(tester, _portrait, textScale: scale);
        await tester.enterText(find.byKey(const ValueKey('planner_search')), 'sp/bz-005');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pumpAndSettle();
        expect(find.byType(PlannerPoiDetails), findsOneWidget);
        expect(tester.takeException(), isNull);
        expectInside(tester, find.byType(PlannerPoiDetails), reason: 'POI details');
        expectTouchTarget(tester, find.byKey(const ValueKey('poi_add')), reason: 'Add as waypoint');
        await tester.tapAt(const Offset(180, 20)); // the barrier closes it
        await tester.pumpAndSettle();

        await tester.sendKeyEvent(LogicalKeyboardKey.escape); // leave the search field
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        final pal = find.byKey(const ValueKey('planner_palette'));
        expect(pal, findsOneWidget);
        expectInside(tester, pal, reason: 'palette');
        expect(tester.takeException(), isNull);
      });

      testWidgets('legend: folded to a small chip, opens to ≤ a third of the map, folds again, remembered',
          (tester) async {
        await pumpAt(tester, _portrait, textScale: scale, enabled: _cats);
        expect(tester.takeException(), isNull);
        final chip = find.byKey(const ValueKey('legend_collapsed'));
        expect(chip, findsOneWidget, reason: 'a phone starts folded');
        expect(find.byKey(const ValueKey('legend_expanded')), findsNothing);
        final map = tester.getRect(find.byType(MapAttribution)); // reaches the map's bottom
        final chipR = tester.getRect(chip);
        expect(chipR.height, lessThan(48 * scale), reason: 'one short row');
        expect(chipR.width, lessThan(_portrait.width * 0.6));
        expect(chipR.height, greaterThanOrEqualTo(36), reason: 'easy to tap');
        expectAttributionClear(tester);
        // Open: every row up to a third of the map, the rest as "+N more".
        await tester.tap(chip);
        await tester.pump();
        final open = find.byKey(const ValueKey('legend_expanded'));
        expect(open, findsOneWidget);
        final mapTop = tester.getRect(find.byKey(const ValueKey('planner_compact_tools'))).bottom;
        expect(tester.getRect(open).height, lessThanOrEqualTo((map.bottom - mapTop) / 3 + 1),
            reason: 'never over a third of the map');
        expectInside(tester, open);
        expectAttributionClear(tester);
        // A tap folds it again; the choice is kept for the next visit.
        await tester.tap(open);
        await tester.pump();
        expect(chip, findsOneWidget);
        expect(GetStorage().read<bool>('planner_legend_folded'), isTrue);
        await tester.tap(chip);
        await tester.pump();
        expect(GetStorage().read<bool>('planner_legend_folded'), isFalse);
        expect(tester.takeException(), isNull);
      });

      testWidgets('waypoint list opens under the map; add mode banner fits', (tester) async {
        await pumpAt(tester, _portrait, textScale: scale);
        await tester.tap(find.byKey(const ValueKey('planner_panel_button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('planner_panel_bottom')), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.byKey(const ValueKey('wpt_add')));
        await tester.pumpAndSettle();
        expect(find.text('Tap the map to place a waypoint'), findsOneWidget);
        expect(tester.takeException(), isNull);
        expectInside(tester, find.byType(AddModeBanner));
        expectAttributionClear(tester);
      });
    });

    group('landscape 844×390, text ×$scale', () {
      testWidgets('no chips block: Programs beside the search, all toolbar buttons, legend capped',
          (tester) async {
        await pumpAt(tester, _landscape, textScale: scale, enabled: _cats);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('chip_sota')), findsNothing);
        expect(find.text('Programs (${_cats.length} on)'), findsOneWidget);
        for (final k in [
          'planner_programs_button',
          'planner_more_menu',
          'planner_night_button',
          'planner_panel_button',
          'planner_help_button',
          'planner_bandplan_button',
          'planner_my_location_button',
        ]) {
          expectTouchTarget(tester, find.byKey(ValueKey(k)), reason: k);
        }
        // Folded at first (a phone): a small chip; opened, it is capped.
        expect(find.byKey(const ValueKey('legend_collapsed')), findsOneWidget);
        expectInside(tester, find.byType(MapLegend));
        await tester.tap(find.byKey(const ValueKey('legend_collapsed')));
        await tester.pump();
        expect(find.byKey(const ValueKey('legend_more')), findsOneWidget, reason: 'legend fits the short map');
        expectInside(tester, find.byType(MapLegend));
        expect(tester.getRect(find.byType(MapLegend)).top,
            greaterThan(tester.getRect(find.byKey(const ValueKey('planner_search'))).bottom));
        expectAttributionClear(tester);

        // With the waypoint list open the map is narrower: still no overlap.
        await tester.tap(find.byKey(const ValueKey('planner_panel_button')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final search = tester.getRect(find.byKey(const ValueKey('planner_search')));
        final programs = tester.getRect(find.byKey(const ValueKey('planner_programs_button')));
        expect(search.overlaps(programs), isFalse);
        expect(programs.right, lessThanOrEqualTo(tester.getRect(find.byType(MapAttribution)).right + 0.5));
        expectAttributionClear(tester);
      });

      testWidgets('Programs sheet and help fit the short screen', (tester) async {
        await pumpAt(tester, _landscape, textScale: scale);
        await tester.tap(find.byKey(const ValueKey('planner_programs_button')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expectInside(tester, find.byKey(const ValueKey('planner_programs_sheet')));
        await tester.tap(find.byKey(const ValueKey('programs_close')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('planner_help_button')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expectInside(tester, find.byType(AlertDialog), reason: 'help dialog');
      });
    });
  }

  testWidgets('wide window keeps the desktop layout (chips, toolbar buttons, no Programs button)', (tester) async {
    await pumpAt(tester, const Size(1280, 800));
    expect(find.byKey(const ValueKey('chip_sota')), findsOneWidget);
    expect(find.byKey(const ValueKey('planner_programs_button')), findsNothing);
    expect(find.byKey(const ValueKey('planner_help_button')), findsOneWidget);
    expect(find.byKey(const ValueKey('planner_compact_tools')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
