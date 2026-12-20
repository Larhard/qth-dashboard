import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/services/activation_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_activation_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  final svc = ActivationService.instance;

  setUpAll(() async {
    await GetStorage.init();
    await GetStorage().erase();
    svc.init();
  });

  test('add / remove / clear persist and survive a reload', () async {
    var bumps = 0;
    void l() => bumps++;
    svc.revision.addListener(l);
    await svc.addActivation(PoiCategory.sota, 'SP/BT-001', DateTime(2025, 7, 14, 9));
    await svc.addActivation(PoiCategory.sota, 'SP/BT-001', DateTime(2024, 6, 1));
    await svc.addActivation(PoiCategory.sota, 'SP/BT-001', DateTime(2025, 7, 14, 20)); // same day
    await svc.addActivation(PoiCategory.pota, 'PL-0001', DateTime(2025, 1, 1));
    await svc.removeActivation(PoiCategory.pota, 'PL-0002', DateTime(2025, 1, 1)); // no-op
    expect(bumps, 3, reason: 'one bump per real change only');
    svc.revision.removeListener(l);

    expect(GetStorage().read<Map>(ActivationService.activationsKey), {
      'sota|SP/BT-001': ['2024-06-01', '2025-07-14'],
      'pota|PL-0001': ['2025-01-01'],
    });

    svc.init(); // reload from storage
    expect(svc.isActivated(PoiCategory.sota, 'SP/BT-001'), isTrue);
    expect(svc.lastActivation(PoiCategory.sota, 'SP/BT-001'), DateTime(2025, 7, 14));
    expect(svc.datesFor(PoiCategory.sota, 'SP/BT-001'), [DateTime(2024, 6, 1), DateTime(2025, 7, 14)]);
    expect(svc.refsFor(PoiCategory.pota), {'PL-0001'});

    await svc.clearActivations(PoiCategory.pota, 'PL-0001');
    await svc.removeActivation(PoiCategory.sota, 'SP/BT-001', DateTime(2024, 6, 1));
    svc.init();
    expect(svc.isActivated(PoiCategory.pota, 'PL-0001'), isFalse);
    expect(svc.datesFor(PoiCategory.sota, 'SP/BT-001'), [DateTime(2025, 7, 14)]);
  });

  test('filter persists; hiddenRefs / markFor follow it', () async {
    expect(svc.filter, ActivationFilter.all);
    final today = DateTime(2025, 9, 1);
    expect(svc.hiddenRefs(PoiCategory.sota, today: today), isEmpty);
    await svc.setFilter(ActivationFilter.notLast3Months);
    expect(GetStorage().read<String>(ActivationService.filterKey), 'not_3m');
    svc.init();
    expect(svc.filter, ActivationFilter.notLast3Months);
    expect(svc.hiddenRefs(PoiCategory.sota, today: today), {'SP/BT-001'});
    expect(svc.hiddenRefs(PoiCategory.sota, today: DateTime(2026, 1, 1)), isEmpty);
    expect(svc.markFor(PoiCategory.sota, 'SP/BT-001', today: today), ActivationMark.recent);
    expect(svc.markFor(PoiCategory.sota, 'SP/BT-001', today: DateTime(2027, 1, 1)), ActivationMark.old);
    expect(svc.markFor(PoiCategory.sota, 'nope', today: today), ActivationMark.none);

    final r = svc.revision.value;
    await svc.setFilter(ActivationFilter.notLast3Months);
    expect(svc.revision.value, r, reason: 'unchanged filter does not bump');
    await svc.setFilter(ActivationFilter.all);
    expect(svc.revision.value, r + 1);
  });

  test('merge (import) adds only new days and persists', () async {
    final other = ActivationLog()
      ..add(PoiCategory.sota, 'SP/BT-001', DateTime(2025, 7, 14))
      ..add(PoiCategory.gma, 'DL/AB-001', DateTime(2023, 3, 3));
    expect(await svc.merge(other), 1);
    svc.init();
    expect(svc.isActivated(PoiCategory.gma, 'DL/AB-001'), isTrue);
  });

  test('favourites and notes persist, case-insensitively, and survive a reload', () async {
    var bumps = 0;
    void l() => bumps++;
    svc.revision.addListener(l);
    await svc.setFavourite(PoiCategory.llota, 'llro-0156', true);
    await svc.setFavourite(PoiCategory.llota, 'LLRO-0156', true); // same POI: no-op
    final gdansk = poiPlaceId('Gdańsk', 54.35201, 18.64661);
    await svc.setFavourite(PoiCategory.cityRegional, gdansk, true);
    await svc.setNote(PoiCategory.port, poiPlaceId('Hel', 54.6, 18.8), '  Fuel at the east quay  ');
    await svc.setNote(PoiCategory.sota, 'sp/bz-005', 'Parking: bus stop');
    expect(bumps, 4, reason: 'one bump per real change only');
    svc.revision.removeListener(l);

    expect(GetStorage().read<List>(ActivationService.favouritesKey),
        unorderedEquals(['llota|LLRO-0156', 'city|GDAńSK@54.3520,18.6466']));
    expect(GetStorage().read<Map>(ActivationService.notesKey), {
      'sota|SP/BZ-005': 'Parking: bus stop',
      'port|HEL@54.6000,18.8000': 'Fuel at the east quay',
    });

    svc.init();
    expect(svc.isFavourite(PoiCategory.llota, 'LLRO-0156'), isTrue);
    // All city tiers share their favourites / notes.
    expect(svc.isFavourite(PoiCategory.cityLarge, gdansk), isTrue);
    expect(svc.isFavourite(PoiCategory.cityLocal, gdansk), isTrue);
    expect(svc.noteFor(PoiCategory.sota, 'SP/BZ-005'), 'Parking: bus stop');

    // Removing a favourite keeps its note; an empty note deletes it.
    await svc.setFavourite(PoiCategory.sota, 'SP/BZ-005', true);
    await svc.setFavourite(PoiCategory.sota, 'SP/BZ-005', false);
    expect(svc.noteFor(PoiCategory.sota, 'SP/BZ-005'), 'Parking: bus stop');
    await svc.setNote(PoiCategory.sota, 'SP/BZ-005', '   ');
    expect(svc.noteFor(PoiCategory.sota, 'SP/BZ-005'), isNull);

    // Long notes are cut.
    await svc.setNote(PoiCategory.sota, 'X', 'a' * (PoiUserData.maxNoteLength + 50));
    expect(svc.noteFor(PoiCategory.sota, 'X')!.length, PoiUserData.maxNoteLength);
    await svc.setNote(PoiCategory.sota, 'X', '');
  });

  test('rating filter persists (default: Default) and bumps the revision', () async {
    expect(svc.ratingFilter, PoiRatingFilter.normal);
    expect(svc.favouritesOnly, isFalse);
    final r = svc.revision.value;
    await svc.setRatingFilter(PoiRatingFilter.favourites);
    expect(svc.revision.value, r + 1);
    await svc.setRatingFilter(PoiRatingFilter.favourites);
    expect(svc.revision.value, r + 1, reason: 'no change, no bump');
    expect(GetStorage().read<String>(ActivationService.ratingFilterKey), 'favourites');
    svc.init();
    expect(svc.favouritesOnly, isTrue);
    await svc.setRatingFilter(PoiRatingFilter.all);
    svc.init();
    expect(svc.ratingFilter, PoiRatingFilter.all);
    await svc.setRatingFilter(PoiRatingFilter.normal);
  });

  test('legacy "favourites only" bool migrates once: true → Favourites, false / absent → Default', () async {
    final st = GetStorage();
    await st.remove(ActivationService.ratingFilterKey);
    await st.write(ActivationService.favouritesOnlyKey, true);
    svc.init();
    expect(svc.ratingFilter, PoiRatingFilter.favourites);
    expect(st.read<String>(ActivationService.ratingFilterKey), 'favourites');
    expect(st.read(ActivationService.favouritesOnlyKey), isNull, reason: 'old key read once, removed');

    await st.remove(ActivationService.ratingFilterKey);
    await st.write(ActivationService.favouritesOnlyKey, false);
    svc.init();
    expect(svc.ratingFilter, PoiRatingFilter.normal);
    expect(st.read<String>(ActivationService.ratingFilterKey), 'default');

    await st.remove(ActivationService.ratingFilterKey);
    svc.init();
    expect(svc.ratingFilter, PoiRatingFilter.normal, reason: 'fresh install: Default');
    expect(st.read(ActivationService.ratingFilterKey), isNull, reason: 'nothing written without a legacy value');

    // The new key wins over a stale legacy value.
    await st.write(ActivationService.ratingFilterKey, 'all');
    await st.write(ActivationService.favouritesOnlyKey, true);
    svc.init();
    expect(svc.ratingFilter, PoiRatingFilter.all);
    await st.remove(ActivationService.favouritesOnlyKey);
    await svc.setRatingFilter(PoiRatingFilter.normal);
  });

  test('ratings persist, exclude each other, bump revision + favouritesRevision only on a change', () async {
    const c = PoiCategory.playground;
    final r0 = svc.revision.value, f0 = svc.favouritesRevision, l0 = svc.logRevision;
    await svc.setRating(c, 'n7', PoiRating.avoid);
    expect(svc.isAvoided(c, 'N7'), isTrue);
    expect((svc.revision.value, svc.favouritesRevision, svc.logRevision), (r0 + 1, f0 + 1, l0));
    await svc.setAvoided(c, 'N7', true); // no change
    expect(svc.revision.value, r0 + 1);
    expect(GetStorage().read<List>(ActivationService.avoidKey), ['playground|N7']);

    // Rating filter → ids hidden / kept for the nearest lookups.
    expect(svc.ratingHiddenIds(c), {'N7'}, reason: 'Default hides avoided');
    expect(svc.ratingOnlyIds(c), isNull);
    await svc.setRatingFilter(PoiRatingFilter.all);
    expect(svc.ratingHiddenIds(c), isEmpty);
    await svc.setRatingFilter(PoiRatingFilter.favourites);
    expect(svc.ratingOnlyIds(c), isEmpty);
    expect(svc.favouritesRevision, f0 + 1, reason: 'a filter change is not a data change');
    await svc.setRatingFilter(PoiRatingFilter.normal);

    await svc.setFavourite(c, 'N7', true);
    expect(svc.ratingFor(c, 'n7'), PoiRating.favourite);
    expect(GetStorage().read<List>(ActivationService.avoidKey), isEmpty);
    svc.init();
    expect(svc.ratingFor(c, 'N7'), PoiRating.favourite);
    await svc.setAvoided(c, 'N7', true);
    svc.init();
    expect(svc.ratingFor(c, 'N7'), PoiRating.avoid);
    await svc.setRating(c, 'N7', PoiRating.none);
    expect(svc.ratingFor(c, 'N7'), PoiRating.none);
  });

  test('mergeUserData: avoided added bump the ratings revision; backup carries them', () async {
    final f0 = svc.favouritesRevision;
    final st = await svc.mergeUserData(PoiUserData()..setAvoided(PoiCategory.sota, 'SP/BZ-005', true));
    expect(st.avoidedAdded, 1);
    expect(svc.favouritesRevision, f0 + 1);
    expect(svc.encodeBackup(), contains('"avoid":[{"category":"sota","id":"SP/BZ-005"}]'));
    await svc.setAvoided(PoiCategory.sota, 'SP/BZ-005', false);
  });

  test('init migrates mixed-case keys of older versions and rewrites storage once', () async {
    final st = GetStorage();
    await st.write(ActivationService.activationsKey, {
      'llota|llro-0156': ['2025-01-01'],
      'llota|LLRO-0156': ['2025-02-01'],
    });
    await st.write(ActivationService.favouritesKey, ['llota|llro-0156', 'llota|LLRO-0156']);
    await st.write(ActivationService.notesKey, {'llota|llro-0156': 'old', 'llota|LLRO-0156': 'new'});
    svc.init();
    expect(svc.lastActivation(PoiCategory.llota, 'llro-0156'), DateTime(2025, 2, 1));
    expect(st.read<Map>(ActivationService.activationsKey), {
      'llota|LLRO-0156': ['2025-01-01', '2025-02-01'],
    });
    expect(st.read<List>(ActivationService.favouritesKey), ['llota|LLRO-0156']);
    final note = svc.noteFor(PoiCategory.llota, 'LLRO-0156')!;
    expect(note, contains('old'));
    expect(note, contains('new'), reason: 'never silently drop a note');
    expect((st.read<Map>(ActivationService.notesKey))!.keys, ['llota|LLRO-0156']);
  });

  test('mergeUserData unions favourites and never loses a note', () async {
    await svc.setNote(PoiCategory.pota, 'PL-0001', 'Bring water');
    final other = PoiUserData()
      ..setFavourite(PoiCategory.pota, 'PL-0001', true)
      ..setNote(PoiCategory.pota, 'PL-0001', 'Gate closes at 20:00')
      ..setNote(PoiCategory.pota, 'PL-0002', 'Nice');
    final st = await svc.mergeUserData(other);
    expect(st.favouritesAdded, 1);
    expect(st.notesAdded, 1);
    expect(st.notesChanged, 1);
    expect(svc.noteFor(PoiCategory.pota, 'PL-0001'), 'Bring water\n---\nGate closes at 20:00');
    final again = await svc.mergeUserData(other);
    expect(again.isEmpty, isTrue, reason: 'importing twice changes nothing');
  });
}
