import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/planner/poi_details.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/theme/palette.dart';
import 'package:qth_dashboard/utils/formatting.dart';
import 'package:qth_dashboard/widgets/ref_activation_block.dart';
import 'package:qth_dashboard/widgets/ref_detail_sheet.dart';

bool _pureRedOrBlack(Color c) {
  final argb = c.toARGB32();
  return ((argb >> 8) & 0xFF) == 0 && (argb & 0xFF) == 0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_act_block_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  final svc = ActivationService.instance;
  final today = DateTime(2026, 12, 20);
  const ref = 'SP/BZ-005';

  setUpAll(() async {
    await GetStorage.init();
    await GetStorage().erase();
    svc.init();
  });

  setUp(() async {
    await svc.clearActivations(PoiCategory.sota, ref);
  });

  group('activationAgeText', () {
    test('days, months, years', () {
      expect(activationAgeText(today, today), 'today');
      expect(activationAgeText(DateTime(2026, 12, 21), today), 'today'); // future → today
      expect(activationAgeText(DateTime(2026, 12, 19), today), 'yesterday');
      expect(activationAgeText(DateTime(2026, 12, 8), today), '12 days ago');
      expect(activationAgeText(DateTime(2026, 11, 20), today), '30 days ago');
      expect(activationAgeText(DateTime(2026, 11, 19), today), '1 month ago');
      expect(activationAgeText(DateTime(2026, 7, 14), today), '5 months ago');
      expect(activationAgeText(DateTime(2025, 12, 21), today), '11 months ago');
      expect(activationAgeText(DateTime(2025, 12, 20), today), '1 year ago');
      expect(activationAgeText(DateTime(2023, 1, 1), today), '3 years ago');
      // Month boundary with a shorter month: 31 Jan → 1 Mar is 29 days.
      expect(activationAgeText(DateTime(2026, 1, 31), DateTime(2026, 3, 1)), '29 days ago');
    });
  });

  Future<void> pumpSheet(WidgetTester t, {PoiCategory cat = PoiCategory.sota, bool day = true}) async {
    t.view.physicalSize = const Size(1080, 6000); // tall: the lazy ListView lays out everything
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    final hit = PoiHit.ref(cat, HamRef(ref: ref, name: 'Turbacz', lat: 49.54, lon: 20.11), 49.54, 20.11);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: RefDetailSheet(
          hit: hit,
          dayMode: day,
          position: null,
          speedUnit: SpeedUnit.metric,
          coordFormat: CoordFormat.degDec,
          locatorType: LocatorType.maidenhead,
        ),
      ),
    ));
  }

  Future<void> pumpBlock(WidgetTester t, {bool day = true}) async {
    t.view.physicalSize = const Size(600, 1600);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: RefActivationBlock(
              category: PoiCategory.sota, ref: ref, dayMode: day, clock: () => DateTime(2026, 12, 20, 15)),
        ),
      ),
    ));
  }

  testWidgets('sheet shows the block; Mark activated adds today and persists', (t) async {
    await pumpSheet(t);
    expect(find.text('YOUR ACTIVATIONS'), findsOneWidget);
    expect(find.text('Not activated yet'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('actMark')));
    await t.pumpAndSettle();
    final now = dayOf(DateTime.now());
    expect(svc.datesFor(PoiCategory.sota, ref), [now]);
    expect(find.text('Last activated: ${dayKey(now)} (today)'), findsOneWidget);
    expect(find.text('Activated today'), findsOneWidget, reason: 'second tap would be a no-op');
    expect(
        (GetStorage().read<Map>(ActivationService.activationsKey)!)['sota|$ref'], [dayKey(now)]);
  });

  testWidgets('Mark activated offers Undo (stray tap); Undo removes only that day', (t) async {
    await svc.addActivation(PoiCategory.sota, ref, DateTime(2025, 7, 14));
    await pumpBlock(t);
    expect(find.byKey(const ValueKey('actUndo')), findsNothing);
    await t.tap(find.byKey(const ValueKey('actMark')));
    await t.pumpAndSettle();
    expect(svc.datesFor(PoiCategory.sota, ref), [DateTime(2025, 7, 14), DateTime(2026, 12, 20)]);
    expect(find.byKey(const ValueKey('actUndo')), findsOneWidget);
    expect(t.getSize(find.byKey(const ValueKey('actUndo'))).height, greaterThanOrEqualTo(48));
    await t.tap(find.byKey(const ValueKey('actUndo')));
    await t.pumpAndSettle();
    expect(svc.datesFor(PoiCategory.sota, ref), [DateTime(2025, 7, 14)]);
    expect(find.byKey(const ValueKey('actUndo')), findsNothing);
    expect(find.text('Mark activated'), findsOneWidget);
  });

  testWidgets('remove buttons are ≥48 dp targets', (t) async {
    await svc.addActivation(PoiCategory.sota, ref, DateTime(2025, 7, 14));
    await pumpBlock(t);
    final s = t.getSize(find.byKey(const ValueKey('actRemove_2025-07-14')));
    expect(s.width, greaterThanOrEqualTo(48));
    expect(s.height, greaterThanOrEqualTo(48));
  });

  testWidgets('cities / ports: no activation block', (t) async {
    await pumpSheet(t, cat: PoiCategory.port);
    expect(find.byType(RefActivationBlock), findsNothing);

    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PlannerPoiDetails(
          hit: PoiHit.city(
              PoiCategory.cityLarge, const City(name: 'Kraków', country: 'PL', lat: 50.06, lon: 19.94), 50, 20),
          dayMode: true,
          onAddWaypoint: () {},
        ),
      ),
    ));
    expect(find.byType(RefActivationBlock), findsNothing);
    expect(find.text('YOUR ACTIVATIONS'), findsNothing);
  });

  testWidgets('pick another date (not in the future)', (t) async {
    await pumpBlock(t);
    await t.tap(find.byKey(const ValueKey('actPickDate')));
    await t.pumpAndSettle();
    final picker = find.byType(DatePickerDialog);
    expect(picker, findsOneWidget);
    // Tomorrow is past lastDate: disabled, tapping does nothing.
    await t.tap(find.descendant(of: picker, matching: find.text('21')));
    await t.pump();
    await t.tap(find.descendant(of: picker, matching: find.text('14')));
    await t.pump();
    await t.tap(find.descendant(of: picker, matching: find.text('Mark activated')));
    await t.pumpAndSettle();
    expect(svc.datesFor(PoiCategory.sota, ref), [DateTime(2026, 12, 14)]);
    expect(find.text('Last activated: 2026-12-14 (6 days ago)'), findsOneWidget);
  });

  testWidgets('long press on Mark activated opens the picker; cancel adds nothing', (t) async {
    await pumpBlock(t);
    await t.longPress(find.byKey(const ValueKey('actMark')));
    await t.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(svc.datesFor(PoiCategory.sota, ref), isEmpty);
  });

  testWidgets('remove asks first; Cancel keeps, Remove deletes', (t) async {
    await svc.addActivation(PoiCategory.sota, ref, DateTime(2025, 7, 14));
    await svc.addActivation(PoiCategory.sota, ref, DateTime(2026, 6, 1));
    await pumpBlock(t);
    expect(find.text('Last activated: 2026-06-01 (6 months ago)'), findsOneWidget);
    // Newest first.
    final y1 = t.getTopLeft(find.byKey(const ValueKey('actDate_2026-06-01'))).dy;
    final y2 = t.getTopLeft(find.byKey(const ValueKey('actDate_2025-07-14'))).dy;
    expect(y1, lessThan(y2));

    await t.tap(find.byKey(const ValueKey('actRemove_2026-06-01')));
    await t.pumpAndSettle();
    expect(find.text('Remove activation?'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('actRemoveCancel')));
    await t.pumpAndSettle();
    expect(svc.datesFor(PoiCategory.sota, ref).length, 2);

    await t.tap(find.byKey(const ValueKey('actRemove_2026-06-01')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('actRemoveConfirm')));
    await t.pumpAndSettle();
    expect(svc.datesFor(PoiCategory.sota, ref), [DateTime(2025, 7, 14)]);
    expect(find.byKey(const ValueKey('actDate_2026-06-01')), findsNothing);
    expect(find.text('Last activated: 2025-07-14 (1 year ago)'), findsOneWidget);
  });

  testWidgets('history: 5 newest, then "n more" expands', (t) async {
    for (var m = 1; m <= 7; m++) {
      await svc.addActivation(PoiCategory.sota, ref, DateTime(2026, m, 1));
    }
    await pumpBlock(t);
    expect(find.byKey(const ValueKey('actDate_2026-07-01')), findsOneWidget);
    expect(find.byKey(const ValueKey('actDate_2026-03-01')), findsOneWidget);
    expect(find.byKey(const ValueKey('actDate_2026-02-01')), findsNothing);
    expect(find.text('2 more…'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('actShowAll')));
    await t.pump();
    expect(find.byKey(const ValueKey('actDate_2026-01-01')), findsOneWidget);
    expect(find.text('Show fewer'), findsOneWidget);
  });

  testWidgets('rebuilds when activations change elsewhere (revision)', (t) async {
    await pumpBlock(t, day: false);
    expect(find.text('Not activated yet'), findsOneWidget);
    await svc.addActivation(PoiCategory.sota, ref, DateTime(2026, 12, 1));
    await t.pump();
    expect(find.text('Last activated: 2026-12-01 (19 days ago)'), findsOneWidget);
  });

  test('date picker theme at night is strict pure red / black', () {
    final th = activationPickerTheme(const Palette(false));
    final s = th.colorScheme;
    final roles = <String, Color>{
      'primary': s.primary, 'onPrimary': s.onPrimary, 'primaryContainer': s.primaryContainer,
      'onPrimaryContainer': s.onPrimaryContainer, 'secondary': s.secondary, 'onSecondary': s.onSecondary,
      'secondaryContainer': s.secondaryContainer, 'onSecondaryContainer': s.onSecondaryContainer,
      'tertiary': s.tertiary, 'onTertiary': s.onTertiary, 'tertiaryContainer': s.tertiaryContainer,
      'onTertiaryContainer': s.onTertiaryContainer, 'error': s.error, 'onError': s.onError,
      'errorContainer': s.errorContainer, 'onErrorContainer': s.onErrorContainer,
      'surface': s.surface, 'onSurface': s.onSurface, 'onSurfaceVariant': s.onSurfaceVariant,
      'surfaceDim': s.surfaceDim, 'surfaceBright': s.surfaceBright,
      'surfaceContainerLowest': s.surfaceContainerLowest, 'surfaceContainerLow': s.surfaceContainerLow,
      'surfaceContainer': s.surfaceContainer, 'surfaceContainerHigh': s.surfaceContainerHigh,
      'surfaceContainerHighest': s.surfaceContainerHighest, 'outline': s.outline,
      'outlineVariant': s.outlineVariant, 'shadow': s.shadow, 'scrim': s.scrim,
      'inverseSurface': s.inverseSurface, 'onInverseSurface': s.onInverseSurface,
      'inversePrimary': s.inversePrimary, 'surfaceTint': s.surfaceTint,
      'dp.background': th.datePickerTheme.backgroundColor!,
      'dp.headerBg': th.datePickerTheme.headerBackgroundColor!,
      'dp.headerFg': th.datePickerTheme.headerForegroundColor!,
      'dp.divider': th.datePickerTheme.dividerColor!,
      'text.bodyMedium': th.textTheme.bodyMedium!.color!,
      'text.headlineLarge': th.textTheme.headlineLarge!.color!,
    };
    final leaks = [for (final e in roles.entries) if (!_pureRedOrBlack(e.value)) e.key];
    expect(leaks, isEmpty, reason: 'night picker roles leak green/blue: $leaks');
  });

  testWidgets('night: the picker opens themed (no exceptions)', (t) async {
    await pumpBlock(t, day: false);
    await t.tap(find.byKey(const ValueKey('actPickDate')));
    await t.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget);
    final th = Theme.of(t.element(find.byType(DatePickerDialog)));
    expect(_pureRedOrBlack(th.colorScheme.primary), isTrue);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  });
}
