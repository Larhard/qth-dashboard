import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';

import '../tool/fetch_playgrounds.dart' show mirrorCandidates, stampVersion, mergeSortedRows, sameBody;
import 'dart:typed_data';
import '../tool/src/digest.dart';

/// End-to-end runs of tool/fetch_playgrounds.dart on a bare Dart VM, fed from
/// a pre-filled per-country cache (no network).
void main() {
  group('digest', () {
    test('SHA-256 matches package:crypto', () {
      for (final n in [0, 1, 55, 56, 63, 64, 65, 1000, 100000]) {
        final data = List<int>.generate(n, (i) => (i * 31 + 7) & 0xFF);
        expect(sha256Hex(data), crypto.sha256.convert(data).toString(), reason: '$n bytes');
      }
    });

    test('deterministic gzip: fixed header, round-trips, stable', () {
      final data = utf8.encode('#qthrefs\t1\tplayground\t2026-12-20\t1\nn1\t\t50\t19\n' * 50);
      final a = deterministicGzip(data), b = deterministicGzip(data);
      expect(a, b);
      expect(a.sublist(0, 10), [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 2, 0xFF]);
      expect(gzip.decode(a), data);
      expect(crc32(utf8.encode('123456789')), 0xCBF43926);
    });
  });

  test('mirror URL candidates and version stamps', () {
    const m = 'https://download.openstreetmap.fr/extracts/';
    expect(mirrorCandidates('https://download.geofabrik.de/europe/netherlands/netherlands-latest.osm.pbf', m), [
      '${m}europe/netherlands-latest.osm.pbf',
      '${m}europe/netherlands/netherlands-latest.osm.pbf',
    ]);
    expect(mirrorCandidates('https://download.geofabrik.de/europe/germany-latest.osm.pbf', m),
        ['${m}europe/germany-latest.osm.pbf']);
    expect(mirrorCandidates('https://download.geofabrik.de/europe/germany-latest.osm.pbf', ''), isEmpty);
    expect(mirrorCandidates('https://example.org/x.osm.pbf', m), isEmpty);
    expect(stampVersion(DateTime.utc(2026, 12, 19, 21, 20)), 2026121921);
  });

  test('streaming merge of sorted country files: order, de-duplication, bounds', () {
    Uint8List f(List<Playground> rows) => utf8.encode(encodePlaygroundFile(DateTime.utc(2026, 12, 20), rows));
    final a = f(const [
      Playground(type: OsmType.node, osmId: 2, lat: 50, lon: 19),
      Playground(type: OsmType.way, osmId: 10, lat: 51, lon: 20, name: 'A'),
    ]);
    final b = f(const [
      Playground(type: OsmType.node, osmId: 1, lat: 49, lon: 18),
      Playground(type: OsmType.way, osmId: 10, lat: 51.5, lon: 20.5), // same object, other source: first file wins
      Playground(type: OsmType.relation, osmId: 3, lat: 52, lon: 21),
    ]);
    final m = mergeSortedRows([a, b]);
    expect(m.count, 4);
    expect(utf8.decode(m.body), 'n1\t\t49\t18\nn2\t\t50\t19\nw10\tA\t51\t20\nr3\t\t52\t21\n');
    expect(m.bounds, (w: 18.0, s: 49.0, e: 21.0, n: 52.0));
    // Same as encoding everything at once (modulo the duplicate rule).
    expect(sameBody(utf8.encode('#h\n#pack\n${utf8.decode(m.body)}'), utf8.encode('#other\n${utf8.decode(m.body)}')), isTrue);
    expect(sameBody(a, b), isFalse);
    expect(mergeSortedRows(const []).count, 0);
  });

  group('fetch_playgrounds (cached input, no network)', () {
    late Directory tmp;
    late String cache, out, pub;

    // The tool caches countries gzip'd; [legacy] writes the uncompressed
    // form older versions left behind (converted on first read).
    void seedCountry(String cc, List<Playground> rows, DateTime t, {int version = 2026122008, bool legacy = false}) {
      final text = encodePlaygroundFile(t, rows, meta: PoiPackMeta('country-$cc', version, 'test'));
      final gz = File('$cache/countries/$cc.tsv.gz'), plain = File('$cache/countries/$cc.tsv');
      for (final f in [gz, plain]) {
        if (f.existsSync()) f.deleteSync();
      }
      if (legacy) {
        plain
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(text);
      } else {
        gz
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(gzip.encode(utf8.encode(text)));
      }
    }

    Future<ProcessResult> run([List<String> extra = const []]) => Process.run('dart', [
          'tool/fetch_playgrounds.dart',
          '--countries', 'AA,BB',
          '--id', 'test',
          '--name', 'Test',
          '--cache', cache,
          '--out-dir', out,
          '--publish-dir', pub,
          '--no-assets',
          ...extra,
        ], runInShell: true);

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('pgtool');
      cache = '${tmp.path}/cache';
      out = '${tmp.path}/out';
      pub = '${tmp.path}/pub';
      final t = DateTime.utc(2026, 12, 20);
      seedCountry('AA', const [
        Playground(type: OsmType.way, osmId: 5, lat: 50.1, lon: 19.1),
        Playground(type: OsmType.node, osmId: 9, lat: 50.2, lon: 19.2),
      ], t, legacy: true);
      seedCountry('BB', const [
        Playground(type: OsmType.node, osmId: 9, lat: 50.2, lon: 19.2), // border duplicate
        Playground(type: OsmType.node, osmId: 3, lat: 48, lon: 17, flags: PlaygroundFlags(restricted: true)),
      ], t);
      // An existing catalogue with a map region must be kept.
      Directory(pub).createSync(recursive: true);
      File('$pub/catalog.json').writeAsStringSync(jsonEncode({
        'format': 1,
        'generated': '2026-12-01',
        'regions': [
          {
            'id': 'pl-mountains',
            'name': 'Polish mountains',
            'bounds': [14, 49, 24, 51],
            'minZoom': 6,
            'maxZoom': 15,
            'format': 'jpg',
            'attribution': '© OSM',
            'bytes': 1,
            'sha256': 'a' * 64,
            'parts': [
              {'url': 'pl-mountains.mbtiles', 'bytes': 1, 'sha256': 'a' * 64}
            ],
          }
        ],
      }));
    });

    tearDown(() => tmp.deleteSync(recursive: true));

    test('builds, publishes into v/<date>/, merges the catalogue; re-run is a no-op', () async {
      final r1 = await run();
      expect(r1.exitCode, 0, reason: '${r1.stdout}\n${r1.stderr}');
      final cat = MapCatalog.parse(File('$pub/catalog.json').readAsStringSync());
      expect(cat.region('pl-mountains'), isNotNull);
      final p = cat.poiPack('playground-test')!;
      expect(p.count, 3);
      expect(p.version, 2026122008);
      expect(p.updated, '2026-12-20');
      expect(p.parts.single.url, 'v/2026-12-20/playground-test-2026122008.tsv.gz');
      // The legacy uncompressed cache was converted to gzip.
      expect(File('$cache/countries/AA.tsv').existsSync(), isFalse);
      expect(decodePlaygroundFile(utf8.decode(gzip.decode(File('$cache/countries/AA.tsv.gz').readAsBytesSync()))).length, 2);
      final file = File('$pub/${p.parts.single.url}');
      final gz = file.readAsBytesSync();
      expect(sha256Hex(gz), p.sha256);
      final text = utf8.decode(gzip.decode(gz));
      expect(text.split('\n')[1], '#pack\tid=playground-test\tversion=2026122008\tcoverage=test');
      expect(decodePlaygroundFile(text).map((e) => e.ref), ['n3', 'n9', 'w5']);
      final catText = File('$pub/catalog.json').readAsStringSync();

      final r2 = await run();
      expect(r2.exitCode, 0, reason: '${r2.stderr}');
      expect(File('$pub/catalog.json').readAsStringSync(), catText); // byte-identical
      expect(File('$out/playground-test.tsv.gz').readAsBytesSync(), gz);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('changed data → new version alongside the old file (kept until pruned)', () async {
      expect((await run()).exitCode, 0);
      seedCountry('BB', const [Playground(type: OsmType.node, osmId: 4, lat: 47, lon: 16)], DateTime.utc(2026, 12, 21),
          version: 2026122110);
      final r = await run(['--keep-days', '0']);
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
      final p = MapCatalog.parse(File('$pub/catalog.json').readAsStringSync()).poiPack('playground-test')!;
      expect(p.version, 2026122110);
      expect(p.parts.single.url, 'v/2026-12-21/playground-test-2026122110.tsv.gz');
      // Superseded file: recorded on this run, deleted on the next (keep-days 0).
      expect(File('$pub/v/2026-12-20/playground-test-2026122008.tsv.gz').existsSync(), isTrue);
      expect(jsonDecode(File('$pub/.superseded.json').readAsStringSync()), contains('v/2026-12-20/playground-test-2026122008.tsv.gz'));
      expect((await run(['--keep-days', '0'])).exitCode, 0);
      expect(File('$pub/v/2026-12-20/playground-test-2026122008.tsv.gz').existsSync(), isFalse);
      expect(Directory('$pub/v/2026-12-20').existsSync(), isFalse);
      expect(File('$pub/v/2026-12-21/playground-test-2026122110.tsv.gz').existsSync(), isTrue);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a held lock → exit 75; bad usage → exit 2', () async {
      File('$cache/fetch_playgrounds.lock')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('pid 1');
      expect((await run()).exitCode, 75);
      File('$cache/fetch_playgrounds.lock').deleteSync();
      expect((await Process.run('dart', ['tool/fetch_playgrounds.dart', '--nope'], runInShell: true)).exitCode, 2);
      expect((await run(['--min-free-disk', 'lots'])).exitCode, 2);
      // Not enough room to publish: nothing published, previous data kept (needs df: skipped where absent).
      final r = await run(['--min-free-disk', '999999G']);
      if (!'${r.stdout}${r.stderr}'.contains('df')) {
        expect(r.exitCode, isNot(0));
        expect(File('$pub/catalog.json').readAsStringSync(), isNot(contains('poiPacks')));
      }
    });
  });
}
