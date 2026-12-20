import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';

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

  group('fetch_playgrounds (cached input, no network)', () {
    late Directory tmp;
    late String cache, out, pub;

    void seedCountry(String cc, List<Playground> rows, DateTime t) {
      File('$cache/countries/$cc.tsv')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(encodePlaygroundFile(t, rows, meta: PoiPackMeta('country-$cc', 2026122008, 'test')));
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
      ], t);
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
      seedCountry('BB', const [Playground(type: OsmType.node, osmId: 4, lat: 47, lon: 16)], DateTime.utc(2026, 12, 21));
      File('$cache/countries/BB.tsv').writeAsStringSync(File('$cache/countries/BB.tsv')
          .readAsStringSync()
          .replaceFirst('version=2026122008', 'version=2026122110'));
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
    });
  });
}
