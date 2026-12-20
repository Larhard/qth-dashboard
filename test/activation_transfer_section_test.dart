import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/activation_import.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/widgets/activation_transfer_section.dart';

const _adif = 'Test log\n<ADIF_VER:5>3.1.4<EOH>\n'
    '<CALL:4>SP9A<QSO_DATE:8>20250714<MY_SOTA_REF:9>SP/BT-001<EOR>\n'
    '<CALL:4>SP9B<QSO_DATE:8>20250714<MY_SOTA_REF:9>SP/BT-001<EOR>\n'
    '<CALL:4>SP9C<QSO_DATE:8>20250715<MY_SOTA_REF:9>XX/YY-001<EOR>\n'
    '<CALL:4>SP9D<QSO_DATE:8>20250716<SOTA_REF:9>SP/BT-002<EOR>\n';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_activation_transfer_test');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
  final svc = ActivationService.instance;

  setUpAll(() async {
    await GetStorage.init();
    await GetStorage().erase();
    svc.init();
  });

  tearDown(() => svc.clearAll());

  Future<ActivationImportResult> check(ActivationImportScan s) async =>
      finishActivationImport(s, knownRef: (c, ref) => ref != 'XX/YY-001');

  Future<void> pump(WidgetTester tester, Widget section) async {
    tester.view.physicalSize = const Size(480, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ListView(children: [section]))));
  }

  testWidgets('import ADIF via the file picker channel: preview, then merge', (tester) async {
    MethodCall? call;
    messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/file_picker'), (c) async {
      call = c;
      return _adif;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/file_picker'), null));
    await pump(tester, ActivationTransferSection(dayMode: true, checkRefs: check, now: () => DateTime(2026, 1, 1)));
    expect(find.text('None stored yet.'), findsOneWidget);

    await tester.tap(find.text('Import (ADIF / backup)…'));
    await tester.pumpAndSettle();
    expect(call?.method, 'pickTextFile');
    expect(call?.arguments, {'anyType': true}, reason: '.adi / .json have no reliable MIME type');
    expect(find.text('Import activations?'), findsOneWidget);
    expect(find.textContaining('4 QSOs → 1 activation day on 1 reference (SOTA 1).'), findsOneWidget);
    expect(find.textContaining('1 unknown reference (not imported): SOTA XX/YY-001'), findsOneWidget);
    expect(find.textContaining('Dates are UTC from the log.'), findsOneWidget);

    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    expect(svc.datesFor(PoiCategory.sota, 'SP/BT-001'), [DateTime(2025, 7, 14)]);
    expect(svc.isActivated(PoiCategory.sota, 'XX/YY-001'), isFalse);
    expect(svc.isActivated(PoiCategory.sota, 'SP/BT-002'), isFalse, reason: 'chaser QSO');
    expect(find.text('Added 1 activation date.'), findsOneWidget);
    expect(find.text('1 reference · 1 activation date stored'), findsOneWidget);
  });

  testWidgets('cancel in the preview imports nothing; cancelled picker does nothing', (tester) async {
    String? next = _adif;
    await pump(tester,
        ActivationTransferSection(dayMode: false, pickText: () async => next, checkRefs: check));
    await tester.tap(find.text('Import (ADIF / backup)…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(svc.log.isEmpty, isTrue);

    next = null;
    await tester.tap(find.text('Import (ADIF / backup)…'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('unknown file → message, no dialog; empty import → Close only', (tester) async {
    var text = 'just some text';
    await pump(tester, ActivationTransferSection(dayMode: true, pickText: () async => text, checkRefs: check));
    await tester.tap(find.text('Import (ADIF / backup)…'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining('Not an ADIF log'), findsOneWidget);

    text = '<CALL:4>SP9A<QSO_DATE:8>20250714<EOR>';
    await tester.tap(find.text('Import (ADIF / backup)…'));
    await tester.pumpAndSettle();
    expect(find.text('Nothing to import'), findsOneWidget);
    expect(find.text('Import'), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
  });

  testWidgets('export backup → JSON named by date that imports back', (tester) async {
    await svc.addActivation(PoiCategory.pota, 'PL-0001', DateTime(2025, 1, 1));
    await svc.addActivation(PoiCategory.sota, 'SP/BT-001', DateTime(2024, 6, 1));
    String? name, content;
    await pump(
        tester,
        ActivationTransferSection(
          dayMode: true,
          now: () => DateTime(2026, 3, 7),
          share: (n, c) async {
            name = n;
            content = c;
          },
        ));
    expect(find.text('2 references · 2 activation dates stored'), findsOneWidget);
    await tester.tap(find.text('Export backup…'));
    await tester.pumpAndSettle();
    expect(name, 'qth_activations_20260307.json');
    expect(ActivationLog.decode(content!).toJson(), svc.log.toJson());

    // Re-importing the backup adds nothing new.
    await pump(tester, ActivationTransferSection(dayMode: true, pickText: () async => content));
    await tester.tap(find.text('Import (ADIF / backup)…'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Backup: 2 activation days on 2 references'), findsOneWidget);
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    expect(find.text('Nothing new — every date was already stored.'), findsOneWidget);
  });

  testWidgets('summary counts favourites and notes even without activations', (tester) async {
    await svc.setFavourite(PoiCategory.sota, 'SP/BZ-001', true);
    await svc.setNote(PoiCategory.pota, 'PL-0001', 'parking by the gate');
    addTearDown(() async {
      await svc.setFavourite(PoiCategory.sota, 'SP/BZ-001', false);
      await svc.setNote(PoiCategory.pota, 'PL-0001', '');
    });
    await pump(tester, ActivationTransferSection(dayMode: true, checkRefs: check, now: () => DateTime(2026, 1, 1)));
    expect(find.text('None stored yet.'), findsNothing);
    expect(find.text('1 favourite · 1 note stored'), findsOneWidget);
  });

  testWidgets('clear all needs the confirmation tick', (tester) async {
    await svc.addActivation(PoiCategory.sota, 'SP/BT-001', DateTime(2024, 6, 1));
    await pump(tester, const ActivationTransferSection(dayMode: true));
    await tester.tap(find.text('Clear all activations…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete all'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget, reason: 'disabled until ticked');
    expect(svc.log.isEmpty, isFalse);

    await tester.tap(find.text('Yes, delete everything'));
    await tester.pump();
    await tester.tap(find.text('Delete all'));
    await tester.pumpAndSettle();
    expect(svc.log.isEmpty, isTrue);
    expect(GetStorage().read<Map>(ActivationService.activationsKey), isEmpty);
    expect(find.text('Clear all activations…'), findsNothing);
  });

  testWidgets('T2-11: favourites only (no activations) export, and the v2 backup imports them back', (tester) async {
    await svc.setFavourite(PoiCategory.sota, 'SP/BZ-001', true);
    await svc.setNote(PoiCategory.pota, 'PL-0001', 'parking by the gate');
    String? content;
    await pump(
        tester,
        ActivationTransferSection(
          dayMode: true,
          now: () => DateTime(2026, 3, 7),
          share: (n, c) async => content = c,
        ));
    await tester.tap(find.text('Export backup…'));
    await tester.pumpAndSettle();
    expect(content, isNotNull, reason: 'favourites / notes alone are worth a backup');
    expect(find.textContaining('No activations'), findsNothing);
    final backup = parseActivationJson(content!);
    expect(backup.format, ActivationImportFormat.json);
    expect(backup.log.isEmpty, isTrue);
    expect(backup.user!.favouriteCount, 1);

    // A fresh phone: everything gone, then the v2 backup is imported.
    await svc.setFavourite(PoiCategory.sota, 'SP/BZ-001', false);
    await svc.setNote(PoiCategory.pota, 'PL-0001', '');
    await svc.clearAll();
    await pump(tester, ActivationTransferSection(dayMode: true, pickText: () async => content));
    await tester.tap(find.text('Import (ADIF / backup)…'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Favourites: 1 (1 new).'), findsOneWidget);
    expect(find.textContaining('Notes: 1 — 1 added'), findsOneWidget);
    expect(find.textContaining('Backup:'), findsNothing, reason: 'no activations in the file');
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    expect(find.text('Added 1 favourite, 1 note.'), findsOneWidget);
    expect(svc.isFavourite(PoiCategory.sota, 'SP/BZ-001'), isTrue);
    expect(svc.noteFor(PoiCategory.pota, 'PL-0001'), 'parking by the gate');
    await svc.setFavourite(PoiCategory.sota, 'SP/BZ-001', false);
    await svc.setNote(PoiCategory.pota, 'PL-0001', '');
  });

  testWidgets('nothing stored → export says so and shares nothing', (tester) async {
    var shared = false;
    await pump(tester, ActivationTransferSection(dayMode: true, share: (_, __) async => shared = true));
    await tester.tap(find.text('Export backup…'));
    await tester.pumpAndSettle();
    expect(shared, isFalse);
    expect(find.text('No activations, favourites or notes to export.'), findsOneWidget);
  });
}
