import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/map_projection.dart';
import 'package:qth_dashboard/map/poi_activation.dart';
import 'package:qth_dashboard/map/poi_layer.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/services/poi_service.dart';

RefTable _table(List<(String, double, double)> rows) => RefTable.fromColumns(
      [for (final r in rows) '${r.$1}\tName ${r.$1}\t${r.$2}\t${r.$3}\t1000\t4'],
      Float64List.fromList([for (final r in rows) r.$2]),
      Float64List.fromList([for (final r in rows) r.$3]),
    );

MapViewport _view(double lat, double lon, double spanDeg, int zoom) {
  final ww = 256.0 * (1 << zoom);
  final cx = unitX(lon), cy = unitY(lat), half = spanDeg / 720;
  return MapViewport(cx - half, cy - half, cx + half, cy + half, ww);
}

Future<PoiScene> _scene(List<ResolvedPoiSource> rs, MapViewport v, int zoom) async => PoiScene.build(
      [for (final r in rs) (r.effective, await clusterIndexFor(r.effective, background: false))],
      v,
      zoom.toDouble(),
      marks: [for (final r in rs) r.marks],
      favourites: [for (final r in rs) r.favourites],
      avoided: [for (final r in rs) r.avoided],
    );

int _total(PoiScene s) => [for (var i = 0; i < s.length; i++) s.count[i]].fold(0, (a, b) => a + b);

