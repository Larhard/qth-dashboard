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

    Future<ProcessResult> run([List<String> extra = const [], Map<String, String>? env]) => Process.run('dart', [
          'tool/fetch_playgrounds.dart',
          '--countries', 'AA,BB',
          '--id', 'test',
          '--name', 'Test',
          '--cache', cache,
          '--out-dir', out,
          '--publish-dir', pub,
          '--no-assets',
          ...extra,
        ], runInShell: true, environment: env);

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
        'x-future': {'kept': 'verbatim'}, // unknown keys survive the merge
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
      expect(jsonDecode(File('$pub/catalog.json').readAsStringSync())['x-future'], {'kept': 'verbatim'});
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
      // Three tool processes (each compiles the script): like its neighbours,
      // the default 30 s is too short on a loaded machine.
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('free-space probe (QTH_FAKE_FREE_BYTES): short → exit 2, catalogue untouched; unknown → proceeds', () async {
      final before = File('$pub/catalog.json').readAsBytesSync();
      final r = await run([], {'QTH_FAKE_FREE_BYTES': '1'});
      expect(r.exitCode, 2, reason: '${r.stdout}\n${r.stderr}');
      expect('${r.stderr}', contains('nothing published'));
      expect(File('$pub/catalog.json').readAsBytesSync(), before);
      expect(Directory('$pub/v').existsSync(), isFalse);
      final ok = await run([], {'QTH_FAKE_FREE_BYTES': 'unknown'});
      expect(ok.exitCode, 0, reason: '${ok.stdout}\n${ok.stderr}');
      expect(MapCatalog.parse(File('$pub/catalog.json').readAsStringSync()).poiPack('playground-test'), isNotNull);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('changed rows with the same data time → version bumped, published file never overwritten', () async {
      expect((await run()).exitCode, 0);
      final first = File('$pub/v/2026-12-20/playground-test-2026122008.tsv.gz').readAsBytesSync();
      // Same source time / version stamp, different rows (e.g. a country re-fetched from the same snapshot).
      seedCountry('BB', const [Playground(type: OsmType.node, osmId: 4, lat: 47, lon: 16)], DateTime.utc(2026, 12, 20));
      final r = await run();
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
      final p = MapCatalog.parse(File('$pub/catalog.json').readAsStringSync()).poiPack('playground-test')!;
      expect(p.version, 2026122009);
      expect(p.parts.single.url, 'v/2026-12-20/playground-test-2026122009.tsv.gz');
      expect(File('$pub/v/2026-12-20/playground-test-2026122008.tsv.gz').readAsBytesSync(), first);
      // Out-dir lost: the published file is the "previous" → unchanged, catalogue byte-identical.
      final catText = File('$pub/catalog.json').readAsStringSync();
      Directory(out).deleteSync(recursive: true);
      final again = await run();
      expect(again.exitCode, 0, reason: '${again.stdout}\n${again.stderr}');
      expect(File('$pub/catalog.json').readAsStringSync(), catText);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a published versioned file with other bytes is never overwritten (exit 2)', () async {
      final f = File('$pub/v/2026-12-20/playground-test-2026122008.tsv.gz')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('someone else\'s bytes');
      final before = File('$pub/catalog.json').readAsBytesSync();
      final r = await run();
      expect(r.exitCode, 2, reason: '${r.stdout}\n${r.stderr}');
      expect('${r.stderr}', contains('refusing to overwrite'));
      expect(f.readAsStringSync(), 'someone else\'s bytes');
      expect(File('$pub/catalog.json').readAsBytesSync(), before);
    }, timeout: const Timeout(Duration(minutes: 3)));

    group('fake Overpass (local HTTP server)', () {
      late HttpServer server;
      late Map<String, String> answers; // ISO code → CSV body

      setUp(() async {
        answers = {};
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          if (req.uri.path.endsWith('/timestamp')) {
            req.response.write('2026-12-20T08:00:00Z\n');
          } else {
            final query = Uri.decodeQueryComponent((await utf8.decoder.bind(req).join()).replaceFirst('data=', ''));
            final cc = RegExp(r'"ISO3166-1"="(\w+)"').firstMatch(query)![1]!;
            req.response.write(answers[cc] ?? '');
          }
          await req.response.close();
        });
      });
      tearDown(() => server.close(force: true));

      Future<ProcessResult> fetch([List<String> extra = const []]) => run([
            '--source', 'overpass', '--refresh', '--pause-s', '0',
            '--endpoint', 'http://127.0.0.1:${server.port}/api/interpreter',
            ...extra,
          ]);
      String row(String t, int id, double lat, double lon) => '$t\t$id\t$lat\t$lon\t\t\t\t\t\t\t';
      String footer(int n) => 'count\t0\t\t\t\t\t\t\t\t\t$n';
      final bbOk = [row('node', 9, 50.2, 19.2), row('node', 3, 48, 17), footer(2)].join('\n');

      test('complete answers are accepted', () async {
        answers['AA'] = [row('way', 5, 50.1, 19.1), row('node', 9, 50.2, 19.2), row('node', 7, 50.3, 19.3), footer(3)]
            .join('\n');
        answers['BB'] = bbOk;
        final r = await fetch();
        expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
        expect(MapCatalog.parse(File('$pub/catalog.json').readAsStringSync()).poiPack('playground-test')!.count, 4);
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('empty, shrunk or truncated answers fail; previous cache kept; --allow-shrink accepts', () async {
        final aaCache = File('$cache/countries/AA.tsv'); // seeded as the legacy form
        final aaBefore = aaCache.readAsBytesSync();
        final catBefore = File('$pub/catalog.json').readAsBytesSync();
        answers['BB'] = bbOk;
        for (final body in [
          footer(0), // empty
          [row('node', 9, 50.2, 19.2), row('node', 1, 50, 19)].join('\n'), // no footer: truncated
          [row('node', 9, 50.2, 19.2), footer(5)].join('\n'), // footer disagrees
        ]) {
          answers['AA'] = body;
          final r = await fetch();
          expect(r.exitCode, 2, reason: 'AA=$body\n${r.stdout}\n${r.stderr}'); // the only pack failed
          expect('${r.stderr}', contains('AA'));
          expect(aaCache.readAsBytesSync(), aaBefore);
          expect(File('$cache/countries/AA.tsv.gz').existsSync(), isFalse);
          expect(File('$pub/catalog.json').readAsBytesSync(), catBefore);
        }
        // > 50 % drop vs the cached count (2 → 0 is "empty"; seed 3, answer 1).
        seedCountry('AA', const [
          Playground(type: OsmType.node, osmId: 1, lat: 50, lon: 19),
          Playground(type: OsmType.node, osmId: 2, lat: 50, lon: 19),
          Playground(type: OsmType.node, osmId: 8, lat: 50, lon: 19),
        ], DateTime.utc(2026, 12, 20));
        final gzBefore = File('$cache/countries/AA.tsv.gz').readAsBytesSync();
        answers['AA'] = [row('node', 1, 50, 19), footer(1)].join('\n');
        final shrunk = await fetch();
        expect(shrunk.exitCode, 2, reason: '${shrunk.stdout}\n${shrunk.stderr}');
        expect('${shrunk.stderr}', contains('> 50% drop'));
        expect(File('$cache/countries/AA.tsv.gz').readAsBytesSync(), gzBefore);

        final allowed = await fetch(['--allow-shrink']);
        expect(allowed.exitCode, 0, reason: '${allowed.stdout}\n${allowed.stderr}');
        expect(MapCatalog.parse(File('$pub/catalog.json').readAsStringSync()).poiPack('playground-test')!.count, 3);
      }, timeout: const Timeout(Duration(minutes: 5)));
    });
  });
}
