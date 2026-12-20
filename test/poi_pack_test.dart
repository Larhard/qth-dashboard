import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

import '../tool/build_map_catalog.dart' as catalog_tool;

Uint8List _file(List<Playground> rows, {bool trailingNewline = true}) {
  var t = encodePlaygroundFile(DateTime.utc(2026, 12, 20), rows);
  if (!trailingNewline) t = t.substring(0, t.length - 1);
  return utf8.encode(t);
}

const _a = Playground(type: OsmType.node, osmId: 1, lat: 52.2, lon: 21.0); // Warsaw (bundled)
const _b = Playground(type: OsmType.way, osmId: 2, lat: 40.7, lon: -74.0); // New York (pack)
const _c = Playground(type: OsmType.node, osmId: 3, lat: -33.9, lon: 151.2); // Sydney (pack)

const _sha = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

Map<String, Object?> _packJson({String id = 'playground-north-america', String? kind, String format = 'tsv.gz'}) => {
      'id': id,
      if (kind != null) 'kind': kind,
      'category': 'playground',
      'name': 'Playgrounds — North America',
      'bounds': [-170.0, 15.0, -50.0, 72.0],
      'format': format,
      'count': 120000,
      'attribution': '© OpenStreetMap contributors',
      'license': 'ODbL 1.0',
      'updated': '2026-12-20',
      'bytes': 10,
      'sha256': _sha,
      'parts': [
        {'url': 'https://example.org/p.tsv.gz', 'bytes': 10, 'sha256': _sha}
      ],
    };

