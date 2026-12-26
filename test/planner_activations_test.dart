import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/models/activation_import.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/planner/planner_activations.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/gugik_tiles.dart';
import 'package:qth_dashboard/widgets/bandplan_screen.dart';
import 'package:qth_dashboard/widgets/program_guide_screen.dart';

import 'planner_test_support.dart';

String _f(String name, String v) => '<$name:${v.length}>$v';

final _adif = '<ADIF_VER:5>3.1.4\n<EOH>\n'
    '${_f('CALL', 'SP9AB')}${_f('QSO_DATE', '20250714')}${_f('MY_SOTA_REF', 'SP/BZ-005')}<EOR>\n'
    '${_f('CALL', 'DL1X')}${_f('QSO_DATE', '20250714')}${_f('MY_SOTA_REF', 'SP/BZ-005')}<EOR>\n'
    '${_f('CALL', 'G4X')}${_f('QSO_DATE', '20250801')}${_f('MY_SOTA_REF', 'SP/BZ-001')}<EOR>\n';

void main() {
  setUpAll(initPlannerStorage);

  final act = ActivationService.instance;
  setUp(() async {
    await GetStorage().remove(ActivationService.activationsKey);
    act.init();
  });
  tearDown(() => act.clearAll());

  Future<PlannerController> pump(WidgetTester tester,
      {PlannerActivationIo io = const PlannerActivationIo(), Future<bool> Function(Uri)? openLink}) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    clearWaypoints();
    await GetStorage().write(PlannerController.tilesKey, PlannerTiles.basemap.name);
    await GetStorage().write(PlannerController.dayModeKey, true);
    final c = PlannerController(
        data: FakePlannerData(tables: {PoiCategory.sota: fakeTable([('SP/BZ-005', 'Turbacz', 49.54, 20.11)])}));
    await tester.pumpWidget(
        PlannerApp(controller: c, basemapStore: fakeBasemapStore(), activationIo: io, openLink: openLink));
    await tester.pumpAndSettle();
    return c;
  }

  Future<void> openMore(WidgetTester tester, String item) async {
    await tester.tap(find.byKey(const ValueKey('planner_more_menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(item));
  }

  testWidgets('menu: Get the Android app opens the server\'s /android/ download page', (tester) async {
    final opened = <Uri>[];
    await pump(tester, openLink: (u) async {
      opened.add(u);
      return true;
    });
    await openMore(tester, 'Get the Android app (APK)');
    await tester.pumpAndSettle();
    expect(opened, hasLength(1));
    expect(opened.single, Uri.base.resolve('/android/'), reason: 'same server, outside the planner routes');
    expect(opened.single.path, '/android/');
  });

  testWidgets('menu: Program guides opens the read-only programs list', (tester) async {
    await pump(tester);
    await openMore(tester, 'Program guides');
    await tester.pumpAndSettle();
    expect(find.byType(ProgramListScreen), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('programGuide_sota')));
    await tester.pumpAndSettle();
    expect(find.text('SOTA guide'), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing, reason: 'no reference: nothing to tick');
  });

  testWidgets('menu: Bandplan opens the reference, region from the map centre', (tester) async {
    await pump(tester);
    await openMore(tester, 'Bandplan');
    await tester.pumpAndSettle();
    expect(find.byType(BandplanScreen), findsOneWidget);
    expect(find.textContaining('from the map centre'), findsOneWidget);
    expect(find.byKey(const ValueKey('bandRow_20m')), findsOneWidget);
  });

  testWidgets('aerial photo source: chosen from the menu, persisted, attribution shown', (tester) async {
    final c = await pump(tester);
    QthMap map() => tester.widget<QthMap>(find.byType(QthMap));
    expect(find.text(GugikOrtho.attribution), findsNothing);

    await tester.tap(find.byTooltip('Map background'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<PlannerTiles>, PlannerTiles.ortho.label));
    await tester.pumpAndSettle();

    expect(c.tiles, PlannerTiles.ortho);
    expect(GetStorage().read<String>(PlannerController.tilesKey), PlannerTiles.ortho.name);
    expect(map().tiles, GugikOrtho.tiles);
    expect(map().showBasemap, isTrue, reason: 'basemap under the photo outside Poland');
    expect(find.text(GugikOrtho.attribution), findsOneWidget);
    expect(find.text(PlannerTiles.ortho.shortLabel), findsOneWidget); // toolbar
    expect(tester.takeException(), isNull);

    // Narrow window: toolbar with the extra menu and the ortho label still fits.
    tester.view.physicalSize = const Size(800, 700);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('import ADIF: spinner while checking → preview → merge', (tester) async {
    final gate = Completer<void>();
    ActivationImportScan? checked;
    final io = PlannerActivationIo(
      pick: () async => (name: 'log.adi', text: _adif),
      checkRefs: (scan) async {
        checked = scan;
        await gate.future;
        return finishActivationImport(scan, knownRef: (c, ref) => ref == 'SP/BZ-005');
      },
      now: () => DateTime(2026, 12, 20),
    );
    await pump(tester, io: io);
    await openMore(tester, 'Import activations (ADIF / backup)…');
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('planner_activation_busy')), findsOneWidget);
    expect(find.text('Reading log.adi…'), findsOneWidget);
    expect(checked?.records, 3);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('planner_activation_busy')), findsNothing);
    expect(find.byKey(const ValueKey('planner_activation_preview')), findsOneWidget);
    expect(find.textContaining('3 QSOs → 1 activation day on 1 reference'), findsOneWidget);
    expect(find.textContaining('1 unknown reference (not imported): SOTA SP/BZ-001'), findsOneWidget);
    expect(act.log.isEmpty, isTrue, reason: 'nothing stored before Import');

    await tester.tap(find.byKey(const ValueKey('planner_activation_import')));
    await tester.pumpAndSettle();
    expect(act.log.datesFor(PoiCategory.sota, 'SP/BZ-005'), [DateTime(2025, 7, 14)]);
    expect(act.log.datesFor(PoiCategory.sota, 'SP/BZ-001'), isEmpty);
    expect(find.text('Added 1 activation date.'), findsOneWidget);
  });

  testWidgets('import: cancel in the preview stores nothing; unknown file → message', (tester) async {
    var text = _adif;
    final io = PlannerActivationIo(
      pick: () async => (name: 'x', text: text),
      checkRefs: (scan) async => finishActivationImport(scan),
      now: () => DateTime(2026, 12, 20),
    );
    await pump(tester, io: io);
    await openMore(tester, 'Import activations (ADIF / backup)…');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(act.log.isEmpty, isTrue);

    text = 'hello, not a log';
    await openMore(tester, 'Import activations (ADIF / backup)…');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('planner_activation_preview')), findsNothing);
    expect(find.byKey(const ValueKey('planner_activation_busy')), findsNothing);
    expect(find.byType(SnackBar), findsOneWidget);
  });

  testWidgets('export: JSON backup round-trips; empty log → message', (tester) async {
    final saved = <(String, String)>[];
    final io = PlannerActivationIo(
      save: (json, name) async {
        saved.add((name, json));
        return true;
      },
      now: () => DateTime(2026, 12, 20),
    );
    await pump(tester, io: io);
    await openMore(tester, 'Export activations…');
    await tester.pumpAndSettle();
    expect(saved, isEmpty);
    expect(find.text('No activations, ratings or notes to export.'), findsOneWidget);

    await act.addActivation(PoiCategory.sota, 'SP/BZ-005', DateTime(2025, 7, 14));
    await act.addActivation(PoiCategory.sota, 'SP/BZ-005', DateTime(2026, 6, 1));
    await act.addActivation(PoiCategory.pota, 'PL-0001', DateTime(2025, 8, 2));
    await openMore(tester, 'Export activations…');
    await tester.pumpAndSettle();
    expect(saved, hasLength(1));
    expect(saved.single.$1, 'qth_activations_20261220.json');
    expect(find.textContaining('Saved qth_activations_20261220.json (2 references, 3 dates)'), findsOneWidget);

    // What was written imports back to the same log.
    final back = parseActivationJson(saved.single.$2);
    expect(back.format, ActivationImportFormat.json);
    expect(back.log.datesFor(PoiCategory.sota, 'SP/BZ-005'), [DateTime(2025, 7, 14), DateTime(2026, 6, 1)]);
    expect(back.log.datesFor(PoiCategory.pota, 'PL-0001'), [DateTime(2025, 8, 2)]);
    expect(back.log.dateCount, 3);
    expect(ActivationLog.decode(saved.single.$2).refCount, 2);
  });

  testWidgets('backup v2: favourites + notes exported; import previews note changes and merges', (tester) async {
    final saved = <String>[];
    String? fileText;
    final io = PlannerActivationIo(
      save: (json, name) async {
        saved.add(json);
        return true;
      },
      pick: () async => (name: 'b.json', text: fileText!),
      now: () => DateTime(2026, 12, 20),
    );
    addTearDown(() async {
      await act.setFavourite(PoiCategory.sota, 'SP/BZ-005', false);
      await act.setNote(PoiCategory.sota, 'SP/BZ-005', '');
      await act.setNote(PoiCategory.sota, 'SP/BZ-001', '');
    });
    await act.setFavourite(PoiCategory.sota, 'SP/BZ-005', true);
    await act.setNote(PoiCategory.sota, 'SP/BZ-005', 'Mine');
    await pump(tester, io: io);
    await openMore(tester, 'Export activations…');
    await tester.pumpAndSettle();
    expect(find.textContaining('1 favourite, 1 note'), findsOneWidget, reason: 'exported without activations');
    final back = parseActivationJson(saved.single);
    expect(back.user!.isFavourite(PoiCategory.sota, 'SP/BZ-005'), isTrue);

    final other = PoiUserData()
      ..setFavourite(PoiCategory.sota, 'SP/BZ-001', true)
      ..setNote(PoiCategory.sota, 'SP/BZ-005', 'Theirs')
      ..setNote(PoiCategory.sota, 'SP/BZ-001', 'New');
    fileText = ActivationLog().encode(user: other);
    await openMore(tester, 'Import activations (ADIF / backup)…');
    await tester.pumpAndSettle();
    expect(find.textContaining('Favourites: 1 (1 new). Notes: 2 — 1 added, 1 note would change'), findsOneWidget);
    expect(act.noteFor(PoiCategory.sota, 'SP/BZ-005'), 'Mine', reason: 'nothing stored before Import');
    await tester.tap(find.byKey(const ValueKey('planner_activation_import')));
    await tester.pumpAndSettle();
    expect(act.isFavourite(PoiCategory.sota, 'SP/BZ-001'), isTrue);
    expect(act.noteFor(PoiCategory.sota, 'SP/BZ-005'), 'Mine\n---\nTheirs');
    expect(find.text('Added 1 favourite, 1 note; 1 note updated.'), findsOneWidget);
    await act.setFavourite(PoiCategory.sota, 'SP/BZ-001', false);
  });

  testWidgets('menu opens the licences page (map / data credits)', (tester) async {
    await pump(tester);
    await openMore(tester, 'Licences & data credits');
    await tester.pumpAndSettle();
    expect(find.byType(LicensePage), findsOneWidget);
  });
}
