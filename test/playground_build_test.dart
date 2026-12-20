import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// Relative (not package:) imports: the tool imports lib/ relatively, and
// types must come from the same library URI.
import '../lib/models/map_catalog.dart';
import '../lib/refdata/playgrounds.dart';

import '../tool/build_map_catalog.dart' as catalog_tool;
import '../tool/src/digest.dart';
import '../tool/src/playground_build.dart';

/// Unit tests of the pure helpers of tool/fetch_playgrounds.dart
/// (tool/src/playground_build.dart) and of build_map_catalog's part copy.
void main() {
  group('territory clipping', () {
    Playground at(int id, double lat, double lon) => Playground(type: OsmType.node, osmId: id, lat: lat, lon: lon);

    test('alias boxes are sane and every clipped code is an alias', () {
      expect(aliasClip, isNotEmpty);
      aliasClip.forEach((cc, box) {
        final (w, s, e, n) = box;
        expect(w < e, isTrue, reason: '$cc west < east');
        expect(s < n, isTrue, reason: '$cc south < north');
        expect(w >= -180 && e <= 180 && s >= -90 && n <= 90, isTrue, reason: '$cc in range');
        expect(geofabrikAlias, contains(cc), reason: '$cc must be served via geofabrikAlias');
      });
    });

    test('keeps points inside the territory, drops the parent extract', () {
      final cases = {
        // cc: (inside, outside — a point of the parent extract)
        'VA': (at(1, 41.9029, 12.4534), at(2, 41.8902, 12.4922)), // St Peter's / Colosseum (Rome)
        'AX': (at(1, 60.0973, 19.9348), at(2, 60.1699, 24.9384)), // Mariehamn / Helsinki
        'JE': (at(1, 49.1858, -2.1100), at(2, 49.4542, -2.5367)), // St Helier / St Peter Port
        'GG': (at(1, 49.4542, -2.5367), at(2, 49.1858, -2.1100)), // St Peter Port / St Helier
      };
      cases.forEach((cc, c) {
        final (inside, outside) = c;
        expect(clipTerritory(cc, [inside, outside]).map((p) => p.osmId), [1], reason: cc);
      });
      // Inclusive edges.
      final (w, s, e, n) = aliasClip['VA']!;
      expect(clipTerritory('VA', [at(1, s, w), at(2, n, e)]).length, 2);
    });

    test('other codes pass through unchanged', () {
      final rows = [at(1, 41.89, 12.49), at(2, 60.17, 24.94)];
      expect(clipTerritory('IT', rows), same(rows));
      expect(clipTerritory('XK', rows), same(rows)); // alias without a clip box
    });
  });

  group('Overpass completeness', () {
    test('counted query adds a ::count column and out count', () {
      final q = overpassCountedCsvQuery('DE');
      expect(q, contains(',::count;false;'));
      expect(q, endsWith('out center qt;out count;'));
      expect(q.replaceFirst(',::count', '').replaceFirst('out count;', ''), overpassAreaCsvQuery('DE'));
    });

    const row = 'node\t9\t50.2\t19.2\tSwings\t\t\t\t\t\t';
    const row2 = 'way\t5\t50.1\t19.1\t\t\t\t\t\t\t';
    String footer(int n) => 'count\t0\t\t\t\t\t\t\t\t\t$n';

    test('complete answers', () {
      expect(overpassCsvIncomplete('$row\n$row2\n${footer(2)}\n'), isNull);
      expect(overpassCsvIncomplete(footer(0)), isNull);
      // The data rows still parse; the footer is skipped.
      expect(parseOverpassCsv('$row\n$row2\n${footer(2)}\n').length, 2);
    });

    test('truncated or inconsistent answers', () {
      expect(overpassCsvIncomplete('$row\n$row2\n'), contains('no count footer'));
      expect(overpassCsvIncomplete(''), contains('no count footer'));
      expect(overpassCsvIncomplete('$row\n${footer(2)}\n'), contains('says 2, got 1'));
      expect(overpassCsvIncomplete('${footer(1)}\n$row\n'), contains('after the count footer'));
      expect(overpassCsvIncomplete('$row\ncount\t0\t\tx\n'), contains('unreadable'));
    });
  });

  test('shrink guard: empty or > 50% drop fails unless allowed', () {
    expect(shrinkProblem(0, null), contains('0 playgrounds'));
    expect(shrinkProblem(0, 120), contains('previously 120'));
    expect(shrinkProblem(49, 100), contains('> 50% drop'));
    expect(shrinkProblem(50, 100), isNull);
    expect(shrinkProblem(5, null), isNull);
    expect(shrinkProblem(5, 0), isNull);
    expect(shrinkProblem(300, 100), isNull);
    expect(shrinkProblem(0, 100, allowShrink: true), isNull);
    expect(shrinkProblem(1, 100, allowShrink: true), isNull);
  });

  test('next pack version: stamp, but always above the previous one', () {
    final t = DateTime.utc(2026, 12, 20, 8, 30);
    expect(nextPackVersion(t, null), 2026122008);
    expect(nextPackVersion(t, 2026122008), 2026122009); // same data time, rows changed
    expect(nextPackVersion(t, 2026122015), 2026122016);
    expect(nextPackVersion(t, 2026121923), 2026122008); // newer data
  });

  group('files and catalogue', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('pgbuild'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('versioned files are written once and never overwritten with other bytes', () {
      final f = File('${tmp.path}/v/2026-12-20/playground-x-2026122008.tsv.gz');
      final a = utf8.encode('aaa'), b = utf8.encode('bbb');
      expect(publishVersionedFile(f, a, sha256Hex(a)), isTrue);
      expect(f.readAsBytesSync(), a);
      expect(File('${f.path}.part').existsSync(), isFalse);
      expect(publishVersionedFile(f, a, sha256Hex(a)), isFalse); // same bytes: no-op
      expect(() => publishVersionedFile(f, b, sha256Hex(b)), throwsStateError);
      expect(f.readAsBytesSync(), a); // untouched
      // Data that doesn't match its sha256 is never put in place.
      final g = File('${tmp.path}/v/2026-12-20/other.tsv.gz');
      expect(() => publishVersionedFile(g, a, sha256Hex(b)), throwsStateError);
      expect(g.existsSync(), isFalse);
    });

    Map<String, Object?> pack(String id, {int version = 2026122008, String sha = 'b'}) => {
          'kind': 'poi',
          'category': 'playground',
          'id': id,
          'name': 'Playgrounds $id',
          'format': 'tsv.gz',
          'bounds': [10.0, 40.0, 20.0, 50.0],
          'count': 3,
          'version': version,
          'updated': '2026-12-20',
          'attribution': '© OpenStreetMap contributors',
          'license': 'ODbL 1.0',
          'bytes': 10,
          'sha256': sha * 64,
          'parts': [
            {'url': 'v/2026-12-20/$id-$version.tsv.gz', 'bytes': 10, 'sha256': sha * 64},
          ],
        };

    test('raw-JSON catalogue merge keeps unknown keys, regions and packs verbatim', () {
      final existing = const JsonEncoder.withIndent('  ').convert({
        'format': 1,
        'generated': '2026-12-01',
        'x-note': {'keep': true},
        'regions': [
          {
            'id': 'r1', 'name': 'R', 'bounds': [14, 49, 24, 51], 'minZoom': 6, 'maxZoom': 15, 'format': 'jpg',
            'attribution': '© OSM', 'bytes': 1, 'sha256': 'a' * 64, 'futureField': 42,
            'parts': [{'url': 'r1.mbtiles', 'bytes': 1, 'sha256': 'a' * 64}],
          }
        ],
        'poiPacks': [
          {'kind': 'future-kind', 'id': 'weird', 'whatever': [1, 2]},
          pack('playground-a')..['extra'] = 'kept?',
          pack('playground-b'),
        ],
      });
      final text = mergeCatalogPoiPacks(existing, [pack('playground-a', version: 2026122109, sha: 'c'), pack('playground-new')],
          '2026-12-21')!;
      final j = jsonDecode(text) as Map<String, Object?>;
      final old = jsonDecode(existing) as Map<String, Object?>;
      expect(j['generated'], '2026-12-21');
      expect(j['x-note'], old['x-note']);
      expect(j['regions'], old['regions']); // incl. futureField
      final packs = (j['poiPacks'] as List).cast<Map<String, Object?>>();
      expect(packs.map((p) => p['id']), ['weird', 'playground-a', 'playground-b', 'playground-new']);
      expect(packs[0], (old['poiPacks'] as List)[0]); // unparseable kind kept
      expect(packs[1]['version'], 2026122109); // replaced as a whole
      expect(packs[1].containsKey('extra'), isFalse);
      expect(packs[2], (old['poiPacks'] as List)[2]);
      expect(MapCatalog.parse(text).poiPacks.length, 3);
      expect(catalogPoiPartUrls(text), [
        'v/2026-12-20/playground-a-2026122109.tsv.gz',
        'v/2026-12-20/playground-b-2026122008.tsv.gz',
        'v/2026-12-20/playground-new-2026122008.tsv.gz',
      ]);

      // Same entries again → unchanged (null); no catalogue → a new one.
      expect(mergeCatalogPoiPacks(text, [pack('playground-a', version: 2026122109, sha: 'c')], '2026-12-22'), isNull);
      final fresh = mergeCatalogPoiPacks(null, [pack('playground-a')], '2026-12-22')!;
      expect(MapCatalog.parse(fresh).poiPack('playground-a'), isNotNull);
      expect(MapCatalog.parse(fresh).regions, isEmpty);
      // A result the phone can't parse is refused.
      expect(() => mergeCatalogPoiPacks(null, [pack('playground-a')..remove('parts')], '2026-12-22'), throwsA(anything));
    });

    test('free-space probe: QTH_FAKE_FREE_BYTES overrides df', () {
      expect(freeDiskBytes(tmp.path, environment: {'QTH_FAKE_FREE_BYTES': '12345'}), 12345);
      expect(freeDiskBytes(tmp.path, environment: {'QTH_FAKE_FREE_BYTES': 'unknown'}), isNull);
    });

    test('build_map_catalog copies POI pack parts next to the catalogue (sha256 checked)', () {
      final src = Directory('${tmp.path}/poi-packs')..createSync();
      final rel = Directory('${tmp.path}/release');
      final data = utf8.encode('pack bytes');
      File('${src.path}/playground-x.tsv.gz').writeAsBytesSync(data);
      final pkg = <String, Object?>{
        'parts': [
          {'name': 'playground-x.tsv.gz', 'bytes': data.length, 'sha256': sha256Hex(data)},
        ],
      };
      expect(catalog_tool.copyPoiPackParts(pkg, src, rel), ['playground-x.tsv.gz']);
      expect(File('${rel.path}/playground-x.tsv.gz').readAsBytesSync(), data);
      expect(catalog_tool.copyPoiPackParts(pkg, src, rel), isEmpty); // already there
      expect(catalog_tool.copyPoiPackParts(pkg, src, src), isEmpty); // same dir
      // Missing or corrupt source → refused.
      final bad = {
        'parts': [
          {'name': 'playground-y.tsv.gz', 'bytes': 1, 'sha256': 'f' * 64},
        ],
      };
      expect(() => catalog_tool.copyPoiPackParts(bad, src, rel), throwsFormatException);
      File('${src.path}/playground-y.tsv.gz').writeAsStringSync('x');
      expect(() => catalog_tool.copyPoiPackParts(bad, src, rel), throwsFormatException);
      expect(File('${rel.path}/playground-y.tsv.gz').existsSync(), isFalse);
      expect(
          () => catalog_tool.copyPoiPackParts({
                'parts': [
                  {'name': '../evil', 'bytes': 1, 'sha256': 'f' * 64},
                ],
              }, src, rel),
          throwsFormatException);
    });
  });
}
