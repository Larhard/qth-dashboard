import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/planner/poi_details.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/theme/palette.dart';
import 'package:qth_dashboard/utils/formatting.dart';
import 'package:qth_dashboard/widgets/activation_filter_chip.dart';
import 'package:qth_dashboard/widgets/city_detail_sheet.dart';
import 'package:qth_dashboard/widgets/poi_user_block.dart';
import 'package:qth_dashboard/widgets/ref_detail_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_poi_user_block_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  final svc = ActivationService.instance;
  const ref = 'llro-0156'; // a lower-case table code
  const hel = PortCity(name: 'Hel', country: 'PL', lat: 54.6, lon: 18.8, portType: 'HBR');
  final helId = poiPlaceId('Hel', 54.6, 18.8);

  setUpAll(() async {
    await GetStorage.init();
    await GetStorage().erase();
    svc.init();
  });

  setUp(() async {
    await GetStorage().erase();
    svc.init();
  });

  void tall(WidgetTester t) {
    t.view.physicalSize = const Size(1080, 6000); // lazy ListView lays out everything
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
  }

  Future<void> pumpRefSheet(WidgetTester t, {bool day = true}) async {
    tall(t);
    final hit = PoiHit.ref(PoiCategory.llota, HamRef(ref: ref, name: 'Lagoon', lat: 45.1, lon: 25.1), 45.1, 25.1);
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

  Future<void> pumpCitySheet(WidgetTester t) async {
    tall(t);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CityDetailSheet(
          nc: (city: hel, distKm: 1.0, bearingDeg: 0.0),
          dayMode: true,
          position: null,
          speedUnit: SpeedUnit.metric,
          coordFormat: CoordFormat.degDec,
          locatorType: LocatorType.maidenhead,
        ),
      ),
    ));
  }

  Future<void> writeNote(WidgetTester t, String text) async {
    await t.enterText(find.byKey(const ValueKey('noteField')), text);
    await t.tap(find.byKey(const ValueKey('noteSave')));
    await t.pumpAndSettle();
  }

  testWidgets('ref sheet: star toggles a favourite (any letter case), no confirmation', (t) async {
    await pumpRefSheet(t);
    expect(find.byIcon(Icons.star_border), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('favToggle')));
    await t.pump();
    expect(svc.isFavourite(PoiCategory.llota, 'LLRO-0156'), isTrue);
    expect(GetStorage().read<List>(ActivationService.favouritesKey), ['llota|LLRO-0156']);
    expect(find.byIcon(Icons.star), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);

    // Removing a favourite with a note: no confirm, the note stays.
    await svc.setNote(PoiCategory.llota, ref, 'Kayak from the beach');
    await t.tap(find.byKey(const ValueKey('favToggle')));
    await t.pump();
    expect(find.byType(AlertDialog), findsNothing);
    expect(svc.isFavourite(PoiCategory.llota, ref), isFalse);
    expect(svc.noteFor(PoiCategory.llota, ref), 'Kayak from the beach');
  });

  testWidgets('ref sheet: add, edit and delete (with confirm) a note', (t) async {
    await pumpRefSheet(t);
    expect(find.text('NOTE'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('noteAdd')));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('noteField')), findsOneWidget);
    // Cancel keeps nothing.
    await t.enterText(find.byKey(const ValueKey('noteField')), 'draft');
    await t.tap(find.byKey(const ValueKey('noteCancel')));
    await t.pumpAndSettle();
    expect(svc.noteFor(PoiCategory.llota, ref), isNull);

    await t.tap(find.byKey(const ValueKey('noteAdd')));
    await t.pumpAndSettle();
    await writeNote(t, '  Parking at the dam\nGate code 1234  ');
    expect(svc.noteFor(PoiCategory.llota, 'LLRO-0156'), 'Parking at the dam\nGate code 1234');
    expect(find.text('Parking at the dam\nGate code 1234'), findsOneWidget);

    await t.tap(find.byKey(const ValueKey('noteEdit')));
    await t.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'Parking at the dam\nGate code 1234'), findsOneWidget,
        reason: 'editor opens with the current text');
    await writeNote(t, 'Parking at the dam');
    expect(svc.noteFor(PoiCategory.llota, ref), 'Parking at the dam');

    // Delete asks first.
    await t.tap(find.byKey(const ValueKey('noteDelete')));
    await t.pumpAndSettle();
    expect(find.text('Delete note?'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('noteDeleteCancel')));
    await t.pumpAndSettle();
    expect(svc.noteFor(PoiCategory.llota, ref), 'Parking at the dam');
    await t.tap(find.byKey(const ValueKey('noteDelete')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('noteDeleteConfirm')));
    await t.pumpAndSettle();
    expect(svc.noteFor(PoiCategory.llota, ref), isNull);
    expect(find.byKey(const ValueKey('noteAdd')), findsOneWidget);
  });

  testWidgets('clearing the text of an existing note also asks before deleting', (t) async {
    await svc.setNote(PoiCategory.llota, ref, 'Keep me');
    await pumpRefSheet(t);
    await t.tap(find.byKey(const ValueKey('noteEdit')));
    await t.pumpAndSettle();
    await writeNote(t, '   ');
    expect(find.text('Delete note?'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('noteDeleteCancel')));
    await t.pumpAndSettle();
    expect(svc.noteFor(PoiCategory.llota, ref), 'Keep me');
  });

  testWidgets('city / port sheet: star and note keyed by name + coordinates', (t) async {
    await pumpCitySheet(t);
    await t.tap(find.byKey(const ValueKey('favToggle')));
    await t.pump();
    expect(svc.isFavourite(PoiCategory.port, helId), isTrue);
    await t.tap(find.byKey(const ValueKey('noteAdd')));
    await t.pumpAndSettle();
    await writeNote(t, 'Fuel at the east quay');
    expect(svc.noteFor(PoiCategory.port, helId), 'Fuel at the east quay');
    expect(find.text('Fuel at the east quay'), findsOneWidget);
  });

  testWidgets('planner details (web-safe sheet) show star and note too', (t) async {
    tall(t);
    await svc.setNote(PoiCategory.cityRegional, poiPlaceId('Kraków', 50.06, 19.94), 'Old town');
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
    expect(find.byKey(const ValueKey('favToggle')), findsOneWidget);
    expect(find.text('Old town'), findsOneWidget, reason: 'city tiers share notes');
  });

  testWidgets('night: star and note editor stay pure red / black', (t) async {
    await svc.setFavourite(PoiCategory.llota, ref, true);
    await pumpRefSheet(t, day: false);
    final star = t.widget<Icon>(find.descendant(of: find.byKey(const ValueKey('favToggle')), matching: find.byType(Icon)));
    bool pureRed(Color c) {
      final v = c.toARGB32();
      return ((v >> 8) & 0xFF) == 0 && (v & 0xFF) == 0;
    }

    expect(pureRed(star.color!), isTrue);
    await t.tap(find.byKey(const ValueKey('noteAdd')));
    await t.pumpAndSettle();
    final dialog = t.widget<AlertDialog>(find.byType(AlertDialog));
    expect(dialog.backgroundColor, Palette(false).sheetBg);
    final field = t.widget<TextField>(find.byKey(const ValueKey('noteField')));
    expect(pureRed(field.style!.color!), isTrue);
    expect(field.maxLength, PoiUserData.maxNoteLength);
    expect(find.byType(PoiNoteBlock), findsOneWidget);
  });

  testWidgets('T2-2 / U2-1: a merged note longer than the limit opens whole; Save keeps it; the dialog scrolls',
      (t) async {
    await svc.setNote(PoiCategory.llota, ref, 'a' * 1500);
    await svc.mergeUserData(PoiUserData()..setNote(PoiCategory.llota, ref, 'b' * 1500));
    final merged = svc.noteFor(PoiCategory.llota, ref)!;
    expect(merged.length, greaterThan(PoiUserData.maxNoteLength));
    await pumpRefSheet(t);
    await t.tap(find.byKey(const ValueKey('noteEdit')));
    await t.pumpAndSettle();
    final field = t.widget<TextField>(find.byKey(const ValueKey('noteField')));
    expect(field.maxLength, merged.length, reason: 'the editor never truncates the current text');
    expect(field.controller!.text, merged);
    expect(t.widget<AlertDialog>(find.byType(AlertDialog)).scrollable, isTrue,
        reason: 'title, field and buttons scroll together above the keyboard');
    await t.tap(find.byKey(const ValueKey('noteSave')));
    await t.pumpAndSettle();
    expect(svc.noteFor(PoiCategory.llota, ref), merged);
  });

  group('S15: 3-level rating control and rating filter chip', () {
    bool pureRed(Color c) {
      final v = c.toARGB32();
      return ((v >> 8) & 0xFF) == 0 && (v & 0xFF) == 0;
    }

    Icon iconIn(WidgetTester t, String key) =>
        t.widget<Icon>(find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(Icon)));

    testWidgets('default → avoid → favourite → default; the levels exclude each other', (t) async {
      await pumpRefSheet(t);
      expect(svc.ratingFor(PoiCategory.llota, ref), PoiRating.none);
      expect(find.byIcon(poiAvoidIcon), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('avoidToggle')));
      await t.pump();
      expect(svc.ratingFor(PoiCategory.llota, 'LLRO-0156'), PoiRating.avoid);
      expect(GetStorage().read<List>(ActivationService.avoidKey), ['llota|LLRO-0156']);
      expect(find.byType(AlertDialog), findsNothing, reason: 'no confirmation');

      await t.tap(find.byKey(const ValueKey('favToggle')));
      await t.pump();
      expect(svc.ratingFor(PoiCategory.llota, ref), PoiRating.favourite, reason: 'favourite replaces avoid');
      expect(GetStorage().read<List>(ActivationService.avoidKey), isEmpty);
      expect(find.byIcon(Icons.star), findsOneWidget);

      await t.tap(find.byKey(const ValueKey('avoidToggle')));
      await t.pump();
      expect(svc.ratingFor(PoiCategory.llota, ref), PoiRating.avoid, reason: 'avoid replaces favourite');
      expect(find.byIcon(Icons.star_border), findsOneWidget);

      await t.tap(find.byKey(const ValueKey('avoidToggle')));
      await t.pump();
      expect(svc.ratingFor(PoiCategory.llota, ref), PoiRating.none, reason: 'tapping the lit one clears it');
    });

    testWidgets('city / port sheet rates by name + coordinates', (t) async {
      await pumpCitySheet(t);
      await t.tap(find.byKey(const ValueKey('avoidToggle')));
      await t.pump();
      expect(svc.isAvoided(PoiCategory.port, helId), isTrue);
    });

    testWidgets('night: both rating buttons, on and off, stay pure red', (t) async {
      await pumpRefSheet(t, day: false);
      expect(pureRed(iconIn(t, 'avoidToggle').color!), isTrue);
      expect(pureRed(iconIn(t, 'favToggle').color!), isTrue);
      await svc.setAvoided(PoiCategory.llota, ref, true);
      await t.pump();
      expect(pureRed(iconIn(t, 'avoidToggle').color!), isTrue);
      await svc.setFavourite(PoiCategory.llota, ref, true);
      await t.pump();
      expect(pureRed(iconIn(t, 'favToggle').color!), isTrue);
    });

    for (final day in [true, false]) {
      testWidgets('rating filter chip (${day ? 'day' : 'night'}): menu of 3 modes, persisted, icon per mode',
          (t) async {
        Future<void> pump() => t.pumpWidget(MaterialApp(
              home: Scaffold(
                body: ValueListenableBuilder<int>(
                  valueListenable: svc.revision,
                  builder: (_, __, ___) => RatingFilterChip(dayMode: day),
                ),
              ),
            ));
        await pump();
        expect(svc.ratingFilter, PoiRatingFilter.normal);
        expect(find.byIcon(Icons.star_border), findsOneWidget);
        await t.tap(find.byKey(const ValueKey('ratingFilterChip')));
        await t.pumpAndSettle();
        for (final f in PoiRatingFilter.values) {
          expect(find.text(f.menuLabel), findsOneWidget);
        }
        if (!day) {
          for (final f in PoiRatingFilter.values) {
            final text = t.widget<Text>(find.text(f.menuLabel));
            expect(pureRed(text.style!.color!), isTrue, reason: f.menuLabel);
          }
        }
        await t.tap(find.byKey(const ValueKey('ratingFilter_all')));
        await t.pumpAndSettle();
        expect(svc.ratingFilter, PoiRatingFilter.all);
        expect(GetStorage().read<String>(ActivationService.ratingFilterKey), 'all');
        expect(find.byIcon(Icons.visibility_outlined), findsOneWidget);
        if (!day) expect(pureRed(t.widget<Icon>(find.byIcon(Icons.visibility_outlined)).color!), isTrue);
        await t.tap(find.byKey(const ValueKey('ratingFilterChip')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('ratingFilter_favourites')));
        await t.pumpAndSettle();
        expect(svc.favouritesOnly, isTrue);
        expect(find.byIcon(Icons.star), findsOneWidget);
      });
    }
  });
}