void main() {
  group('merge', () {
    test('bundled + packs → one table with every row; first header kept', () {
      final merged = concatRefFiles([
        _file([_a]),
        _file([_b], trailingNewline: false),
        _file([_c]),
      ]);
      final t = RefTable.fromBytes(merged);
      expect(t.length, 3);
      expect(t.header!.count, 1); // the bundled file's header
      expect(t.row(t.nearest(40.7, -74.0)!.index).ref, 'w2');
      expect(t.row(t.nearest(-33.9, 151.2)!.index).ref, 'n3');
      expect(t.row(t.nearest(52.2, 21.0)!.index).ref, 'n1');
    });

    test('single / empty inputs', () {
      final one = _file([_a]);
      expect(identical(concatRefFiles([one, Uint8List(0)]), one), isTrue);
      expect(concatRefFiles(const []), isEmpty);
    });
  });

  group('validation', () {
    test('header category and count are checked; gzip is detected', () {
      final f = _file([_a, _b]);
      expect(validatePack(f, 'playground').count, 2);
      expect(() => validatePack(f, 'sota'), throwsFormatException);
      expect(() => validatePack(utf8.encode('hello\n'), 'playground'), throwsFormatException);
      expect(() => validatePack(_file(const []), 'playground'), throwsFormatException);
      expect(isGzip(Uint8List.fromList(gzip.encode(f))), isTrue);
      expect(isGzip(f), isFalse);
    });

    test('file stem is safe for catalogue-provided ids', () {
      expect(packFileStem('playground-north-america'), 'playground-north-america');
      expect(packFileStem('../../etc/x'), '.._.._etc_x');
    });

    test('InstalledPoiPack JSON round trip; bad entries ignored', () {
      final p = InstalledPoiPack(
          id: 'playground-africa', categoryId: 'playground', date: DateTime.utc(2026, 12, 20), count: 5, bytes: 99);
      final back = InstalledPoiPack.fromJson(jsonDecode(jsonEncode(p.toJson())))!;
      expect((back.id, back.categoryId, back.date.year, back.date.month, back.date.day, back.count, back.bytes),
          (p.id, p.categoryId, 2026, 12, 20, 5, 99));
      expect(InstalledPoiPack.fromJson({'id': 'x'}), isNull);
      expect(InstalledPoiPack.fromJson('nope'), isNull);
    });
  });

  group('catalogue POI packs', () {
    test('parse, look up by category, round trip', () {
      final c = MapCatalog.fromJson({
        'format': 1,
        'regions': const [],
        'poiPacks': [_packJson()],
      });
      expect(c.poiPacks, hasLength(1));
      final p = c.poiPack('playground-north-america')!;
      expect(p.kind, 'poi');
      expect(p.category, 'playground');
      expect(p.count, 120000);
      expect(p.fileName, 'playground-north-america.tsv.gz');
      expect(p.partsConsistent, isTrue);
      expect(c.poiPacksFor('playground'), [p]);
      expect(c.poiPacksFor('sota'), isEmpty);
      final again = MapCatalog.parse(c.encode());
      expect(again.poiPacks.single.toJson(), p.toJson());
    });

    test('old catalogues (no poiPacks) parse and encode unchanged', () {
      const c = MapCatalog(generated: '2026-12-01');
      expect(c.toJson().containsKey('poiPacks'), isFalse);
      expect(MapCatalog.parse(c.encode()).poiPacks, isEmpty);
    });

    test('unknown kinds / formats are skipped, malformed packs rejected', () {
      final c = MapCatalog.fromJson({
        'format': 1,
        'poiPacks': [
          _packJson(id: 'future-kind', kind: 'vector'),
          _packJson(id: 'future-format', format: 'parquet'),
          _packJson(id: 'ok', kind: 'poi', format: 'tsv'),
        ],
      });
      expect(c.poiPacks.map((p) => p.id), ['ok']);
      expect(() => MapCatalog.fromJson({'format': 1, 'poiPacks': [_packJson()..remove('category')]}),
          throwsA(isA<MapCatalogParseException>()));
      expect(() => MapCatalog.fromJson({'format': 1, 'poiPacks': [_packJson(), _packJson()]}),
          throwsA(isA<MapCatalogParseException>()));
      expect(() => MapCatalog.fromJson({'format': 1, 'poiPacks': 'x'}), throwsA(isA<MapCatalogParseException>()));
    });

    test('withPoiPack adds then replaces; regions untouched', () {
      final p = MapCatalogPoiPack.fromJson(_packJson());
      final c1 = const MapCatalog().withPoiPack(p, generated: '2026-12-20');
      final c2 = c1.withPoiPack(MapCatalogPoiPack.fromJson({..._packJson(), 'count': 7}));
      expect(c2.poiPacks.single.count, 7);
      expect(c2.generated, '2026-12-20');
      expect(c2.regions, isEmpty);
    });

    test('build_map_catalog --poi-pack entry from the tool package.json', () {
      final pkg = {
        'kind': 'poi',
        'category': 'playground',
        'id': 'playground-singapore',
        'name': 'Playgrounds — Singapore',
        'description': 'OpenStreetMap leisure=playground, SG',
        'format': 'tsv.gz',
        'bounds': [103.6, 1.2, 104.0, 1.47],
        'count': 1000,
        'updated': '2026-12-20',
        'attribution': '© OpenStreetMap contributors',
        'license': 'ODbL 1.0',
        'bytes': 12,
        'sha256': _sha,
        'parts': [
          {'name': 'playground-singapore.tsv.gz', 'bytes': 12, 'sha256': _sha}
        ],
      };
      final p = catalog_tool.buildPoiPack(pkg, 'https://example.org/rel');
      expect(p.parts.single.url, 'https://example.org/rel/playground-singapore.tsv.gz');
      expect(p.id, 'playground-singapore');
      expect(
          () => catalog_tool.buildPoiPack({...pkg, 'bytes': 13}, 'https://example.org/rel'), throwsFormatException);
    });
  });

  group('versions and updates', () {
    test('#pack meta line is written after the header, read back, and skipped by RefTable', () {
      final text = encodePlaygroundFile(DateTime.utc(2026, 12, 20), [_a, _b],
          meta: const PoiPackMeta('playground-europe', 20261220, 'europe'));
      final lines = text.split('\n');
      expect(lines[1], '#pack\tid=playground-europe\tversion=20261220\tcoverage=europe');
      final bytes = utf8.encode(text);
      final m = PoiPackMeta.of(bytes)!;
      expect((m.id, m.version, m.coverage), ('playground-europe', 20261220, 'europe'));
      expect(validatePack(bytes, 'playground').count, 2);
      final t = RefTable.fromBytes(bytes);
      expect(t.length, 2);
      expect(t.header!.categoryId, 'playground');
      expect(PoiPackMeta.of(_file([_a])), isNull);
      expect(PoiPackMeta.parse('#pack\tid=x'), isNull);
    });

    test('catalogue entry carries the version (0 when absent)', () {
      expect(MapCatalogPoiPack.fromJson({..._packJson(), 'version': 20261220}).version, 20261220);
      expect(MapCatalogPoiPack.fromJson(_packJson()).version, 0);
      final p = MapCatalogPoiPack.fromJson({..._packJson(), 'version': 7});
      expect(MapCatalog.parse(MapCatalog(poiPacks: [p]).encode()).poiPacks.single.version, 7);
    });

    PoiDataStamp st(int day, [int v = 0]) => (date: DateTime.utc(2026, 12, day), version: v);
    InstalledPoiPack inst(int day, [int v = 0, String sha = '']) => InstalledPoiPack(
        id: 'playground-europe', categoryId: 'playground', date: DateTime.utc(2026, 12, day), count: 1, bytes: 1,
        version: v, sha256: sha);

    test('isNewerStamp: version first, date when a version is unknown', () {
      expect(isNewerStamp(st(1, 2), st(20, 1)), isTrue);
      expect(isNewerStamp(st(20, 1), st(1, 2)), isFalse);
      expect(isNewerStamp(st(2), st(1, 5)), isTrue);
      expect(isNewerStamp(st(1, 1), st(1, 1)), isFalse);
    });

    test('poiPackState for a plain pack', () {
      expect(poiPackState(catalog: st(20, 20261220)), PoiPackState.notInstalled);
      expect(poiPackState(catalog: st(20, 20261220), installed: inst(20, 20261220)), PoiPackState.upToDate);
      expect(poiPackState(catalog: st(25, 20261225), installed: inst(20, 20261220)), PoiPackState.updateAvailable);
      expect(poiPackState(catalog: st(1, 20261201), installed: inst(20, 20261220)), PoiPackState.upToDate);
      // Same date, no version, different file → rebuilt: update.
      expect(poiPackState(catalog: st(20), catalogSha256: 'b', installed: inst(20, 0, 'a')),
          PoiPackState.updateAvailable);
    });

    test('poiPackState for the bundled table\'s pack (Europe)', () {
      final bundled = st(10, 20261210);
      expect(poiPackState(catalog: st(10, 20261210), bundled: bundled), PoiPackState.builtIn);
      expect(poiPackState(catalog: st(5, 20261205), bundled: bundled), PoiPackState.builtIn);
      expect(poiPackState(catalog: st(20, 20261220), bundled: bundled), PoiPackState.updateAvailable);
      expect(poiPackState(catalog: st(20, 20261220), bundled: bundled, installed: inst(20, 20261220)),
          PoiPackState.upToDate);
      // App update shipped newer data than the old download: built in again.
      expect(poiPackState(catalog: st(20, 20261220), bundled: st(25, 20261225), installed: inst(20, 20261220)),
          PoiPackState.builtIn);
    });
  });

  group('poiPackState "changed" (same version 0, other sha) — negative cases (T2-10)', () {
    PoiDataStamp st(int day, [int v = 0]) => (date: DateTime.utc(2026, 12, day), version: v);
    InstalledPoiPack inst(int day, [int v = 0, String sha = '']) => InstalledPoiPack(
        id: 'playground-x', categoryId: 'playground', date: DateTime.utc(2026, 12, day), count: 1, bytes: 1,
        version: v, sha256: sha);

    test('no update when the catalogue lists a version (versions decide)', () {
      expect(poiPackState(catalog: st(20, 5), catalogSha256: 'b', installed: inst(20, 5, 'a')), PoiPackState.upToDate);
    });
    test('no update when either checksum is unknown', () {
      expect(poiPackState(catalog: st(20), catalogSha256: '', installed: inst(20, 0, 'a')), PoiPackState.upToDate);
      expect(poiPackState(catalog: st(20), catalogSha256: 'b', installed: inst(20, 0, '')), PoiPackState.upToDate);
    });
    test('no update when the checksums match', () {
      expect(poiPackState(catalog: st(20), catalogSha256: 'a', installed: inst(20, 0, 'a')), PoiPackState.upToDate);
    });
    test('no update when the installed data is newer than the catalogue entry', () {
      expect(poiPackState(catalog: st(10), catalogSha256: 'b', installed: inst(20, 0, 'a')), PoiPackState.upToDate);
    });
    test('not "changed" when the bundled copy is in use (download not newer)', () {
      expect(
          poiPackState(catalog: st(20), catalogSha256: 'b', installed: inst(10, 0, 'a'), bundled: st(15)),
          PoiPackState.updateAvailable,
          reason: 'catalogue newer than the bundled copy in use — a date update, not a checksum one');
      expect(poiPackState(catalog: st(15), catalogSha256: 'b', installed: inst(10, 0, 'a'), bundled: st(15)),
          PoiPackState.builtIn);
    });
  });

  group('selectPackSources — what is merged into one table (T2-1)', () {
    const bundledId = 'playground-europe';
    final bundledStamp = (date: DateTime.utc(2026, 12, 10), version: 2026121000);
    final bp = (packId: bundledId, stamp: bundledStamp);
    InstalledPoiPack pack(String id, int day, [int version = 0]) => InstalledPoiPack(
        id: id, categoryId: 'playground', date: DateTime.utc(2026, 12, day), count: 1, bytes: 1, version: version);
    List<String> ids(PackSources s) => [for (final p in s.packs) p.id];

    test('(a) nothing installed → the bundled table alone', () {
      final s = selectPackSources(hasBundled: true, bundledPack: bp, installed: const []);
      expect(s.useBundled, isTrue);
      expect(s.packs, isEmpty);
      expect(s.stale, isEmpty);
      expect(s.isEmpty, isFalse);
    });

    test('(b) other regions are merged with the bundled table', () {
      final s = selectPackSources(
          hasBundled: true, bundledPack: bp, installed: [pack('playground-na', 1), pack('playground-oc', 2)]);
      expect(s.useBundled, isTrue);
      expect(ids(s), ['playground-na', 'playground-oc']);
    });

    test('(c) a NEWER copy of the bundled pack replaces the bundled table — never both', () {
      final s = selectPackSources(
          hasBundled: true, bundledPack: bp, installed: [pack(bundledId, 20, 2026122000), pack('playground-na', 1)]);
      expect(s.useBundled, isFalse);
      expect(ids(s), [bundledId, 'playground-na'], reason: 'installation order kept');
      expect(s.stale, isEmpty);
    });

    test('(d) an older or equal copy is ignored and reported stale (app update shipped fresher data)', () {
      for (final old in [pack(bundledId, 5, 2026120500), pack(bundledId, 10, 2026121000)]) {
        final s = selectPackSources(hasBundled: true, bundledPack: bp, installed: [old, pack('playground-na', 1)]);
        expect(s.useBundled, isTrue);
        expect(ids(s), ['playground-na']);
        expect(s.stale, [old]);
      }
    });

    test('(e) no bundled table (other builds / web): every pack, none stale', () {
      final s = selectPackSources(hasBundled: false, installed: [pack(bundledId, 5), pack('playground-na', 1)]);
      expect(s.useBundled, isFalse);
      expect(ids(s), [bundledId, 'playground-na']);
      expect(s.stale, isEmpty);
      expect(selectPackSources(hasBundled: false, installed: const []).isEmpty, isTrue);
    });

    test('(f) version decides over the date; an unknown version (0) falls back to the date', () {
      // Later date but lower version → older.
      var s = selectPackSources(hasBundled: true, bundledPack: bp, installed: [pack(bundledId, 25, 2026110100)]);
      expect(s.useBundled, isTrue);
      expect(s.stale, hasLength(1));
      // No version in the file: the later date wins.
      s = selectPackSources(hasBundled: true, bundledPack: bp, installed: [pack(bundledId, 25)]);
      expect(s.useBundled, isFalse);
      expect(ids(s), [bundledId]);
      // A bundled table that isn't published as a pack: every pack merges.
      s = selectPackSources(hasBundled: true, installed: [pack(bundledId, 1)]);
      expect(s.useBundled, isTrue);
      expect(ids(s), [bundledId]);
    });
  });

  group('selectPackSources — a world table is used alone (S14)', () {
    const worldId = 'playground-world';
    final worldStamp = (date: DateTime.utc(2026, 12, 20), version: 2026122012);
    final bw = (packId: worldId, stamp: worldStamp);
    InstalledPoiPack pack(String id, int day, [int version = 0]) => InstalledPoiPack(
        id: id, categoryId: 'playground', date: DateTime.utc(2026, 12, day), count: 1, bytes: 1, version: version);
    List<String> ids(Iterable<InstalledPoiPack> s) => [for (final p in s) p.id];

    test('isWorldPack', () {
      expect(isWorldPack('playground-world'), isTrue);
      expect(isWorldPack('playground-europe'), isFalse);
      expect(isWorldPack('playground-north-america'), isFalse);
    });

    test('migration: an installed playground-europe (older app) is stale under the bundled world — no duplicates', () {
      final eu = pack('playground-europe', 25, 2026122512); // even NEWER than the world: still redundant
      final na = pack('playground-north-america', 1, 2026120112);
      final s = selectPackSources(hasBundled: true, bundledPack: bw, installed: [eu, na]);
      expect(s.useBundled, isTrue);
      expect(s.packs, isEmpty, reason: 'the world table already holds every region');
      expect(ids(s.stale), ['playground-europe', 'playground-north-america']);
    });

    test('a newer installed playground-world replaces the bundled one; regional packs stay stale', () {
      final w = pack(worldId, 28, 2026122812), eu = pack('playground-europe', 1);
      final s = selectPackSources(hasBundled: true, bundledPack: bw, installed: [eu, w]);
      expect(s.useBundled, isFalse);
      expect(ids(s.packs), [worldId]);
      expect(ids(s.stale), ['playground-europe']);
    });

    test('an older or equal installed playground-world is stale (the app update brought newer data)', () {
      for (final old in [pack(worldId, 10, 2026121012), pack(worldId, 20, 2026122012)]) {
        final s = selectPackSources(hasBundled: true, bundledPack: bw, installed: [old]);
        expect(s.useBundled, isTrue);
        expect(s.packs, isEmpty);
        expect(s.stale, [old]);
      }
    });

    test('no bundled world (a build without it): an installed world pack is used alone', () {
      final w = pack(worldId, 5), na = pack('playground-north-america', 1);
      var s = selectPackSources(hasBundled: false, installed: [na, w]);
      expect(s.useBundled, isFalse);
      expect(ids(s.packs), [worldId]);
      expect(ids(s.stale), ['playground-north-america']);
      // An old app's bundled Europe + an installed world: the world replaces both.
      s = selectPackSources(
          hasBundled: true,
          bundledPack: (packId: 'playground-europe', stamp: worldStamp),
          installed: [pack('playground-europe', 1), w]);
      expect(s.useBundled, isFalse);
      expect(ids(s.packs), [worldId]);
      expect(ids(s.stale), ['playground-europe']);
    });

    test('without any world table the regional rules are unchanged', () {
      final s = selectPackSources(
          hasBundled: true,
          bundledPack: (packId: 'playground-europe', stamp: worldStamp),
          installed: [pack('playground-north-america', 1)]);
      expect(s.useBundled, isTrue);
      expect(ids(s.packs), ['playground-north-america']);
      expect(s.stale, isEmpty);
    });
  });

  group('relative catalogue URLs', () {
    test('resolveCatalogUrl', () {
      const cat = 'https://maps.example.org/maps/catalog.json';
      expect(resolveCatalogUrl(cat, 'v/2026-12-20/a.tsv.gz'), 'https://maps.example.org/maps/v/2026-12-20/a.tsv.gz');
      expect(resolveCatalogUrl(cat, '/other/a'), 'https://maps.example.org/other/a');
      expect(resolveCatalogUrl(cat, 'https://github.com/x/a'), 'https://github.com/x/a');
      expect(resolveCatalogUrl('not a url', 'v/a'), 'v/a');
      const part = MapCatalogPart(url: 'v/x.tsv.gz', bytes: 1, sha256: _sha);
      expect(part.resolvedAgainst(cat).url, 'https://maps.example.org/maps/v/x.tsv.gz');
    });

    test('a catalogue with relative part URLs parses (--check needs no http)', () {
      final c = MapCatalog.fromJson({
        'format': 1,
        'poiPacks': [
          {
            ..._packJson(),
            'parts': [
              {'url': 'v/2026-12-20/p.tsv.gz', 'bytes': 10, 'sha256': _sha}
            ]
          }
        ],
      });
      expect(c.poiPacks.single.parts.single.url, 'v/2026-12-20/p.tsv.gz');
      final p = catalog_tool.buildPoiPack({
        ..._packJson(),
        'parts': [
          {'name': 'p.tsv.gz', 'bytes': 10, 'sha256': _sha}
        ]
      }, 'v/2026-12-20');
      expect(p.parts.single.url, 'v/2026-12-20/p.tsv.gz');
    });
  });
}
