// RefStorage (dart:io) with real files: installing POI packs (plain + gzip,
// atomic swap, a bad file leaves the old one and no .part), merging bundled +
// packs into one table, and the streaming "playgrounds near" scan (T2-3).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';
import 'package:qth_dashboard/services/ref_storage_io.dart';

const _warsaw = Playground(type: OsmType.node, osmId: 1, lat: 52.2, lon: 21.0);
const _warsawPriv =
    Playground(type: OsmType.node, osmId: 2, lat: 52.2009, lon: 21.0, flags: PlaygroundFlags(restricted: true));
const _ny = Playground(type: OsmType.way, osmId: 3, lat: 40.7, lon: -74.0);
const _ny2 = Playground(type: OsmType.way, osmId: 4, name: 'Central', lat: 40.7005, lon: -74.0);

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
    final (t, restricted) = await storage.loadMerged(bundled, ['na', 'missing'], playground: true);
    expect(t.length, 4);
    expect(t.header?.count, 2, reason: 'the first file\'s header is the table\'s');
    expect([for (var i = 0; i < t.length; i++) t.row(i).ref], ['n1', 'n2', 'w3', 'w4']);
    expect(restricted, [1]);
    final (only, none) = await storage.loadMerged(bundled, const []);
    expect(only.length, 2);
    expect(none, isNull, reason: 'restricted rows only for playground loads');
  });

  test('scanPlaygroundsNear from the files = the same hits as the merged table', () async {
    final bundled = Uint8List.fromList(utf8.encode(_text([_warsaw, _warsawPriv])));
    await storage.installPack('playground', 'na', src('na.tsv', utf8.encode(_text([_ny, _ny2]))).path);
    final scan = await storage.scanPlaygroundsNear(bundled, ['na'], 52.2, 21.0, 500);
    expect([for (final h in scan) (h.row.ref, h.restricted)], [('n1', false), ('n2', true)]);
    expect(scan[1].distM, closeTo(100, 1));
    final ny = await storage.scanPlaygroundsNear(bundled, ['na'], 40.7, -74.0, 500);
    expect([for (final h in ny) h.row.ref], ['w3', 'w4']);
    expect(ny[1].row.name, 'Central');
    final (t, _) = await storage.loadMerged(bundled, ['na']);
    final fromTable = playgroundHitsNear(t, 40.7, -74.0, 500);
    expect([for (final h in fromTable) (h.row.ref, h.distM)], [for (final h in ny) (h.row.ref, h.distM)]);
  });
}
