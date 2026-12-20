import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/activation_import.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';

void main() {
  group('POI ids', () {
    test('normalised: trimmed, ASCII upper case, Unicode kept', () {
      expect(normalizePoiId(' llro-0156 '), 'LLRO-0156');
      expect(normalizePoiId('SP/BZ-005'), 'SP/BZ-005');
      expect(poiRefId('llro-0156'), poiRefId('LLRO-0156'));
      expect(normalizePoiId('łódź'), 'łóDź');
    });

    test('places: name@lat,lon at 4 decimals; no negative zero', () {
      expect(poiPlaceId('Gdynia', 54.51891, 18.53054), 'GDYNIA@54.5189,18.5305');
      expect(poiPlaceId('Gdynia', 54.518949, 18.530549), 'GDYNIA@54.5189,18.5305');
      expect(poiPlaceId('Null Island', -0.00001, 0.00001), 'NULL ISLAND@0.0000,0.0000');
    });

    test('PoiHit.userId matches the source ids', () {
      final ref = PoiHit.ref(PoiCategory.llota, HamRef(ref: 'llro-0156', name: 'L', lat: 1, lon: 2), 0, 0);
      expect(ref.userId, 'LLRO-0156');
      const city = City(name: 'Hel', country: 'PL', lat: 54.6, lon: 18.8);
      expect(PoiHit.city(PoiCategory.port, city, 0, 0).userId, 'HEL@54.6000,18.8000');
    });

    test('city tiers share one user category', () {
      expect(poiUserCategory(PoiCategory.cityLocal), PoiCategory.cityLarge);
      expect(poiUserCategory(PoiCategory.port), PoiCategory.port);
      expect(poiUserCategoryId(PoiCategory.cityRegional), 'city');
      expect(poiUserCategoryById('city'), PoiCategory.cityLarge);
      expect(poiUserCategoryById('sota'), PoiCategory.sota);
      expect(poiUserCategoryById('nope'), isNull);
    });
  });

  group('PoiUserData', () {
    test('favourites and notes: set, clear, counts', () {
      final d = PoiUserData();
      expect(d.setFavourite(PoiCategory.sota, 'sp/bz-005', true), isTrue);
      expect(d.setFavourite(PoiCategory.sota, 'SP/BZ-005', true), isFalse);
      expect(d.setFavourite(PoiCategory.sota, '', true), isFalse);
      expect(d.favouritesFor(PoiCategory.sota), {'SP/BZ-005'});
      expect(d.setNote(PoiCategory.sota, 'SP/BZ-005', ' hi '), isTrue);
      expect(d.setNote(PoiCategory.sota, 'SP/BZ-005', 'hi'), isFalse);
      expect(d.note(PoiCategory.sota, 'sp/bz-005'), 'hi');
      expect(d.favouriteCount, 1);
      expect(d.noteCount, 1);
      expect(d.setFavourite(PoiCategory.sota, 'SP/BZ-005', false), isTrue);
      expect(d.setNote(PoiCategory.sota, 'SP/BZ-005', ''), isTrue);
      expect(d.isEmpty, isTrue);
    });

    test('mergeNoteText never drops text', () {
      expect(PoiUserData.mergeNoteText('a', 'a'), 'a');
      expect(PoiUserData.mergeNoteText('abc', 'b'), 'abc');
      expect(PoiUserData.mergeNoteText('Park', 'Park at the gate'), 'Park at the gate');
      expect(PoiUserData.mergeNoteText('North', 'South'), 'North\n---\nSouth');
    });

    test('merge preview equals the merge; second merge is a no-op', () {
      final mine = PoiUserData()
        ..setFavourite(PoiCategory.pota, 'PL-0001', true)
        ..setNote(PoiCategory.pota, 'PL-0001', 'Mine')
        ..setNote(PoiCategory.pota, 'PL-0003', 'Same');
      final theirs = PoiUserData()
        ..setFavourite(PoiCategory.pota, 'PL-0001', true)
        ..setFavourite(PoiCategory.wwff, 'SPFF-0001', true)
        ..setNote(PoiCategory.pota, 'PL-0001', 'Theirs')
        ..setNote(PoiCategory.pota, 'PL-0002', 'New')
        ..setNote(PoiCategory.pota, 'PL-0003', 'Same');
      final pre = mine.previewMerge(theirs);
      expect((pre.favouritesAdded, pre.notesAdded, pre.notesChanged), (1, 1, 1));
      expect(mine.note(PoiCategory.pota, 'PL-0001'), 'Mine', reason: 'preview changes nothing');
      final st = mine.merge(theirs);
      expect((st.favouritesAdded, st.notesAdded, st.notesChanged), (1, 1, 1));
      expect(mine.note(PoiCategory.pota, 'PL-0001'), 'Mine\n---\nTheirs');
      expect(mine.merge(theirs).isEmpty, isTrue);
    });

    test('storage round-trip; junk skipped', () {
      final d = PoiUserData()
        ..setFavourite(PoiCategory.cityLocal, poiPlaceId('Hel', 54.6, 18.8), true)
        ..setNote(PoiCategory.sota, 'SP/BZ-005', 'x');
      final back = PoiUserData.fromStorage(d.favouritesToStorage(), d.notesToStorage());
      expect(back.favouritesToStorage(), ['city|HEL@54.6000,18.8000']);
      expect(back.notesToStorage(), {'sota|SP/BZ-005': 'x'});
      final junk = PoiUserData.fromStorage(['nope|X', 'sota|', '|X', 42], {'sota|A': 5, 'x|B': 'y', 'pota|C': ' '});
      expect(junk.isEmpty, isTrue);
    });
  });

  group('backup JSON', () {
    PoiUserData user() => PoiUserData()
      ..setFavourite(PoiCategory.sota, 'SP/BZ-005', true)
      ..setFavourite(PoiCategory.port, poiPlaceId('Hel', 54.6, 18.8), true)
      ..setNote(PoiCategory.llota, 'llro-0156', 'Lagoon access from the south')
      ..setNote(PoiCategory.cityRegional, poiPlaceId('Gdynia', 54.5, 18.5), 'Marina');

    test('format 2 round-trip carries favourites and notes', () {
      final log = ActivationLog()..add(PoiCategory.sota, 'SP/BZ-005', DateTime(2025, 7, 14));
      final text = log.encode(user: user());
      final json = jsonDecode(text) as Map;
      expect(json['format'], 2);
      expect(json['favourites'], anyElement(equals({'category': 'sota', 'id': 'SP/BZ-005'})));
      expect(json['notes'], anyElement(equals({'category': 'city', 'id': 'GDYNIA@54.5000,18.5000', 'text': 'Marina'})));
      final r = parseActivationJson(text);
      expect(r.log.toJson(), log.toJson());
      expect(r.user!.favouritesToStorage(), user().favouritesToStorage());
      expect(r.user!.notesToStorage(), user().notesToStorage());
      expect(r.isEmpty, isFalse);
    });

    test('format 1 still imports (no user data)', () {
      final r = parseActivationJson(
          '{"format":1,"activations":[{"program":"sota","ref":"SP/BT-001","dates":["2025-07-14"]}]}');
      expect(r.refs, 1);
      expect(r.user, isNull);
      expect(r.summary(), endsWith('Importing only adds dates.'));
    });

    test('favourites / notes only: not empty; preview counts new favourites and changing notes', () {
      final text = ActivationLog().encode(user: user());
      final r = parseActivationJson(text);
      expect(r.isEmpty, isFalse);
      final current = PoiUserData()
        ..setFavourite(PoiCategory.sota, 'sp/bz-005', true)
        ..setNote(PoiCategory.llota, 'LLRO-0156', 'Windy');
      final s = r.summary(current: current);
      expect(s, contains('Favourites: 2 (1 new).'));
      expect(s, contains('Notes: 2 — 1 added, 1 note would change'));
      expect(s, contains('no date, favourite or note is deleted'));
      expect(s, isNot(contains('Backup:')), reason: 'no activations in the file');
      expect(parseActivationJson('{"format":2,"activations":[]}').summary(),
          'The backup holds no activations, favourites or notes.');
    });

    test('import result text', () {
      expect(importResultText(0, null), 'Nothing new — every date was already stored.');
      expect(importResultText(0, const PoiUserMergeStats(0, 0, 0)), 'Nothing new — everything was already stored.');
      expect(importResultText(1, null), 'Added 1 activation date.');
      expect(importResultText(2, const PoiUserMergeStats(1, 3, 2)),
          'Added 2 activation dates, 1 favourite, 3 notes; 2 notes updated.');
    });

    test('bad entries skipped; imported notes capped', () {
      final long = 'x' * (PoiUserData.maxNoteLength + 10);
      final d = PoiUserData.fromJson([
        {'category': 'sota', 'id': 'A'},
        {'category': 'nope', 'id': 'B'},
        'junk',
        {'category': 'sota'},
      ], [
        {'category': 'sota', 'id': 'A', 'text': long},
        {'category': 'sota', 'id': 'C', 'text': 7},
      ]);
      expect(d.favouritesToStorage(), ['sota|A']);
      expect(d.note(PoiCategory.sota, 'A')!.length, PoiUserData.maxNoteLength);
      expect(d.noteCount, 1);
    });
  });
}
