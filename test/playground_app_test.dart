// S12b: app-side playground logic (pure Dart where possible) — restricted
// rows, "playgrounds near", the public-only map source, labels, nearby list
// filtering, pack update states (incl. the bundled Europe table being
// superseded), the online lookup's subtitle.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/map_projection.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/refdata/activation_rules.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/screens/offline_maps_screen.dart';
import 'package:qth_dashboard/services/playground_online.dart';
import 'package:qth_dashboard/services/poi_service.dart';
import 'package:qth_dashboard/services/reference_service.dart';
import 'package:qth_dashboard/utils/formatting.dart' show SpeedUnit;
import 'package:qth_dashboard/widgets/playground_widgets.dart';

const _restricted = PlaygroundFlags(restricted: true);

/// Playground table around (50, 20): public n1 (≈0 m), restricted n2 (≈111 m
/// north), public w3 named (≈333 m north), restricted+ages r4 (≈1.1 km).
RefTable _table() => RefTable.fromTsv(encodePlaygroundFile(DateTime.utc(2026, 12, 20), const [
      Playground(type: OsmType.node, osmId: 1, lat: 50, lon: 20),
      Playground(type: OsmType.node, osmId: 2, lat: 50.001, lon: 20, flags: _restricted),
      Playground(type: OsmType.way, osmId: 3, name: 'Park playground', lat: 50.003, lon: 20),
      Playground(
          type: OsmType.relation,
          osmId: 4,
          lat: 50.01,
          lon: 20,
          flags: PlaygroundFlags(restricted: true, minAge: 3, maxAge: 12, fee: true)),
    ]));

class _Registry implements PoiPackRegistry {
  final List<InstalledPoiPack> packs;
  final ({String packId, PoiDataStamp stamp})? bundled;
  final removed = <String>[];
  _Registry({this.packs = const [], this.bundled});

  @override
  List<InstalledPoiPack> installedPacks(PoiCategory c) => [for (final p in packs) if (p.categoryId == c.id) p];
  @override
  ({String packId, PoiDataStamp stamp})? bundledPack(PoiCategory c) => c == PoiCategory.playground ? bundled : null;
  @override
  Future<void> removePack(PoiCategory c, String packId) async => removed.add(packId);
  @override
  final ValueNotifier<int> revision = ValueNotifier(0);
}

MapCatalogPoiPack _entry(String id, {String updated = '2026-12-20', int version = 2026122012, String? sha}) =>
    MapCatalogPoiPack(
      id: id,
      category: 'playground',
      name: 'Playgrounds — $id',
      bounds: const MapBounds(-10, 35, 40, 71),
      format: 'tsv.gz',
      count: 1000,
      version: version,
      attribution: '© OpenStreetMap contributors',
      updated: updated,
      bytes: 10,
      sha256: sha ?? 'a' * 64,
      parts: [MapCatalogPart(url: 'v/$id.tsv.gz', bytes: 10, sha256: sha ?? 'a' * 64)],
    );

InstalledPoiPack _installed(String id, DateTime date, int version, {String sha = ''}) => InstalledPoiPack(
    id: id, categoryId: 'playground', date: date, count: 10, bytes: 100, version: version, sha256: sha);