void main() {
  final today = DateTime(2026, 6, 15);
  // Three Tatra summits a few hundred metres apart + one in the Alps.
  final sota = RefPoiSource(
      PoiCategory.sota,
      _table([
        ('SP/TA-001', 49.2320, 19.9817),
        ('SP/TA-002', 49.2324, 19.9821),
        ('SP/TA-003', 49.2330, 19.9830),
        ('HB/VS-001', 45.9369, 7.8668),
      ]));
  final ports = CityPoiSource(PoiCategory.port, const [
    City(name: 'Gdynia', country: 'PL', lat: 54.53, lon: 18.55),
  ]);
  final tatraLow = _view(49.23, 19.98, 2, 9);
  final tatraHigh = _view(49.2324, 19.9822, 0.01, 18);

  ActivationLog log() => ActivationLog()
    ..add(PoiCategory.sota, 'SP/TA-001', DateTime(2026, 5, 1)) // recent
    ..add(PoiCategory.sota, 'SP/TA-002', DateTime(2020, 5, 1)) // old
    ..add(PoiCategory.pota, 'SP/TA-003', DateTime(2026, 5, 1)); // other program: no effect

  group('RefTable.rowsWithRefs', () {
    test('exact, verbatim matches only; ascending', () {
      expect(sota.table.rowsWithRefs({'HB/VS-001', 'SP/TA-001'}), [0, 3]);
      expect(sota.table.rowsWithRefs({'SP/TA-00', 'sp/ta-001', 'SP/TA-0011'}), isEmpty);
      expect(sota.table.rowsWithRefs(const {}), isEmpty);
    });
  });

  group('withoutRows', () {
    test('keeps the others with an index remap; tolerates duplicates', () {
      final f = withoutRows(sota, Int32List.fromList([1, 1, 9])) as FilteredPoiSource;
      expect(f.length, 3);
      expect([for (var i = 0; i < f.length; i++) f.label(i)], ['SP/TA-001', 'SP/TA-003', 'HB/VS-001']);
      expect(f.hit(1, 49.2, 19.9).ref!.ref, 'SP/TA-003');
      expect(f.rootIndex(1), 2);
      expect(f.indexOfRoot(2), 1);
      expect(f.indexOfRoot(1), isNull);
      expect(f.root, sota);
      expect(f == withoutRows(sota, Int32List.fromList([1])), isFalse, reason: 'own data object');
      expect(identical(withoutRows(sota, Int32List(0)), sota), isTrue);
    });
  });

  group('PoiActivationResolver', () {
    test('hide mode removes failing POIs from clusters and counts', () async {
      final a = PoiActivation(log: log(), filter: ActivationFilter.never, revision: 1, today: today);
      final rs = PoiActivationResolver().resolve([sota, ports], a);
      expect(rs[0].effective.length, 2, reason: 'TA-001 and TA-002 hidden');
      expect(rs[0].marks, isNull);
      expect(identical(rs[1].effective, ports), isTrue);
      final s = await _scene(rs, tatraLow, 9);
      final tatra = [for (var i = 0; i < s.length; i++) if (s.sourceIx[i] == 0) s.count[i]];
      expect(tatra, [1], reason: 'only TA-003 left — no bubble of 3');
      final hit = s.hitTest(s.x[0], s.y[0], tatraLow.worldWidth)!;
      expect(hit.rootSource, sota);
      expect(hit.rootIndex, 2);
      expect(hit.source.hit(hit.index, 49.2, 19.9).ref!.ref, 'SP/TA-003');
    });

    test('window filter hides recent only; shown activated POIs keep their mark', () async {
      final a = PoiActivation(log: log(), filter: ActivationFilter.notLast12Months, revision: 1, today: today);
      final r = PoiActivationResolver().resolve([sota], a).single;
      expect(r.effective.length, 3);
      // TA-002 (old) is row 1 in the filtered source too (TA-001 dropped → shifts to 0).
      expect(r.marks, {0: ActivationMark.old});
      expect(r.effective.label(0), 'SP/TA-002');
      final s = await _scene([r], tatraHigh, 18);
      final marks = {for (var i = 0; i < s.length; i++) r.effective.label(s.index[i]): s.mark[i]};
      expect(marks, {'SP/TA-002': ActivationMark.old.index, 'SP/TA-003': 0});
    });

    test('all mode keeps every point and marks activated singles', () async {
      final a = PoiActivation(log: log(), filter: ActivationFilter.all, revision: 1, today: today);
      final r = PoiActivationResolver().resolve([sota], a).single;
      expect(identical(r.effective, sota), isTrue);
      expect(r.marks, {0: ActivationMark.recent, 1: ActivationMark.old});
      final low = await _scene([r], tatraLow, 9);
      expect(_total(low), 3, reason: 'cluster counts include activated POIs');
      expect([for (var i = 0; i < low.length; i++) low.mark[i]], everyElement(0),
          reason: 'clusters are not marked');
      final s = await _scene([r], tatraHigh, 18);
      final hits = {
        for (var i = 0; i < s.length; i++)
          sota.label(s.index[i]): s.hitTest(s.x[i], s.y[i], tatraHigh.worldWidth)!.mark
      };
      expect(hits, {
        'SP/TA-001': ActivationMark.recent,
        'SP/TA-002': ActivationMark.old,
        'SP/TA-003': ActivationMark.none,
      });
    });

    test('recomputes only when revision / filter / day change', () {
      final lg = log();
      final res = PoiActivationResolver();
      PoiActivation at(int rev, ActivationFilter f, DateTime d) =>
          PoiActivation(log: lg, filter: f, revision: rev, today: d);

      final first = res.resolve([sota, ports], at(1, ActivationFilter.never, today));
      expect(res.computeCount, 2);
      // Same revision / filter / calendar day (other time of day) → cached.
      final again = res.resolve([sota, ports], at(1, ActivationFilter.never, today.add(const Duration(hours: 5))));
      expect(res.computeCount, 2);
      expect(identical(again[0].effective, first[0].effective), isTrue);

      res.resolve([sota, ports], at(2, ActivationFilter.never, today));
      expect(res.computeCount, 4);
      res.resolve([sota, ports], at(2, ActivationFilter.all, today));
      expect(res.computeCount, 6);
      res.resolve([sota, ports], at(2, ActivationFilter.all, today.add(const Duration(days: 1))));
      expect(res.computeCount, 8);
      // A new source alone is computed; the others stay cached.
      final extra = RefPoiSource(PoiCategory.gma, _table([('DL/AB-001', 50, 10)]));
      res.resolve([sota, ports, extra], at(2, ActivationFilter.all, today.add(const Duration(days: 1))));
      expect(res.computeCount, 9);
    });

    test('filter change: no table rescan; same hidden rows reuse the filtered source (P5)', () {
      final lg = log();
      final res = PoiActivationResolver();
      PoiActivation at(int rev, ActivationFilter f) => PoiActivation(log: lg, filter: f, revision: rev, today: today);
      final never = res.resolve([sota], at(1, ActivationFilter.never)).single.effective;
      expect(res.rowScanCount, 1);
      res.resolve([sota], at(1, ActivationFilter.all));
      final again = res.resolve([sota], at(1, ActivationFilter.never)).single.effective;
      expect(identical(again, never), isTrue, reason: 'same hidden rows → same source and cluster index');
      res.resolve([sota], at(1, ActivationFilter.notLast12Months));
      expect(res.rowScanCount, 1, reason: 'activated rows cached per log revision');
      res.resolve([sota], at(2, ActivationFilter.never));
      expect(res.rowScanCount, 1, reason: 'a new revision with the same activated refs reuses the rows');
      lg.add(PoiCategory.sota, 'SP/TA-003', DateTime(2026, 6, 1));
      res.resolve([sota], at(3, ActivationFilter.never));
      expect(res.rowScanCount, 2, reason: 'a new activated ref rescans');
      lg.add(PoiCategory.sota, 'SP/TA-003', DateTime(2026, 6, 2)); // another date, same refs
      res.resolve([sota], at(4, ActivationFilter.never));
      expect(res.rowScanCount, 2, reason: 'dates alone do not change the activated rows');
    });

    test('P2-4: data-only revisions — filter / chip changes never rescan; another category\'s change neither', () {
      final lg = log();
      final user = PoiUserData()..setFavourite(PoiCategory.sota, 'SP/TA-001', true);
      final res = PoiActivationResolver();
      var rev = 0, logRev = 0, favRev = 0;
      PoiActivation at(ActivationFilter f, {bool only = false}) => PoiActivation(
          log: lg,
          filter: f,
          user: user,
          ratingFilter: only ? PoiRatingFilter.favourites : PoiRatingFilter.all,
          revision: ++rev,
          logRevision: logRev,
          favouritesRevision: favRev,
          today: today);
      res.resolve([sota], at(ActivationFilter.all));
      final scans = res.rowScanCount;
      expect(scans, 2, reason: 'activated + favourite rows, once');
      for (final f in ActivationFilter.values) {
        res.resolve([sota], at(f));
        res.resolve([sota], at(f, only: true));
      }
      expect(res.rowScanCount, scans, reason: 'filter / favourites-only changes bump only revision');
      // A favourite in ANOTHER category: favouritesRevision moves, SOTA's ids don't.
      user.setFavourite(PoiCategory.port, poiPlaceId('Gdynia', 54.53, 18.55), true);
      favRev++;
      res.resolve([sota], at(ActivationFilter.all));
      expect(res.rowScanCount, scans, reason: 'same SOTA favourites → no rescan');
      user.setFavourite(PoiCategory.sota, 'SP/TA-002', true);
      favRev++;
      res.resolve([sota], at(ActivationFilter.all));
      expect(res.rowScanCount, scans + 1, reason: 'a new SOTA favourite rescans');
    });

    test('a filtered view of a ready index is derived synchronously and matches a fresh build', () async {
      final big = RefPoiSource(
          PoiCategory.sota,
          _table([
            for (var i = 0; i < 300; i++) ('SP/XX-${i.toString().padLeft(3, '0')}', 49 + (i % 17) * 0.05, 19 + (i ~/ 17) * 0.05)
          ]));
      await clusterIndexFor(big, background: false);
      final f = withoutRows(big, Int32List.fromList([for (var i = 0; i < 300; i += 3) i])) as FilteredPoiSource;
      expect(readyClusterIndex(f), isNull);
      clusterIndexFor(f); // not awaited
      final derived = readyClusterIndex(f);
      expect(derived, isNotNull, reason: 'no isolate round trip, no frame without POIs');
      final fresh = await clusterIndexFor(RefPoiSource(PoiCategory.sota, _table([
        for (var i = 0; i < f.length; i++) ('X$i', f.lats[i], f.lons[i])
      ])), background: false);
      for (final z in [5.0, 9.0, 12.0, 16.0]) {
        String sig(dynamic ix) => [
              for (final c in ix.query(south: 48.0, west: 18.0, north: 51.0, east: 21.0, zoom: z))
                '${c.index}/${c.count}/${c.lat}/${c.lon}'
            ].join(',');
        expect(sig(derived), sig(fresh), reason: 'zoom $z');
      }
    });

    test('lower-case table refs match upper-case imported log entries', () {
      final llota = RefPoiSource(
          PoiCategory.llota, _table([('llro-0156', 45.1, 25.1), ('llro-0157', 45.2, 25.2)]));
      final lg = ActivationLog()..add(PoiCategory.llota, 'LLRO-0156', DateTime(2026, 5, 1));
      final all = PoiActivationResolver()
          .resolve([llota], PoiActivation(log: lg, filter: ActivationFilter.all, revision: 1, today: today))
          .single;
      expect(all.marks, {0: ActivationMark.recent});
      final never = PoiActivationResolver()
          .resolve([llota], PoiActivation(log: lg, filter: ActivationFilter.never, revision: 1, today: today))
          .single;
      expect([for (var i = 0; i < never.effective.length; i++) never.effective.label(i)], ['llro-0157']);
      // The log itself is case-insensitive: one entry for both spellings.
      expect(lg.lastActivation(PoiCategory.llota, 'llro-0156'), DateTime(2026, 5, 1));
      lg.add(PoiCategory.llota, 'llro-0156', DateTime(2026, 6, 1));
      expect(lg.lastActivation(PoiCategory.llota, 'llro-0156'), DateTime(2026, 6, 1));
      expect(lg.datesFor(PoiCategory.llota, 'LLRO-0156'), [DateTime(2026, 5, 1), DateTime(2026, 6, 1)]);
      expect(lg.refCount, 1);
    });

    test('nothing activated → sources untouched, no row scan', () {
      final res = PoiActivationResolver();
      final r = res.resolve([sota], PoiActivation.none).single;
      expect(identical(r.effective, sota), isTrue);
      expect(r.marks, isNull);
    });
  });

  group('nearby filter', () {
    // 10 refs on a line north of (50, 20), ~1.1 km apart: R0 nearest.
    final t = _table([for (var i = 0; i < 10; i++) ('R$i', 50 + i * 0.01, 20.0)]);

    test('skips excluded refs before taking k, still returns k', () {
      final hits = PoiService.nearestRefs(PoiCategory.sota, t, 50, 20, 3, exclude: {'R0', 'R2', 'R3'});
      expect(hits.map((h) => h.ref!.ref), ['R1', 'R4', 'R5']);
      expect(PoiService.nearestRefs(PoiCategory.sota, t, 50, 20, 3).map((h) => h.ref!.ref),
          ['R0', 'R1', 'R2']);
    });

    test('returns what is left when the table is too small', () {
      final hits = PoiService.nearestRefs(PoiCategory.sota, t, 50, 20, 9,
          exclude: {'R0', 'R1', 'R2', 'nope'});
      expect(hits.length, 7);
      expect(hits.first.ref!.ref, 'R3');
    });
  });

  group('favourites', () {
    // TA-001 recent, TA-002 old (log()); favourites: TA-001 (lower-case id), TA-003, and Gdynia.
    PoiUserData favs() => PoiUserData()
      ..setFavourite(PoiCategory.sota, 'sp/ta-001', true)
      ..setFavourite(PoiCategory.sota, 'SP/TA-003', true)
      ..setFavourite(PoiCategory.port, poiPlaceId('Gdynia', 54.53, 18.55), true);

    List<String> labels(PoiSource s) => [for (var i = 0; i < s.length; i++) s.label(i)];

    test('favourites only × every activation filter', () {
      // Expected shown SOTA refs (favourites TA-001 recent, TA-003 never activated).
      final expected = {
        ActivationFilter.all: ['SP/TA-001', 'SP/TA-003'],
        ActivationFilter.never: ['SP/TA-003'],
        ActivationFilter.notThisCalendarYear: ['SP/TA-003'],
        ActivationFilter.notLast3Months: ['SP/TA-003'],
        ActivationFilter.notLast12Months: ['SP/TA-003'],
        ActivationFilter.notLast24Months: ['SP/TA-003'],
      };
      final lg = log(), user = favs();
      for (final f in ActivationFilter.values) {
        final a = PoiActivation(log: lg, filter: f, user: user, ratingFilter: PoiRatingFilter.favourites, revision: 1, today: today);
        final rs = PoiActivationResolver().resolve([sota, ports], a);
        expect(labels(rs[0].effective), expected[f], reason: '$f');
        expect(labels(rs[1].effective), ['Gdynia'], reason: 'cities are filtered too ($f)');
        expect(rs[0].favourites, {for (var i = 0; i < rs[0].effective.length; i++) i}, reason: '$f');
        // Without "favourites only" the activation filter alone decides.
        final b = PoiActivation(log: lg, filter: f, user: user, revision: 1, today: today);
        final rb = PoiActivationResolver().resolve([sota], b).single;
        expect(labels(rb.effective).length, switch (f) { ActivationFilter.all => 4, ActivationFilter.never => 2, _ => 3 },
            reason: '$f');
        expect([for (final i in rb.favourites ?? const <int>{}) rb.effective.label(i)],
            containsAll(expected[f]!), reason: 'favourite stars on the shown favourites ($f)');
      }
    });

    test('favourites only with no favourites in a category → nothing of it', () {
      final a = PoiActivation(
          log: ActivationLog(), filter: ActivationFilter.all, user: PoiUserData(), ratingFilter: PoiRatingFilter.favourites, revision: 1);
      final rs = PoiActivationResolver().resolve([sota, ports], a);
      expect(rs[0].effective.length, 0);
      expect(rs[1].effective.length, 0);
    });

    test('scene and hit test carry the favourite flag (singles only)', () async {
      final a = PoiActivation(log: log(), filter: ActivationFilter.all, user: favs(), revision: 1, today: today);
      final r = PoiActivationResolver().resolve([sota], a).single;
      expect(identical(r.effective, sota), isTrue);
      expect(r.favourites, {0, 2});
      final s = await _scene([r], tatraHigh, 18);
      final hits = {
        for (var i = 0; i < s.length; i++)
          sota.label(s.index[i]): s.hitTest(s.x[i], s.y[i], tatraHigh.worldWidth)!.favourite
      };
      expect(hits, {'SP/TA-001': true, 'SP/TA-002': false, 'SP/TA-003': true});
      final low = await _scene([r], tatraLow, 9);
      expect([for (var i = 0; i < low.length; i++) low.fav[i]], everyElement(0), reason: 'clusters unmarked');
    });

    test('favourite rows are scanned once per revision; toggling the flag reuses them', () {
      final res = PoiActivationResolver();
      final user = favs();
      PoiActivation at(bool only, int rev) => PoiActivation(
          log: ActivationLog(), filter: ActivationFilter.all, user: user, ratingFilter: only ? PoiRatingFilter.favourites : PoiRatingFilter.all, revision: rev);
      res.resolve([sota], at(false, 1));
      final scans = res.rowScanCount;
      res.resolve([sota], at(true, 1));
      res.resolve([sota], at(false, 1));
      expect(res.rowScanCount, scans);
      res.resolve([sota], at(true, 2));
      expect(res.rowScanCount, scans, reason: 'new revision, same favourites → rows reused');
      user.setFavourite(PoiCategory.sota, 'SP/TA-002', true);
      res.resolve([sota], at(true, 3));
      expect(res.rowScanCount, scans + 1, reason: 'changed favourites → rescan');
    });

    test('nearby: only favourites, nearest first, hidden refs excluded (any case)', () {
      final t = _table([for (var i = 0; i < 10; i++) ('r$i', 50 + i * 0.01, 20.0)]);
      final hits = PoiService.nearestRefs(PoiCategory.sota, t, 50, 20, 5,
          only: {'R7', 'R2', 'R5', 'NOPE'}, exclude: {'R5'});
      expect(hits.map((h) => h.ref!.ref), ['r2', 'r7']);
      // Hidden refs are normalised ids: a lower-case table row is still excluded.
      expect(PoiService.nearestRefs(PoiCategory.sota, t, 50, 20, 2, exclude: {'R0'}).map((h) => h.ref!.ref),
          ['r1', 'r2']);
      const cities = [
        City(name: 'Far', country: 'PL', lat: 51, lon: 20),
        City(name: 'Near', country: 'PL', lat: 50.1, lon: 20),
        City(name: 'Other', country: 'PL', lat: 50.05, lon: 20),
      ];
      final c = PoiService.nearestOfIds(PoiCategory.cityLocal, cities,
          {poiPlaceId('Far', 51, 20), poiPlaceId('Near', 50.1, 20)}, 50, 20, 5);
      expect(c.map((h) => h.name), ['Near', 'Far']);
    });
  });

  group('avoid rating (S15)', () {
    // Avoided: TA-002 (old activation) and HB/VS-001; Gdynia port; favourite: TA-001.
    PoiUserData rated() => PoiUserData()
      ..setFavourite(PoiCategory.sota, 'SP/TA-001', true)
      ..setAvoided(PoiCategory.sota, 'sp/ta-002', true)
      ..setAvoided(PoiCategory.sota, 'HB/VS-001', true)
      ..setAvoided(PoiCategory.port, poiPlaceId('Gdynia', 54.53, 18.55), true);
    List<String> labels(PoiSource s) => [for (var i = 0; i < s.length; i++) s.label(i)];
    final lg = log(); // one log object: its activated-row scan is reused
    PoiActivation at(PoiRatingFilter rf, {ActivationFilter f = ActivationFilter.all, PoiUserData? user, int rev = 1}) =>
        PoiActivation(log: lg, filter: f, user: user ?? rated(), ratingFilter: rf, revision: rev, today: today);

    test('Default hides avoided (refs and places) before clustering; All keeps them marked; Favourites only favs', () {
      final d = PoiActivationResolver().resolve([sota, ports], at(PoiRatingFilter.normal));
      expect(labels(d[0].effective), ['SP/TA-001', 'SP/TA-003']);
      expect(d[0].avoided, isNull, reason: 'hidden, not marked');
      expect(d[1].effective.length, 0, reason: 'the avoided port is hidden too');
      expect([for (final i in d[0].favourites!) d[0].effective.label(i)], ['SP/TA-001']);

      final a = PoiActivationResolver().resolve([sota, ports], at(PoiRatingFilter.all));
      expect(identical(a[0].effective, sota), isTrue, reason: 'nothing hidden');
      expect(a[0].avoided, {1, 3});
      expect(a[1].avoided, {0});
      expect(a[0].favourites, {0});

      final f = PoiActivationResolver().resolve([sota, ports], at(PoiRatingFilter.favourites));
      expect(labels(f[0].effective), ['SP/TA-001']);
      expect(f[0].avoided, isNull);
      expect(f[1].effective.length, 0);
    });

    test('Default combines with the activation filter (union of hidden rows, ascending)', () {
      // "Never activated": hides TA-001 and TA-002 (activated); Default also hides HB/VS-001.
      final r = PoiActivationResolver().resolve([sota], at(PoiRatingFilter.normal, f: ActivationFilter.never)).single;
      expect(labels(r.effective), ['SP/TA-003']);
      // All + never: avoided HB/VS-001 stays, marked in the filtered numbering.
      final a = PoiActivationResolver().resolve([sota], at(PoiRatingFilter.all, f: ActivationFilter.never)).single;
      expect(labels(a.effective), ['SP/TA-003', 'HB/VS-001']);
      expect(a.avoided, {1});
    });

    test('counts / clusters exclude hidden avoided POIs; scene + hit test carry the avoided flag', () async {
      final d = PoiActivationResolver().resolve([sota], at(PoiRatingFilter.normal)).single;
      final low = await _scene([d], tatraLow, 9);
      expect(_total(low), 2, reason: 'the Tatra cluster counts TA-001 + TA-003 only');
      final a = PoiActivationResolver().resolve([sota], at(PoiRatingFilter.all)).single;
      expect(_total(await _scene([a], tatraLow, 9)), 3);
      final high = await _scene([a], tatraHigh, 18);
      final flags = {
        for (var i = 0; i < high.length; i++)
          sota.label(high.index[i]): (
            high.hitTest(high.x[i], high.y[i], tatraHigh.worldWidth)!.avoided,
            high.fav[i],
          )
      };
      expect(flags, {
        'SP/TA-001': (false, PoiScene.ratingFavourite),
        'SP/TA-002': (true, PoiScene.ratingAvoided),
        'SP/TA-003': (false, 0),
      });
      final lowAll = await _scene([a], tatraLow, 9);
      expect([for (var i = 0; i < lowAll.length; i++) lowAll.fav[i]], everyElement(0), reason: 'clusters unmarked');
    });

    test('avoided rows are scanned once; switching the rating filter never rescans', () {
      final res = PoiActivationResolver();
      final user = rated();
      var rev = 0;
      res.resolve([sota], at(PoiRatingFilter.all, user: user, rev: ++rev));
      final scans = res.rowScanCount;
      expect(scans, 3, reason: 'activated + favourite + avoided rows, once each');
      for (var k = 0; k < 2; k++) {
        for (final rf in PoiRatingFilter.values) {
          res.resolve([sota], at(rf, user: user, rev: ++rev));
        }
      }
      expect(res.rowScanCount, scans);
      user.setAvoided(PoiCategory.sota, 'SP/TA-003', true);
      res.resolve([sota], at(PoiRatingFilter.normal, user: user, rev: ++rev));
      expect(res.rowScanCount, scans + 1, reason: 'changed avoided ids → one rescan');
    });

    test('a big filtered view drops its parent\'s index once its own is drawn (no double residency)', () async {
      final base = RefPoiSource(PoiCategory.playground,
          _table([for (var i = 0; i < 20; i++) ('n$i', 50 + i * 0.001, 20.0)]));
      await clusterIndexFor(base, background: false);
      final view = withoutRows(base, Int32List.fromList([3]));
      await clusterIndexFor(view, background: false);
      releaseReplacedIndex(view, minRows: 1000);
      expect(readyClusterIndex(base), isNotNull, reason: 'small parents keep their index');
      releaseReplacedIndex(base, minRows: 1);
      expect(readyClusterIndex(base), isNotNull, reason: 'not a filtered view: nothing to drop');
      releaseReplacedIndex(view, minRows: 1);
      expect(readyClusterIndex(base), isNull, reason: 'big parent: dropped');
      expect(readyClusterIndex(view), isNotNull, reason: 'the drawn view keeps its own');
      // A new view of the dropped parent still gets an index (the parent is rebuilt first).
      final view2 = withoutRows(base, Int32List.fromList([4]));
      expect((await clusterIndexFor(view2, background: false)).length, 19);
    });

    test('mergeSortedRows: ascending union without duplicates', () {
      expect(mergeSortedRows([1, 4, 9], [0, 4, 5, 10]), [0, 1, 4, 5, 9, 10]);
      expect(mergeSortedRows([], [2, 3]), [2, 3]);
      expect(mergeSortedRows([2, 3], []), [2, 3]);
    });

    test('nearby lists: avoided refs excluded before taking k', () {
      final t = _table([for (var i = 0; i < 6; i++) ('r$i', 50 + i * 0.01, 20.0)]);
      // The Nearby list passes avoided ids merged with the activation-hidden ones.
      expect(PoiService.nearestRefs(PoiCategory.sota, t, 50, 20, 2, exclude: {'R0', 'R1'}).map((h) => h.ref!.ref),
          ['r2', 'r3']);
    });
  });
}
