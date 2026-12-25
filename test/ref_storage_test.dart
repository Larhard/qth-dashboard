// RefStorage (dart:io) with real files: installing POI packs (plain + gzip,
// atomic swap, a bad file leaves the old one and no .part), merging bundled +
// packs into one table, and the streaming "playgrounds near" scan (T2-3).
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/services/ref_storage_io.dart';

const _warsaw = Playground(type: OsmType.node, osmId: 1, lat: 52.2, lon: 21.0);
const _warsawPriv =
    Playground(type: OsmType.node, osmId: 2, lat: 52.2009, lon: 21.0, flags: PlaygroundFlags(restricted: true));
const _ny = Playground(type: OsmType.way, osmId: 3, lat: 40.7, lon: -74.0);
const _ny2 = Playground(type: OsmType.way, osmId: 4, name: 'Central', lat: 40.7005, lon: -74.0);

/// Asset reads by [_asset] (only the UI isolate can read bundled assets).
var _assetReads = 0;

BundledAsset _asset(Uint8List bytes, {String stamp = 'v1'}) => (
      id: 'playground',
      stamp: stamp,
      bytes: () async {
        _assetReads++;
        return bytes;
      },
    );

String _text(List<Playground> rows, {String category = 'playground', PoiPackMeta? meta}) {
  final t = encodePlaygroundFile(DateTime.utc(2026, 12, 20), rows, meta: meta);
  return category == 'playground' ? t : t.replaceFirst('\tplayground\t', '\t$category\t');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late RefStorage storage;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('qth_ref_storage');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    storage = (await RefStorage.open())!;
  });

  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  File src(String name, List<int> bytes) => File('${tmp.path}/$name')..writeAsBytesSync(bytes);
  List<FileSystemEntity> packDir() => Directory('${tmp.path}/refs/packs').listSync();

  test('installs a gzip pack: decompressed, validated, version read; no .part left', () async {
    final gz = gzip.encode(utf8.encode(_text([_ny, _ny2], meta: const PoiPackMeta('playground-na', 7, 'na'))));
    final (h, version) = await storage.installPack('playground', 'playground-na', src('na.tsv.gz', gz).path);
    expect(h.categoryId, 'playground');
    expect(h.count, 2);
    expect(version, 7);
    expect(await storage.packBytes('playground-na'), greaterThan(gz.length ~/ 2));
    expect([for (final f in packDir()) f.uri.pathSegments.last], ['playground-na.tsv']);
    final (t, restricted) = await storage.loadMerged(null, ['playground-na'], playground: true);
    expect(t.length, 2);
    expect(restricted, isEmpty);
  });

  test('a plain pack replaces the old file atomically on update', () async {
    await storage.installPack('playground', 'p', src('a.tsv', utf8.encode(_text([_ny]))).path);
    await storage.installPack('playground', 'p', src('b.tsv', utf8.encode(_text([_ny, _ny2]))).path);
    final (t, _) = await storage.loadMerged(null, ['p']);
    expect(t.length, 2);
    expect(packDir(), hasLength(1));
  });

  test('a file of another category (or not a pack) is refused; the installed file stays, no .part', () async {
    await storage.installPack('playground', 'p', src('ok.tsv', utf8.encode(_text([_ny]))).path);
    final before = File('${tmp.path}/refs/packs/p.tsv').readAsBytesSync();
    await expectLater(storage.installPack('playground', 'p', src('sota.tsv', utf8.encode(_text([_ny2], category: 'sota'))).path),
        throwsA(isA<FormatException>()));
    await expectLater(storage.installPack('playground', 'p', src('junk.tsv', utf8.encode('hello\nworld\n')).path),
        throwsA(isA<FormatException>()));
    await expectLater(storage.installPack('playground', 'p', src('bad.gz', [0x1F, 0x8B, 1, 2, 3]).path), throwsA(anything));
    expect(File('${tmp.path}/refs/packs/p.tsv').readAsBytesSync(), before, reason: 'old file kept');
    expect([for (final f in packDir()) f.uri.pathSegments.last], ['p.tsv'], reason: 'no .part left behind');
  });

  test('loadMerged: bundled + packs in one table (first header kept), missing packs skipped, restricted rows', () async {
    final bundled = Uint8List.fromList(utf8.encode(_text([_warsaw, _warsawPriv])));
    // A pack without a trailing newline still merges cleanly.
    final na = _text([_ny, _ny2]);
    await storage.installPack('playground', 'na', src('na.tsv', utf8.encode(na.substring(0, na.length - 1))).path);
    final (t, restricted) = await storage.loadMerged(_asset(bundled), ['na', 'missing'], playground: true);
    expect(t.length, 4);
    expect(t.header?.count, 2, reason: 'the first file\'s header is the table\'s');
    expect([for (var i = 0; i < t.length; i++) t.row(i).ref], ['n1', 'n2', 'w3', 'w4']);
    expect(restricted, [1]);
    final (only, none) = await storage.loadMerged(_asset(bundled), const []);
    expect(only.length, 2);
    expect(none, isNull, reason: 'restricted rows only for playground loads');
  });

  test('scanPlaygroundsNear from the files = the same hits as the merged table', () async {
    final bundled = Uint8List.fromList(utf8.encode(_text([_warsaw, _warsawPriv])));
    await storage.installPack('playground', 'na', src('na.tsv', utf8.encode(_text([_ny, _ny2]))).path);
    final scan = await storage.scanPlaygroundsNear(_asset(bundled), ['na'], 52.2, 21.0, 500);
    expect([for (final h in scan) (h.row.ref, h.restricted)], [('n1', false), ('n2', true)]);
    expect(scan[1].distM, closeTo(100, 1));
    final ny = await storage.scanPlaygroundsNear(_asset(bundled), ['na'], 40.7, -74.0, 500);
    expect([for (final h in ny) h.row.ref], ['w3', 'w4']);
    expect(ny[1].row.name, 'Central');
    final (t, _) = await storage.loadMerged(_asset(bundled), ['na']);
    final fromTable = playgroundHitsNear(t, 40.7, -74.0, 500);
    expect([for (final h in fromTable) (h.row.ref, h.distM)], [for (final h in ny) (h.row.ref, h.distM)]);
  });

  group('extracted copies (audit A1/A4)', () {
    final many = [
      for (var i = 0; i < 400; i++)
        Playground(
            type: OsmType.node,
            osmId: 100 + i,
            lat: -60 + (i * 37 % 1200) / 10,
            lon: -180 + (i * 53 % 3600) / 10,
            flags: PlaygroundFlags(restricted: i % 7 == 0)),
      _warsaw,
      _warsawPriv,
    ];
    final bytes = Uint8List.fromList(utf8.encode(_text(many)));
    File copy() => File('${tmp.path}/refs/bundled/playground.qcel');

    test('the asset is read once: later loads and near queries use the copy (same table rows)', () async {
      _assetReads = 0;
      final (t1, r1) = await storage.loadMerged(_asset(bytes), const [], playground: true);
      expect(_assetReads, 1);
      expect(copy().existsSync(), isTrue);
      expect(await storage.hasBundledCopy('playground', 'v1'), isTrue);
      expect(await storage.hasBundledCopy('playground', 'v2'), isFalse);
      final (t2, r2) = await storage.loadMerged(_asset(bytes), const [], playground: true);
      final near = await storage.scanPlaygroundsNear(_asset(bytes), const [], 52.2, 21.0, 500);
      expect(_assetReads, 1, reason: 'no asset read once the copy exists');
      expect(t2.length, t1.length);
      expect(t1.length, many.length);
      expect([for (var i = 0; i < t2.length; i++) t2.row(i).ref], [for (var i = 0; i < t1.length; i++) t1.row(i).ref]);
      expect(r2, r1);
      expect(t2.header?.count, many.length, reason: 'header lines kept');
      expect([for (final h in near) h.row.ref], ['n1', 'n2']);
    });

    test('a new stamp (data / app update) or a damaged copy rebuilds it from the asset', () async {
      _assetReads = 0;
      await storage.loadMerged(_asset(bytes), const []);
      await storage.loadMerged(_asset(bytes, stamp: 'v2'), const []);
      expect(_assetReads, 2);
      expect(await storage.hasBundledCopy('playground', 'v2'), isTrue);
      // Truncated copy → rebuilt, same answer.
      final full = copy().readAsBytesSync();
      copy().writeAsBytesSync(full.sublist(0, full.length - 10));
      final near = await storage.scanPlaygroundsNear(_asset(bytes, stamp: 'v2'), const [], 52.2, 21.0, 500);
      expect([for (final h in near) h.row.ref], ['n1', 'n2']);
      expect(_assetReads, 3);
      expect(copy().readAsBytesSync(), full);
      // Garbage → rebuilt.
      copy().writeAsBytesSync(utf8.encode('not a copy'));
      final (t, _) = await storage.loadMerged(_asset(bytes, stamp: 'v2'), const []);
      expect(t.length, many.length);
      expect(_assetReads, 4);
      expect(Directory('${tmp.path}/refs/bundled').listSync().map((f) => f.uri.pathSegments.last), ['playground.qcel'],
          reason: 'no .part files left');
    });

    test('near query over copies = streaming scan of the raw files, for many points and radii', () async {
      await storage.installPack('playground', 'na', src('na.tsv', utf8.encode(_text([_ny, _ny2]))).path);
      final na = File('${tmp.path}/refs/packs/na.tsv').readAsBytesSync();
      final rnd = math.Random(7);
      for (var q = 0; q < 60; q++) {
        final lat = -89.9 + rnd.nextDouble() * 179.8, lon = -180 + rnd.nextDouble() * 360;
        final r = [500.0, 20000.0, 300000.0][q % 3];
        final got = await storage.scanPlaygroundsNear(_asset(bytes), ['na'], lat, lon, r);
        final want = scanPlaygroundsNear([bytes, na], lat, lon, r);
        expect({for (final h in got) (h.row.ref, h.distM, h.restricted)},
            {for (final h in want) (h.row.ref, h.distM, h.restricted)},
            reason: '($lat, $lon) r=$r');
        expect(got.length, want.length);
      }
      expect(File('${tmp.path}/refs/packs/na.qcel').existsSync(), isTrue, reason: 'pack copy built once');
    });

    test('a reinstalled pack gets a fresh copy; removing the pack removes its copy', () async {
      await storage.installPack('playground', 'na', src('a.tsv', utf8.encode(_text([_ny]))).path);
      expect([for (final h in await storage.scanPlaygroundsNear(null, ['na'], 40.7, -74.0, 500)) h.row.ref], ['w3']);
      await Future<void>.delayed(const Duration(milliseconds: 20)); // a new modification time
      await storage.installPack('playground', 'na', src('b.tsv', utf8.encode(_text([_ny, _ny2]))).path);
      expect([for (final h in await storage.scanPlaygroundsNear(null, ['na'], 40.7, -74.0, 500)) h.row.ref],
          ['w3', 'w4']);
      await storage.deletePack('na');
      expect(packDir(), isEmpty);
    });
  });

  group('derived files (parsed tables kept between starts)', () {
    final many = [
      for (var i = 0; i < 300; i++)
        Playground(
            type: OsmType.node,
            osmId: 500 + i,
            lat: -50 + (i * 41 % 1000) / 10,
            lon: -170 + (i * 59 % 3400) / 10,
            flags: PlaygroundFlags(restricted: i % 5 == 0)),
    ];
    final bytes = Uint8List.fromList(utf8.encode(_text(many)));
    File derived(String name) => File('${tmp.path}/refs-derived/$name.qtbl');
    // An update rewrites its file later than the derived file was keyed: its
    // modification time moves on. This host keeps file times to the second
    // (the phone to the nanosecond), so the tests move it on explicitly.
    void later(String path) {
      final f = File(path);
      f.setLastModifiedSync(f.lastModifiedSync().add(const Duration(seconds: 5)));
    }

    List<String> refs(RefTable t) => [for (var i = 0; i < t.length; i++) t.row(i).ref];

    test('a load stores the table; the next one restores the same table and restricted rows', () async {
      final (t1, r1) = await storage.loadMerged(_asset(bytes), const [], playground: true, cacheId: 'playground');
      expect(derived('playground').existsSync(), isTrue);
      final stored = derived('playground').readAsBytesSync();
      final (t2, r2) = await storage.loadMerged(_asset(bytes), const [], playground: true, cacheId: 'playground');
      expect(refs(t2), refs(t1));
      expect(t2.lats, t1.lats);
      expect(t2.lons, t1.lons);
      expect(t2.header?.count, t1.header?.count);
      expect(r2, r1);
      expect(t2.nearestK(10, 10, 5).map((h) => h.index), t1.nearestK(10, 10, 5).map((h) => h.index));
      expect(derived('playground').readAsBytesSync(), stored, reason: 'a restore rewrites nothing');
      // Without a cache id nothing is read or written.
      final before = Directory('${tmp.path}/refs-derived').listSync().map((f) => f.path).toList();
      final (t3, _) = await storage.loadMerged(_asset(bytes), const [], cacheId: null);
      expect(t3.length, many.length);
      expect(Directory('${tmp.path}/refs-derived').listSync().map((f) => f.path).toList(), before);
    });

    test('the index really comes from the derived file (same sources: not parsed again)', () async {
      // Only a restore can give the OLD coordinates for the new bytes: the
      // pack is rewritten with same-length content and its old modification
      // time put back, so the key still matches.
      await storage.installPack('playground', 'na', src('a.tsv', utf8.encode(_text([_ny]))).path);
      final pack = File('${tmp.path}/refs/packs/na.tsv');
      final (t1, _) = await storage.loadMerged(_asset(bytes), ['na'], playground: true, cacheId: 'playground');
      final k = t1.length - 1;
      expect(t1.lats[k], 40.7);
      final mtime = pack.lastModifiedSync();
      const nyMoved = Playground(type: OsmType.way, osmId: 3, lat: 40.8, lon: -74.0);
      final moved = utf8.encode(_text([nyMoved]));
      expect(moved.length, pack.lengthSync());
      pack.writeAsBytesSync(moved);
      pack.setLastModifiedSync(mtime);
      final (t2, _) = await storage.loadMerged(_asset(bytes), ['na'], playground: true, cacheId: 'playground');
      expect(t2.lats[k], 40.7, reason: 'restored from the derived file, not parsed');
      later(pack.path);
      final (t3, _) = await storage.loadMerged(_asset(bytes), ['na'], playground: true, cacheId: 'playground');
      expect(t3.lats[k], 40.8, reason: 'a new modification time: parsed again');
    });

    test('derived files live in the cache directory; open() deletes temp files a killed write left', () async {
      await storage.loadMerged(_asset(bytes), const [], playground: true, cacheId: 'playground');
      expect(derived('playground').existsSync(), isTrue);
      expect(Directory('${tmp.path}/refs/derived').existsSync(), isFalse, reason: 'not with the data (backed up)');
      final leftovers = [
        File('${tmp.path}/refs-derived/playground.qtbl.123.part'),
        File('${tmp.path}/refs/bundled/playground.qcel.456.part'),
        File('${tmp.path}/refs/sota.tsv.part'),
      ];
      for (final f in leftovers) {
        f.parent.createSync(recursive: true);
        f.writeAsBytesSync([1, 2, 3]);
      }
      final keep = File('${tmp.path}/refs-derived/playground.qtbl');
      storage = (await RefStorage.open())!;
      for (final f in leftovers) {
        expect(f.existsSync(), isFalse, reason: f.path);
      }
      expect(keep.existsSync(), isTrue);
    });

    test('a damaged file is ignored and rewritten (same table)', () async {
      final (t1, r1) = await storage.loadMerged(_asset(bytes), const [], playground: true, cacheId: 'playground');
      final good = derived('playground').readAsBytesSync();
      for (final bad in [good.sublist(0, good.length ~/ 2), Uint8List.fromList(utf8.encode('junk')), Uint8List(0)]) {
        derived('playground').writeAsBytesSync(bad);
        final (t, r) = await storage.loadMerged(_asset(bytes), const [], playground: true, cacheId: 'playground');
        expect(refs(t), refs(t1));
        expect(r, r1);
        expect(derived('playground').readAsBytesSync(), good);
      }
      expect(Directory('${tmp.path}/refs-derived').listSync().map((f) => f.uri.pathSegments.last), ['playground.qtbl'],
          reason: 'no .part files left');
    });

    test('never stale: new data stamp, a pack installed / updated / removed', () async {
      final other = Uint8List.fromList(utf8.encode(_text([_warsaw, _warsawPriv])));
      await storage.loadMerged(_asset(bytes), const [], playground: true, cacheId: 'playground');
      // Same file name, new data (app / data update → new stamp).
      final (t1, r1) =
          await storage.loadMerged(_asset(other, stamp: 'v2'), const [], playground: true, cacheId: 'playground');
      expect(refs(t1), ['n1', 'n2']);
      expect(r1, [1]);
      await storage.installPack('playground', 'na', src('a.tsv', utf8.encode(_text([_ny]))).path);
      final (t2, _) =
          await storage.loadMerged(_asset(other, stamp: 'v2'), ['na'], playground: true, cacheId: 'playground');
      expect(refs(t2), ['n1', 'n2', 'w3']);
      await storage.installPack('playground', 'na', src('b.tsv', utf8.encode(_text([_ny, _ny2]))).path);
      later('${tmp.path}/refs/packs/na.tsv');
      final (t3, _) =
          await storage.loadMerged(_asset(other, stamp: 'v2'), ['na'], playground: true, cacheId: 'playground');
      expect(refs(t3), ['n1', 'n2', 'w3', 'w4']);
      await storage.deletePack('na');
      final (t4, _) =
          await storage.loadMerged(_asset(other, stamp: 'v2'), ['na'], playground: true, cacheId: 'playground');
      expect(refs(t4), ['n1', 'n2']);
      // Same length, other content: only the key can tell them apart.
      const moved = Playground(type: OsmType.node, osmId: 1, lat: 52.3, lon: 21.0);
      final same = Uint8List.fromList(utf8.encode(_text([moved, _warsawPriv])));
      expect(same.length, other.length);
      final (t5, _) =
          await storage.loadMerged(_asset(same, stamp: 'v3'), const [], playground: true, cacheId: 'playground');
      expect(t5.lats[0], 52.3, reason: 'new stamp, same length: parsed again');
      const nyMoved = Playground(type: OsmType.way, osmId: 3, lat: 40.8, lon: -74.0);
      await storage.installPack('playground', 'na', src('c.tsv', utf8.encode(_text([_ny]))).path);
      final (t6, _) =
          await storage.loadMerged(_asset(same, stamp: 'v3'), ['na'], playground: true, cacheId: 'playground');
      expect(t6.lats[2], 40.7);
      await storage.installPack('playground', 'na', src('d.tsv', utf8.encode(_text([nyMoved]))).path);
      later('${tmp.path}/refs/packs/na.tsv');
      final (t7, _) =
          await storage.loadMerged(_asset(same, stamp: 'v3'), ['na'], playground: true, cacheId: 'playground');
      expect(t7.lats[2], 40.8, reason: 'updated pack of the same length: parsed again');
    });

    test('downloaded lists: restored while unchanged, re-parsed after an update, removed with the list', () async {
      final sota = '#qth-ref\tsota\t2026-12-20\t2\nSP/BZ-001\tTarnica\t49.07\t22.72\t10\n'
          'SP/BZ-002\tHalicz\t49.06\t22.76\t10\n';
      await storage.write('sota', sota);
      final t1 = await storage.load('sota');
      expect(t1.length, 2);
      expect(derived('dl-sota').existsSync(), isTrue);
      final t2 = await storage.load('sota');
      expect(refs(t2), refs(t1));
      final three = '${sota}SP/BZ-003\tRozsypaniec\t49.06\t22.75\t8\n';
      await storage.write('sota', three);
      later('${tmp.path}/refs/sota.tsv');
      final t3 = await storage.load('sota');
      expect(t3.length, 3, reason: 'an updated download is parsed again, not restored');
      await storage.write('sota', three.replaceFirst('49.07', '49.08'));
      later('${tmp.path}/refs/sota.tsv');
      later('${tmp.path}/refs/sota.tsv'); // past the previous update's moved time
      final t4 = await storage.load('sota');
      expect(t4.lats[0], 49.08, reason: 'same length, new content: parsed again');
      // The bundled list's derived file is dropped once the download is used.
      derived('sota').writeAsBytesSync([1]);
      await storage.load('sota');
      expect(derived('sota').existsSync(), isFalse);
      await storage.delete('sota');
      expect(derived('dl-sota').existsSync(), isFalse);
    });
  });
}
