// The web planner's keyboard in the real app shell (S30): help, palette,
// picker, Esc on every kind of dialog, screens through the router, camera
// keys, counts, digits, search n / N, text fields.
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart' show MapCamera;
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/map/tile_cache/tile_cache_backend.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/planner/planner_shortcuts.dart';
import 'package:qth_dashboard/planner/poi_details.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/widgets/bandplan_screen.dart';
import 'package:qth_dashboard/widgets/program_guide_screen.dart';

import 'planner_offline_test.dart' show FakeBridge;
import 'planner_shortcuts_test.dart' show FakeHost;
import 'planner_test_support.dart';

class _NoCache implements TileCacheAdmin {
  @override
  Future<TileCacheStats?> stats() async => null;
  @override
  Future<TileCacheStats?> setCap(int bytes) async => null;
  @override
  Future<TileCacheStats?> clear() async => null;
}

const _keyOf = {
  '?': LogicalKeyboardKey.slash,
  ':': LogicalKeyboardKey.semicolon,
  '/': LogicalKeyboardKey.slash,
  '+': LogicalKeyboardKey.equal,
  '=': LogicalKeyboardKey.equal,
  '-': LogicalKeyboardKey.minus,
  ' ': LogicalKeyboardKey.space,
};

/// Types [ch] as a key press (down + up) with its character.
Future<void> type(WidgetTester t, String ch) async {
  final k = _keyOf[ch] ?? LogicalKeyboardKey(ch.toLowerCase().codeUnitAt(0));
  await t.sendKeyDownEvent(k, character: ch);
  await t.sendKeyUpEvent(k);
  await t.pump();
}

Future<void> press(WidgetTester t, LogicalKeyboardKey k, {LogicalKeyboardKey? mod}) async {
  if (mod != null) await t.sendKeyDownEvent(mod);
  await t.sendKeyDownEvent(k);
  await t.sendKeyUpEvent(k);
  if (mod != null) await t.sendKeyUpEvent(mod);
  await t.pump();
}