void main() {
  group('restricted playgrounds', () {
    test('isRestrictedExtra reads only the R flag', () {
      expect(isRestrictedExtra(''), isFalse);
      expect(isRestrictedExtra('R'), isTrue);
      expect(isRestrictedExtra('a3-12,R,F'), isTrue);
      expect(isRestrictedExtra('a3-12,F,Wl'), isFalse);
      expect(isRestrictedExtra('Rx'), isFalse);
    });

    test('restrictedPlaygroundRows scans the raw bytes (rows ascending)', () {
      final t = _table();
      final rows = restrictedPlaygroundRows(t);
      expect([for (final r in rows) t.row(r).ref], ['n2', 'r4']);
      expect(rows.toList(), [...rows.toList()]..sort());
    });

    test('sliced scan (web) == one-shot scan, on the bundled world table too', () async {
      final t = _table();
      expect(await scanRestrictedPlaygroundRowsSliced(t, sliceMs: 0), scanRestrictedPlaygroundRows(t));
      final f = File('assets/refs/playground.tsv');
      if (!f.existsSync()) return;
      final big = RefTable.fromBytes(f.readAsBytesSync());
      final want = scanRestrictedPlaygroundRows(big);
      expect(want, isNotEmpty);
      var ticks = 0;
      var done = false;
      void tick() {
        if (done) return;
        ticks++;
        Timer.run(tick);
      }
      Timer.run(tick);
      final got = await scanRestrictedPlaygroundRowsSliced(big, sliceMs: 1);
      done = true;
      expect(got, want);
      expect(ticks, greaterThan(1), reason: 'yields to the event loop');
    });

    test('a name containing ",R," does not count — only the flags column', () {
      final t = RefTable.fromTsv(encodePlaygroundFile(DateTime.utc(2026), const [
        Playground(type: OsmType.node, osmId: 7, name: 'X,R,Y', lat: 1, lon: 1),
      ]));
      expect(restrictedPlaygroundRows(t), isEmpty);
    });
  });

  group('public-only source (map / planner)', () {
    test('drops restricted rows, maps ids and favourites, cached per table', () {
      final t = _table();
      final full = RefPoiSource(PoiCategory.playground, t);
      final pub = publicPlaygrounds(full);
      expect(pub, isA<RefSubsetPoiSource>());
      expect(pub.length, 2);
      expect([for (var i = 0; i < pub.length; i++) pub.userId(i)], ['N1', 'W3']);
      expect(identical(publicPlaygrounds(RefPoiSource(PoiCategory.playground, t)), pub), isTrue,
          reason: 'same object across rebuilds → same cluster index');
      expect(pub.rowsWithUserIds({'W3', 'N2'}).toList(), [1], reason: 'restricted favourite not in this view');
      expect(pub.root, same(pub), reason: 'a base the activation filters can be applied to');
      expect(pub.label(1), 'Park playground');
      expect(pub.label(0), '', reason: 'unnamed playgrounds draw no map tag');
      expect(pub.hit(1, 50, 20).label, 'Park playground');
      // Other categories pass unchanged.
      final sota = RefPoiSource(PoiCategory.sota, t);
      expect(identical(publicPlaygrounds(sota), sota), isTrue);
    });

    test('applyRestrictedFilter: only when hidden; a filtered view keeps working', () {
      final t = _table();
      final full = RefPoiSource(PoiCategory.playground, t);
      expect(applyRestrictedFilter([full], showRestricted: true), [full]);
      final hidden = applyRestrictedFilter([full], showRestricted: false);
      expect(hidden.single.length, 2);
      // Favourites-only on top of the public view.
      final fav = onlyRows(hidden.single, Int32List.fromList([1]));
      expect(fav.length, 1);
      expect(fav.userId(0), 'W3');
    });

    test('its cluster index is derived from the full table index when that is ready', () async {
      final t = _table();
      final full = RefPoiSource(PoiCategory.playground, t);
      await clusterIndexFor(full, background: false);
      final pub = publicPlaygrounds(full);
      final ix = await clusterIndexFor(pub, background: false);
      expect(readyClusterIndex(pub), same(ix));
    });

    test('no restricted rows → the table source itself', () {
      final t = RefTable.fromTsv(encodePlaygroundFile(
          DateTime.utc(2026), const [Playground(type: OsmType.node, osmId: 9, lat: 1, lon: 1)]));
      final full = RefPoiSource(PoiCategory.playground, t);
      expect(identical(publicPlaygrounds(full), full), isTrue);
    });
  });

  group('playgrounds near a point', () {
    test('within radius, nearest first, restricted only on request', () {
      final t = _table();
      final pub = playgroundsNear(t, 50, 20, 500);
      expect([for (final n in pub) t.row(n.row).ref], ['n1', 'w3']);
      expect(pub.first.distM, closeTo(0, 0.5));
      expect(pub.last.distM, closeTo(333.6, 2));
      final all = playgroundsNear(t, 50, 20, 500, includeRestricted: true);
      expect([for (final n in all) t.row(n.row).ref], ['n1', 'n2', 'w3']);
      expect(playgroundsNear(t, 50, 20, 2000, includeRestricted: true).length, 4);
      expect(playgroundsNear(t, 10, 10, 500), isEmpty);
      expect(playgroundsNear(t, 50, 20, 0), isEmpty);
    });

    test('C2-7: across the antimeridian and near a pole', () {
      final t = RefTable.fromTsv(encodePlaygroundFile(DateTime.utc(2026), const [
        Playground(type: OsmType.node, osmId: 1, lat: -16.5, lon: 179.999), // Fiji, west of 180
        Playground(type: OsmType.node, osmId: 2, lat: -16.5, lon: -179.998), // east of 180
        Playground(type: OsmType.node, osmId: 3, lat: 89.999, lon: 120), // by the pole
      ]));
      expect([for (final n in playgroundsNear(t, -16.5, -179.999, 500)) t.row(n.row).ref], ['n2', 'n1']);
      expect([for (final n in playgroundsNear(t, -16.5, 179.9995, 500)) t.row(n.row).ref], ['n1', 'n2']);
      expect([for (final n in playgroundsNear(t, 89.999, -60, 500)) t.row(n.row).ref], ['n3'],
          reason: '222 m apart over the pole');
      final bytes = utf8.encode(encodePlaygroundFile(DateTime.utc(2026), const [
        Playground(type: OsmType.node, osmId: 1, lat: -16.5, lon: 179.999),
        Playground(type: OsmType.node, osmId: 2, lat: -16.5, lon: -179.998),
      ]));
      expect([for (final h in scanPlaygroundsNear([bytes], -16.5, -179.999, 500)) h.row.ref], ['n2', 'n1']);
    });

    test('scanPlaygroundsNear (files, no table) = playgroundHitsNear (table), restricted flagged', () {
      final t = _table();
      final bytes = t.rawBytes;
      for (final r in [100.0, 500.0, 2000.0]) {
        final scan = scanPlaygroundsNear([bytes], 50, 20, r);
        final table = playgroundHitsNear(t, 50, 20, r);
        expect([for (final h in scan) (h.row.ref, h.restricted, h.distM)],
            [for (final h in table) (h.row.ref, h.restricted, h.distM)]);
      }
      expect([for (final h in scanPlaygroundsNear([bytes], 50, 20, 500)) h.restricted], [false, true, false]);
    });

    test('P2-2: restricted rows built in the loader isolate are remembered — no rescan on the UI thread', () {
      final t0 = _table();
      final d = playgroundTableFromBytes(t0.rawBytes);
      expect([for (final r in d.restricted) d.table.row(r).ref], ['n2', 'r4']);
      final marker = Int32List.fromList(d.restricted);
      rememberRestrictedPlaygroundRows(d.table, marker);
      expect(restrictedPlaygroundRows(d.table), same(marker));
    });

    test('radius: point-radius activation zone, else the tunable default', () {
      expect(playgroundSearchRadiusM(null), PlaygroundTuning.nearRadiusM);
      expect(playgroundSearchRadiusM(ruleFor(PoiCategory.sota)), PlaygroundTuning.nearRadiusM,
          reason: 'vertical zone has no horizontal radius');
      final bota = ruleFor(PoiCategory.bota)!;
      expect(bota.zone, ZoneKind.radius);
      expect(playgroundSearchRadiusM(bota), bota.zoneMeters.toDouble());
      final llota = ruleFor(PoiCategory.llota);
      if (llota != null && !llota.zoneFromPoint) {
        expect(playgroundSearchRadiusM(llota), PlaygroundTuning.nearRadiusM,
            reason: 'zone measured from the water edge, not the point');
      }
    });

    test('line text', () {
      expect(PlaygroundsNearLine.text(500, SpeedUnit.metric), 'Playgrounds within 500 m: …');
      expect(PlaygroundsNearLine.text(500, SpeedUnit.metric, count: 0), 'Playgrounds within 500 m: none');
      expect(PlaygroundsNearLine.text(500, SpeedUnit.metric, count: 3, nearestM: 120.4),
          'Playgrounds within 500 m: 3 (nearest 120 m)');
    });

    test('zoomToShowRadius: closer for small radii, clamped', () {
      final z500 = zoomToShowRadius(50, 500, 400);
      final z100 = zoomToShowRadius(50, 100, 400);
      expect(z100, greaterThan(z500));
      expect(z500, inInclusiveRange(12, 17));
      expect(zoomToShowRadius(50, 1, 400), 17);
      expect(zoomToShowRadius(50, 1e6, 400), 12);
      // The circle's diameter spans about a third of the view (unclamped case).
      final mpp = 156543.03392 * math.cos(50 * math.pi / 180) / math.pow(2, z500);
      expect(2 * 500 / mpp, closeTo(400 / 3, 1));
    });
  });

  group('labels and facts', () {
    test('PoiHit.label: name, else "Playground"; programs unchanged', () {
      final t = _table();
      expect(PoiHit.ref(PoiCategory.playground, t.row(0), 50, 20).label, 'Playground');
      expect(PoiHit.ref(PoiCategory.playground, t.row(2), 50, 20).label, 'Park playground');
      expect(PoiHit.ref(PoiCategory.playground, t.row(0), 50, 20).userId, 'N1');
      expect(refLabel(PoiCategory.sota, t, 0), 'n1');
    });

    test('playgroundFacts', () {
      expect(playgroundFacts(PlaygroundFlags.none), isEmpty);
      expect(playgroundFacts(const PlaygroundFlags(restricted: true, minAge: 3, maxAge: 12, fee: true, wheelchair: 'limited')),
          ['ages 3–12', 'fee', 'wheelchair: limited', 'restricted access']);
      expect(playgroundFacts(const PlaygroundFlags(minAge: 6)), ['ages 6+']);
      expect(playgroundFacts(const PlaygroundFlags(maxAge: 10)), ['ages up to 10']);
    });
  });

  group('Nearby list: restricted skipped before taking the k nearest', () {
    test('nearestRefs with skip widens until k public ones are found', () {
      final t = _table();
      bool skip(row) => isRestrictedExtra(row.extra as String);
      final two = PoiService.nearestRefs(PoiCategory.playground, t, 50, 20, 2, skip: (r) => skip(r));
      expect([for (final h in two) h.ref!.ref], ['n1', 'w3']);
      final all = PoiService.nearestRefs(PoiCategory.playground, t, 50, 20, 10);
      expect(all.length, 4);
      final pubAll = PoiService.nearestRefs(PoiCategory.playground, t, 50, 20, 10, skip: (r) => skip(r));
      expect(pubAll.length, 2, reason: 'table exhausted → stops');
      // Favourites-only path honours skip too.
      final fav = PoiService.nearestRefs(PoiCategory.playground, t, 50, 20, 10,
          only: {'N2', 'W3'}, skip: (r) => skip(r));
      expect([for (final h in fav) h.ref!.ref], ['w3']);
    });

    test('nearestRefs with skipRows (precomputed restricted rows) = the content-based skip', () {
      final t = _table();
      final rows = restrictedPlaygroundRows(t);
      bool skip(row) => isRestrictedExtra(row.extra as String);
      for (final k in [1, 2, 10]) {
        List<String?> refs(List<PoiHit> l) => [for (final h in l) h.ref!.ref];
        expect(refs(PoiService.nearestRefs(PoiCategory.playground, t, 50, 20, k, skipRows: rows)),
            refs(PoiService.nearestRefs(PoiCategory.playground, t, 50, 20, k, skip: (r) => skip(r))));
        expect(
            refs(PoiService.nearestRefs(PoiCategory.playground, t, 50, 20, k, only: {'N2', 'W3'}, skipRows: rows)),
            ['w3']);
      }
    });
  });

  group('POI pack state on the Offline maps screen', () {
    final bundled = (packId: 'playground-europe', stamp: (date: DateTime.utc(2026, 12, 20), version: 2026122012));

    test('not installed → download; installed same → up to date; newer in catalogue → update available', () {
      final na = _entry('playground-north-america');
      expect(poiPackStateFor(na, _Registry()), PoiPackState.notInstalled);
      final reg = _Registry(packs: [_installed('playground-north-america', DateTime.utc(2026, 12, 20), 2026122012)]);
      expect(poiPackStateFor(na, reg), PoiPackState.upToDate);
      final newer = _entry('playground-north-america', updated: '2027-03-01', version: 2027030112);
      expect(poiPackStateFor(newer, reg), PoiPackState.updateAvailable);
    });

    test('changed sha without versions → update available', () {
      final reg = _Registry(packs: [_installed('p', DateTime.utc(2026, 12, 20), 0, sha: 'b' * 64)]);
      expect(poiPackStateFor(_entry('p', version: 0), reg), PoiPackState.updateAvailable);
      final same = _Registry(packs: [_installed('p', DateTime.utc(2026, 12, 20), 0, sha: 'a' * 64)]);
      expect(poiPackStateFor(_entry('p', version: 0), same), PoiPackState.upToDate);
    });

    test('Europe: built in until the catalogue has newer data; a newer download supersedes the bundled table', () {
      final eu = _entry('playground-europe');
      expect(poiPackStateFor(eu, _Registry(bundled: bundled)), PoiPackState.builtIn);
      final newerEu = _entry('playground-europe', updated: '2027-03-01', version: 2027030112);
      expect(poiPackStateFor(newerEu, _Registry(bundled: bundled)), PoiPackState.updateAvailable);
      // Downloaded the newer one → it is used instead of the bundled table.
      final reg = _Registry(
          bundled: bundled, packs: [_installed('playground-europe', DateTime.utc(2027, 3, 1), 2027030112)]);
      expect(poiPackStateFor(newerEu, reg), PoiPackState.upToDate);
      // An app update brought even newer bundled data → the old download is ignored.
      final appUpdated = _Registry(
          bundled: (packId: 'playground-europe', stamp: (date: DateTime.utc(2027, 6, 1), version: 2027060112)),
          packs: [_installed('playground-europe', DateTime.utc(2027, 3, 1), 2027030112)]);
      expect(poiPackStateFor(newerEu, appUpdated), PoiPackState.builtIn);
    });

    test('unknown category → not installed (never crashes)', () {
      final e = MapCatalogPoiPack(
          id: 'x', category: 'benches', name: 'x', bounds: const MapBounds(0, 0, 1, 1), format: 'tsv',
          count: 1, attribution: '', bytes: 1, sha256: '', parts: const [MapCatalogPart(url: 'u', bytes: 1, sha256: '')]);
      expect(poiPackStateFor(e, _Registry()), PoiPackState.notInstalled);
    });
  });

  group('online lookup texts', () {
    final now = DateTime.utc(2026, 12, 20, 12);
    test('fetchAgeText', () {
      expect(fetchAgeText(now, now), 'just now');
      expect(fetchAgeText(now.subtract(const Duration(minutes: 5)), now), '5 min ago');
      expect(fetchAgeText(now.subtract(const Duration(hours: 3)), now), '3 h ago');
      expect(fetchAgeText(now.subtract(const Duration(days: 1, hours: 2)), now), '1 day ago');
      expect(fetchAgeText(now.subtract(const Duration(days: 40)), now), '40 days ago');
    });

    test('subtitle: age, saved, expired, hidden private, failure', () {
      final fresh = PlaygroundLookup(50, 20, 3, now, const []);
      expect(onlineLookupSubtitle(fresh, now), 'Fetched just now from OpenStreetMap (Overpass)');
      final saved = PlaygroundLookup(50, 20, 3, now.subtract(const Duration(days: 100)), const [],
          fromCache: true, expired: true, failure: const PlaygroundLookupException(PlaygroundLookupFailure.busy));
      final s = onlineLookupSubtitle(saved, now, hiddenRestricted: 2, offline: true);
      expect(s, contains('100 days ago'));
      expect(s, contains('saved on this phone (offline)'));
      expect(s, contains('may be out of date'));
      expect(s, contains('2 private hidden'));
      expect(s, contains('busy'));
    });
  });

  test('playground is table-backed (map / planner load it like a program table)', () {
    expect(PoiCategory.playground.hasRefTable, isTrue);
    expect(PoiCategory.playground.isReference, isFalse);
    expect(PoiCategory.tableBacked, contains(PoiCategory.playground));
  });
}
