// S14: the bundled playground table is the WORLD pack — every country of
// every regional pack, merged from the per-country cache. Runs the real tool
// on a bare Dart VM against a temp cache (no network: --cache-only).
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/refdata/playground_packs.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';

import '../tool/fetch_playgrounds.dart' show mergeSortedRows;

void main() {
  test('heap merge of many sorted files = naive merge (order, first file wins on duplicates)', () {
    final rnd = Random(14);
    final files = <Uint8List>[];
    final firstRow = <(int, int), String>{}; // (type, id) → row text of the first file that has it
    for (var f = 0; f < 300; f++) {
      final ids = <(OsmType, int)>{
        for (var k = rnd.nextInt(30); k > 0; k--) (OsmType.values[rnd.nextInt(3)], 1 + rnd.nextInt(2000)),
      };
      final rows = [
        for (final (t, id) in ids) Playground(type: t, osmId: id, lat: f / 10, lon: -f / 10, name: 'f$f'),
      ]..sort((a, b) => a.type.index != b.type.index ? a.type.index - b.type.index : a.osmId - b.osmId);
      final text = encodePlaygroundFile(DateTime.utc(2026, 12, 20), rows);
      files.add(Uint8List.fromList(utf8.encode(text)));
      for (final line in text.split('\n').skip(1).where((l) => l.isNotEmpty)) {
        final r = rows.firstWhere((p) => line.startsWith('${p.ref}\t'));
        firstRow.putIfAbsent((r.type.index, r.osmId), () => line);
      }
    }
    final keys = firstRow.keys.toList()..sort((a, b) => a.$1 != b.$1 ? a.$1 - b.$1 : a.$2 - b.$2);
    final m = mergeSortedRows(files);
    expect(m.count, keys.length);
    expect(utf8.decode(m.body), keys.map((k) => '${firstRow[k]}\n').join());
  });

  group('fetch_playgrounds --cache-only (no network)', () {
    late Directory tmp;
    late String cache;
    final tool = File('tool/fetch_playgrounds.dart').absolute.path;

    void seed(String cc, List<Playground> rows, {int ageDays = 400}) {
      final f = File('$cache/countries/$cc.tsv.gz')..parent.createSync(recursive: true);
      f.writeAsBytesSync(gzip.encode(utf8.encode(encodePlaygroundFile(DateTime.utc(2026, 12, 20), rows,
          meta: PoiPackMeta('country-$cc', 2026122008, 'test')))));
      // Older than any --max-age-days: --cache-only still uses it (and never fetches).
      f.setLastModifiedSync(DateTime.now().subtract(Duration(days: ageDays)));
    }

    Future<ProcessResult> run(List<String> args) => Process.run(
        'dart',
        [
          tool,
          '--cache', cache,
          '--out-dir', '${tmp.path}/out',
          '--cache-only',
          // Unreachable endpoints: any network attempt would fail the run.
          '--endpoint', 'http://127.0.0.1:9/api/interpreter',
          '--mirror', 'http://127.0.0.1:9/',
          '--osmium', 'local',
          ...args,
        ],
        workingDirectory: tmp.path, // --assets writes assets/refs/ under the temp dir, never the repo's
        runInShell: true);

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('pgworld');
      cache = '${tmp.path}/cache';
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('world pack: every country from the cache → assets/refs/playground.tsv + manifest (playground-world); '
        'deterministic re-run', () async {
      final countries = worldPlaygroundPack.countries;
      for (var i = 0; i < countries.length; i++) {
        seed(countries[i], [
          Playground(type: OsmType.node, osmId: 1000 + i, lat: -40 + i * 0.3, lon: -170 + i * 1.3),
          // A border duplicate in every country file (one object, many extracts).
          const Playground(type: OsmType.way, osmId: 7, lat: 50, lon: 19, flags: PlaygroundFlags(restricted: true)),
        ]);
      }
      final r1 = await run(['--pack', 'world']);
      expect(r1.exitCode, 0, reason: '${r1.stdout}\n${r1.stderr}');
      final asset = File('${tmp.path}/assets/refs/playground.tsv');
      final bytes = asset.readAsBytesSync();
      final h = refFileHeaderOf(bytes)!;
      expect(h.categoryId, 'playground');
      expect(h.count, countries.length + 1, reason: 'one row per country + the shared one, once');
      final meta = PoiPackMeta.of(bytes)!;
      expect(meta.id, 'playground-world');
      expect(meta.coverage, 'world');
      final m = jsonDecode(File('${tmp.path}/assets/refs/manifest.json').readAsStringSync()) as Map;
      final e = (m['categories'] as Map)['playground'] as Map;
      expect(e['pack'], 'playground-world');
      expect(e['count'], h.count);
      expect(e['version'], meta.version);
      expect(e['bytes'], bytes.length);
      final gz = File('${tmp.path}/out/playground-world.tsv.gz').readAsBytesSync();
      expect(gzip.decode(gz), bytes, reason: 'the published world pack = the bundled table');
      final pkg = jsonDecode(File('${tmp.path}/out/playground-world.package.json').readAsStringSync()) as Map;
      expect(pkg['id'], 'playground-world');
      // Deterministic: a re-run from the same cache gives the same bytes.
      final r2 = await run(['--pack', 'world']);
      expect(r2.exitCode, 0, reason: '${r2.stderr}');
      expect(asset.readAsBytesSync(), bytes);
      expect(File('${tmp.path}/out/playground-world.tsv.gz').readAsBytesSync(), gz);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a country missing from the cache fails the pack (no fetch); --cache-only with --refresh is bad usage',
        () async {
      seed('AA', const [Playground(type: OsmType.node, osmId: 1, lat: 1, lon: 1)]);
      final ok = await run(['--countries', 'AA', '--id', 'test', '--no-assets']);
      expect(ok.exitCode, 0, reason: '${ok.stdout}\n${ok.stderr}');
      final missing = await run(['--countries', 'AA,BB', '--id', 'test', '--no-assets']);
      expect(missing.exitCode, 2, reason: '${missing.stdout}\n${missing.stderr}');
      expect('${missing.stderr}', contains('BB is not in the cache'));
      final bad = await run(['--countries', 'AA', '--id', 'test', '--refresh']);
      expect(bad.exitCode, 2);
    }, timeout: const Timeout(Duration(minutes: 3)));
  });
}