void main() {
  setUpAll(initPlannerStorage);

  late PlannerController controller;
  late FakePlannerData data;

  /// Frames for a while (not pumpAndSettle: a screen's own loading spinner
  /// may keep animating in tests).
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester tester, {FakeBridge? offline, TileCacheAdmin? tileCache, String? address}) async {
    await tester.pumpWidget(const SizedBox());
    tester.view.physicalSize = const Size(1280, 800);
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
    await GetStorage().write(PlannerController.dayModeKey, true);
    await GetStorage().write(PlannerController.viewKey, {'lat': 49.6, 'lon': 20.0, 'zoom': 9.0});
    data = FakePlannerData(tables: {
      PoiCategory.sota: fakeTable([
        ('SP/BZ-005', 'Turbacz', 49.54278, 20.11139),
        ('SP/BZ-001', 'Babia Góra', 49.57306, 19.52944),
        ('SP/BZ-002', 'Mała Babia Góra', 49.58, 19.50),
      ]),
      PoiCategory.gma: fakeTable([('GMA/1', 'Hill', 48.0, 18.0), ('SP/BZ-005', 'Turbacz (GMA)', 49.54, 20.11)]),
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

  /// Every text / icon drawn under [of] is pure red (night mode).
  void expectPureRed(WidgetTester tester, Finder of) {
    final paragraphs = tester.renderObjectList<RenderParagraph>(find.descendant(of: of, matching: find.byType(RichText)));
    expect(paragraphs, isNotEmpty);
    for (final r in paragraphs) {
      r.text.visitChildren((span) {
        final c = span.style?.color;
        if (c != null && c.a > 0) {
          expect((c.g * 255).round() + (c.b * 255).round(), 0, reason: 'not red: $c in "${r.text.toPlainText()}"');
        }
        return true;
      });
    }
  }

  testWidgets('? opens help listing every bound key (grouped); the toolbar help button too; Esc closes', (tester) async {
    await open(tester);
    await type(tester, '?');
    await settle(tester);
    expect(find.byKey(const ValueKey('planner_help')), findsOneWidget);
    for (final g in ShortcutGroup.values) {
      expect(find.text(g.title), findsWidgets, reason: g.title);
    }
    // Generated from the same registry the screen uses.
    final cmds = plannerCommands(FakeHost(layers: controller.categories));
    var keys = 0;
    for (final c in cmds) {
      if (!c.inHelp) continue;
      for (final (i, k) in c.keys.indexed) {
        final f = find.byKey(ValueKey('help_${c.id}_$i'));
        expect(f, findsOneWidget, reason: '${c.id} $k');
        expect(find.descendant(of: f, matching: find.text(k.label)), findsOneWidget);
        keys++;
      }
      for (final (i, q) in c.sequences.indexed) {
        final f = find.byKey(ValueKey('help_${c.id}_s$i'));
        expect(f, findsOneWidget, reason: '${c.id} $q');
        expect(find.descendant(of: f, matching: find.text(q.map((k) => k.char).join(' '))), findsOneWidget);
        keys++;
      }
    }
    expect(keys, greaterThan(80));
    // The screens' and dialogs' own keys are listed too.
    expect(find.byKey(const ValueKey('help_bandplan_region_0')), findsOneWidget);
    expect(find.byKey(const ValueKey('help_picker_none_0')), findsOneWidget);
    expect(find.byKey(const ValueKey('help_layer_sota_s0')), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byKey(const ValueKey('planner_help')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('planner_help_button')));
    await settle(tester);
    expect(find.byKey(const ValueKey('planner_help')), findsOneWidget);
    expect(find.byTooltip('Keyboard shortcuts (?)'), findsOneWidget);

    // Night: pure red.
    controller.toggleDayMode();
    await settle(tester);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    await type(tester, '?');
    await settle(tester);
    expectPureRed(tester, find.byKey(const ValueKey('planner_help')));
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
  });

  testWidgets('Bandplan / Program guides on the main view: buttons with their keys, b / g through the router, Esc back',
      (tester) async {
    await open(tester);
    expect(find.byTooltip('Bandplan (b)'), findsOneWidget);
    expect(find.byTooltip('Program guides (g)'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('planner_bandplan_button')));
    await settle(tester);
    expect(find.byType(BandplanScreen), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byType(BandplanScreen), findsNothing);

    await type(tester, 'b');
    await settle(tester);
    expect(find.byType(BandplanScreen), findsOneWidget);
    // Keys work on the screen too: g opens the guides (a new entry), Esc back
    // to the bandplan, b again closes it (toggle).
    await type(tester, 'g');
    await settle(tester);
    expect(find.byType(ProgramListScreen), findsOneWidget);
    expect(find.byType(BandplanScreen), findsNothing);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byType(BandplanScreen), findsOneWidget);
    await type(tester, 'b');
    await settle(tester);
    expect(find.byType(BandplanScreen), findsNothing);
    // Map keys do not act behind a screen.
    await type(tester, 'g');
    await settle(tester);
    final before = camera(tester).center;
    await type(tester, 'j');
    await settle(tester);
    expect(camera(tester).center, before);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byType(ProgramListScreen), findsNothing);
  });

  testWidgets('h j k l / arrows pan smoothly; Shift = big step; a count multiplies; + - i o zoom', (tester) async {
    await open(tester);
    Offset px() => camera(tester).projectAtZoom(camera(tester).center, camera(tester).zoom);
    final w = camera(tester).nonRotatedSize.width, h = camera(tester).nonRotatedSize.height;

    var p0 = px();
    await type(tester, 'l');
    await tester.pump(const Duration(milliseconds: PlannerTuning.keyCameraAnimMs ~/ 3));
    final mid = px();
    expect(mid.dx, greaterThan(p0.dx), reason: 'animating');
    await settle(tester);
    expect(px().dx - p0.dx, closeTo(w * PlannerTuning.keyPanFraction, 1));
    expect(px().dx - mid.dx, greaterThan(0), reason: 'glided, not jumped');

    p0 = px();
    await press(tester, LogicalKeyboardKey.arrowDown);
    await settle(tester);
    expect(px().dy - p0.dy, closeTo(h * PlannerTuning.keyPanFraction, 1));

    p0 = px();
    await type(tester, 'k');
    await press(tester, LogicalKeyboardKey.arrowLeft);
    await type(tester, 'h');
    await settle(tester);
    expect(px().dy - p0.dy, closeTo(-h * PlannerTuning.keyPanFraction, 1));
    expect(px().dx - p0.dx, closeTo(-2 * w * PlannerTuning.keyPanFraction, 1), reason: 'presses add up');

    p0 = px();
    await type(tester, 'J');
    await settle(tester);
    expect(px().dy - p0.dy, closeTo(h * PlannerTuning.keyPanBigFraction, 1));
    p0 = px();
    await press(tester, LogicalKeyboardKey.arrowRight, mod: LogicalKeyboardKey.shiftLeft);
    await settle(tester);
    expect(px().dx - p0.dx, closeTo(w * PlannerTuning.keyPanBigFraction, 1));

    p0 = px();
    await type(tester, '3');
    expect(find.byKey(const ValueKey('planner_count_hint')), findsOneWidget);
    await type(tester, 'j');
    await settle(tester);
    expect(find.byKey(const ValueKey('planner_count_hint')), findsNothing);
    expect(px().dy - p0.dy, closeTo(3 * h * PlannerTuning.keyPanFraction, 1));
    expect(controller.isEnabled(controller.categories[2]), isFalse, reason: 'the count toggled nothing');

    final z0 = camera(tester).zoom;
    await type(tester, '+');
    await settle(tester);
    expect(camera(tester).zoom, closeTo(z0 + 1, 1e-6));
    await type(tester, '2');
    await type(tester, '=');
    await settle(tester);
    expect(camera(tester).zoom, closeTo(z0 + 3, 1e-6));
    await type(tester, 'o');
    await type(tester, '-');
    await settle(tester);
    expect(camera(tester).zoom, closeTo(z0 + 1, 1e-6));
    await type(tester, 'i');
    await settle(tester);
    expect(camera(tester).zoom, closeTo(z0 + 2, 1e-6));
  });

  testWidgets('holding a key: repeats glide without piling up; the address waits for the camera to rest',
      (tester) async {
    await open(tester);
    final c0 = camera(tester).center;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyL, character: 'l');
    for (var i = 0; i < 30; i++) {
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyL, character: 'l');
      await tester.pump(const Duration(milliseconds: 33));
    }
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyL);
    // Right after the release the camera is at most a couple of steps from
    // where it stops (no runaway backlog).
    final atRelease = camera(tester).projectAtZoom(camera(tester).center);
    await settle(tester);
    final end = camera(tester).projectAtZoom(camera(tester).center);
    final step = camera(tester).nonRotatedSize.width * PlannerTuning.keyPanFraction;
    expect(end.dx - atRelease.dx, lessThanOrEqualTo(step * PlannerTuning.keyPanMaxLeadSteps + 1));
    expect(camera(tester).center.longitude, greaterThan(c0.longitude));
    // The saved view (and the address, from the same debounce) is written once, after the stop.
    expect(controller.settledView.value?.lon, closeTo(camera(tester).center.longitude, 1e-6));
  });

  testWidgets('d night on (not a toggle), Shift+D day; digits toggle the layers in chip order (shown on the chips)',
      (tester) async {
    await open(tester);
    expect(controller.dayMode, isTrue);
    await type(tester, 'd');
    await settle(tester);
    expect(controller.dayMode, isFalse);
    await type(tester, 'd');
    await settle(tester);
    expect(controller.dayMode, isFalse, reason: 'd again keeps night');
    expect(find.text('Night mode is already on — Shift+D for day'), findsOneWidget);
    await type(tester, 'D');
    await settle(tester);
    expect(controller.dayMode, isTrue);
    // The toolbar button still toggles.
    await tester.tap(find.byKey(const ValueKey('planner_night_button')));
    await settle(tester);
    expect(controller.dayMode, isFalse);
    await tester.tap(find.byKey(const ValueKey('planner_night_button')));
    await settle(tester);
    expect(controller.dayMode, isTrue);

    final cats = controller.categories;
    for (final (i, cat) in cats.indexed) {
      final k = find.byKey(ValueKey('chip_key_${cat.id}'));
      expect(k, findsOneWidget);
      expect((tester.widget<RichText>(k).text as TextSpan).text, '${i + 1}');
    }
    final gma = cats.indexOf(PoiCategory.gma);
    expect(controller.isEnabled(PoiCategory.gma), isFalse);
    await type(tester, '${gma + 1}');
    await tester.pump(const Duration(milliseconds: PlannerTuning.keyDigitToggleDelayMs + 50));
    await settle(tester);
    expect(controller.isEnabled(PoiCategory.gma), isTrue);
    await type(tester, '${gma + 1}');
    await tester.pump(const Duration(milliseconds: PlannerTuning.keyDigitToggleDelayMs + 50));
    await settle(tester);
    expect(controller.isEnabled(PoiCategory.gma), isFalse);
  });

  testWidgets('p picker: type to filter at once; ↓ ↑ / Space / Ctrl+O / Ctrl+A / Ctrl+D, digits; letters shown; Esc',
      (tester) async {
    await open(tester);
    await type(tester, 'p');
    await settle(tester);
    final picker = find.byKey(const ValueKey('planner_program_picker'));
    expect(picker, findsOneWidget);
    final gma = controller.categories.indexOf(PoiCategory.gma);
    // Each row shows its map keys: digit and t letter.
    expect(tester.widget<Text>(find.byKey(const ValueKey('picker_keys_gma'))).data, '${gma + 1} g');
    expect(tester.widget<Text>(find.byKey(const ValueKey('picker_keys_city_large'))).data, '1 um');
    final field = find.byKey(const ValueKey('picker_field'));
    final editable = find.descendant(of: field, matching: find.byType(EditableText));
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue, reason: 'typing filters at once');

    Future<void> ctrlKey(LogicalKeyboardKey k) => press(tester, k, mod: LogicalKeyboardKey.controlLeft);
    await ctrlKey(LogicalKeyboardKey.keyD);
    expect(controller.categories.where(controller.isEnabled), isEmpty, reason: 'Ctrl+D: all off');
    await ctrlKey(LogicalKeyboardKey.keyA);
    expect(controller.categories.every(controller.isEnabled), isTrue, reason: 'Ctrl+A: all on');
    await press(tester, LogicalKeyboardKey.arrowDown);
    await type(tester, ' ');
    expect(controller.isEnabled(controller.categories[1]), isFalse);
    await press(tester, LogicalKeyboardKey.arrowUp);
    await type(tester, ' ');
    expect(controller.isEnabled(controller.categories[0]), isFalse);
    await press(tester, LogicalKeyboardKey.end);
    await ctrlKey(LogicalKeyboardKey.keyO);
    expect(controller.categories.where(controller.isEnabled), [controller.categories.last], reason: 'Ctrl+O: only');
    await type(tester, '1');
    expect(controller.isEnabled(controller.categories[0]), isTrue, reason: 'digits toggle like on the map');

    tester.testTextInput.enterText('gma');
    await tester.pump();
    final before = controller.isEnabled(PoiCategory.gma);
    await type(tester, ' ');
    expect(controller.isEnabled(PoiCategory.gma), !before);
    await ctrlKey(LogicalKeyboardKey.keyD);
    expect(controller.isEnabled(PoiCategory.gma), isFalse, reason: 'Ctrl+D: the listed (filtered) ones off');
    expect(controller.isEnabled(controller.categories[0]), isTrue, reason: 'unlisted ones untouched');

    controller.toggleDayMode();
    await settle(tester);
    expectPureRed(tester, picker);
    // Esc clears the filter, Esc closes; Enter closes.
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(picker, findsOneWidget);
    expect(tester.widget<EditableText>(editable).controller.text, isEmpty);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(picker, findsNothing);
    await type(tester, 'p');
    await settle(tester);
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(picker, findsNothing, reason: 'Enter closes');
    controller.toggleDayMode();
    await settle(tester);
  });

  testWidgets('/ focuses the search; keys typed in it do not fire; Esc leaves it; n / N cycle; Enter opens',
      (tester) async {
    await open(tester);
    await type(tester, '/');
    await settle(tester);
    final field = find.byKey(const ValueKey('planner_search'));
    final editable = find.descendant(of: field, matching: find.byType(EditableText));
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
    // Typed into the field, not shortcuts.
    for (final ch in ['d', 'b', 'j', '?', '2']) {
      await type(tester, ch);
    }
    await settle(tester);
    expect(controller.dayMode, isTrue);
    expect(find.byType(BandplanScreen), findsNothing);
    expect(find.byKey(const ValueKey('planner_help')), findsNothing);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse, reason: 'Esc leaves the field');

    // Search with two hits; Enter hands the keyboard back to the map.
    await tester.enterText(field, 'Babia');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.byKey(const ValueKey('search_result_1')), findsOneWidget);
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);
    LatLng centre() => camera(tester).center;
    await type(tester, 'n');
    await settle(tester);
    final first = centre();
    await type(tester, 'n');
    await settle(tester);
    final second = centre();
    expect(second, isNot(first));
    await type(tester, 'N');
    await settle(tester);
    expect(centre().latitude, closeTo(first.latitude, 1e-6));
    expect(find.byType(PlannerPoiDetails), findsNothing, reason: 'n / N only centre');
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsNothing);
    // Esc on the plain map: the highlight first, then the search.
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byKey(const ValueKey('search_result_0')), findsOneWidget, reason: 'only the highlight went');
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byKey(const ValueKey('search_result_0')), findsNothing);
    expect(tester.widget<EditableText>(editable).controller.text, isEmpty);
    // A click on the map takes the keyboard back from the field.
    await tester.tap(field);
    await tester.pump();
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
    await tester.tapAt(const Offset(700, 500));
    await settle(tester);
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);
    await type(tester, 'd');
    await settle(tester);
    expect(controller.dayMode, isFalse);
    controller.toggleDayMode();
    await settle(tester);
  });

  testWidgets('palette (: and Ctrl+K): fuzzy match, Enter runs, recent first (persisted), :q, Ctrl+J / Ctrl+K move',
      (tester) async {
    await open(tester);
    final palette = find.byKey(const ValueKey('planner_palette'));
    final field = find.byKey(const ValueKey('palette_field'));
    await type(tester, ':');
    await settle(tester);
    expect(palette, findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty, reason: 'the ":" is not typed in');
    await tester.enterText(field, 'bndpl');
    await tester.pump();
    expect(find.descendant(of: find.byKey(const ValueKey('palette_row_0')), matching: find.text('Bandplan')),
        findsOneWidget);
    expect(find.descendant(of: find.byKey(const ValueKey('palette_row_0')), matching: find.text('b')), findsOneWidget);
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(palette, findsNothing);
    expect(find.byType(BandplanScreen), findsOneWidget);
    expect(GetStorage().read<List<dynamic>>('planner_palette_recent'), ['bandplan']);

    // :q closes the screen.
    await type(tester, ':');
    await settle(tester);
    await tester.enterText(field, ':q');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.byType(BandplanScreen), findsNothing);

    // Ctrl+K opens it; recent ones first.
    await press(tester, LogicalKeyboardKey.keyK, mod: LogicalKeyboardKey.controlLeft);
    await settle(tester);
    expect(palette, findsOneWidget);
    String row(int i) => tester
        .widgetList<Text>(find.descendant(of: find.byKey(ValueKey('palette_row_$i')), matching: find.byType(Text)))
        .first
        .data!;
    expect(row(0), 'Close / back (on the map: clear the search)', reason: 'most recent: :q');
    expect(row(1), 'Bandplan');
    // Ctrl+J / Ctrl+N down, Ctrl+K / Ctrl+P up (inside the palette: no new palette).
    await press(tester, LogicalKeyboardKey.keyJ, mod: LogicalKeyboardKey.controlLeft);
    await press(tester, LogicalKeyboardKey.keyN, mod: LogicalKeyboardKey.controlLeft);
    await press(tester, LogicalKeyboardKey.keyK, mod: LogicalKeyboardKey.controlLeft);
    await press(tester, LogicalKeyboardKey.arrowDown);
    await press(tester, LogicalKeyboardKey.arrowUp);
    expect(palette, findsOneWidget);
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(find.byType(BandplanScreen), findsOneWidget, reason: 'row 1 ran');
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);

    // Program by id, go to, zoom.
    await type(tester, ':');
    await settle(tester);
    await tester.enterText(field, 'gma');
    await tester.pump();
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(controller.isEnabled(PoiCategory.gma), isTrue);
    await type(tester, ':');
    await settle(tester);
    await tester.enterText(field, 'go to 50.06 19.94');
    await tester.pump();
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(camera(tester).center.latitude, closeTo(50.06, 1e-6));
    await type(tester, ':');
    await settle(tester);
    await tester.enterText(field, 'zoom 7');
    await tester.pump();
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(camera(tester).zoom, closeTo(7, 1e-6));

    // Night: pure red; Esc closes.
    controller.toggleDayMode();
    await settle(tester);
    await type(tester, ':');
    await settle(tester);
    expectPureRed(tester, palette);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(palette, findsNothing);
    controller.toggleDayMode();
    await settle(tester);
  });

  testWidgets('Esc closes every kind of dialog: offline, tile cache, confirmation, text, POI details', (tester) async {
    await open(tester, offline: FakeBridge(), tileCache: _NoCache());
    Future<void> menu(String item) async {
      await tester.tap(find.byKey(const ValueKey('planner_more_menu')));
      await settle(tester);
      await tester.tap(find.text(item));
      await settle(tester);
    }

    await menu('Make available offline…');
    expect(find.text('Make available offline'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.text('Make available offline'), findsNothing);
    // A click beside it still does not close it.
    await menu('Make available offline…');
    await tester.tapAt(const Offset(5, 790));
    await settle(tester);
    expect(find.text('Make available offline'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.text('Make available offline'), findsNothing);

    await menu('Map tile cache…');
    expect(find.text('Online map cache'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.text('Online map cache'), findsNothing);

    // The menu shows the keys; the shortcuts item opens help.
    await tester.tap(find.byKey(const ValueKey('planner_more_menu')));
    await settle(tester);
    expect(find.text('Keyboard shortcuts'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape); // closes the menu
    await settle(tester);
    expect(find.text('Keyboard shortcuts'), findsNothing);

    controller.addWaypoint(49.5, 20.0, name: 'Camp');
    await settle(tester);
    await tester.tap(find.byTooltip('More'));
    await settle(tester);
    await tester.tap(find.text('Delete'));
    await settle(tester);
    expect(find.text('Delete waypoint?'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.text('Delete waypoint?'), findsNothing);
    expect(controller.waypoints.single.name, 'Camp', reason: 'Esc = Cancel');

    await tester.tap(find.byTooltip('More'));
    await settle(tester);
    await tester.tap(find.text('Rename'));
    await settle(tester);
    await tester.enterText(find.byKey(const ValueKey('dialog_field')), 'Changed');
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byKey(const ValueKey('dialog_field')), findsNothing);
    expect(controller.waypoints.single.name, 'Camp', reason: 'unsaved input: Esc = Cancel');

    await tester.enterText(find.byKey(const ValueKey('planner_search')), 'Turbacz');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byType(PlannerPoiDetails), findsNothing);
  });

  testWidgets('Esc dismisses the S28 program chooser of a hand-typed /poi/<ref>', (tester) async {
    await open(tester, address: '/poi/SP/BZ-005');
    expect(find.byKey(const ValueKey('poi_program_chooser')), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byKey(const ValueKey('poi_program_chooser')), findsNothing);
    expect(find.byType(PlannerPoiDetails), findsNothing);
  });
}
