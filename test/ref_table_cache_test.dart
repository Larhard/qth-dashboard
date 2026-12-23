import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/services/ref_table_cache.dart';
import 'package:qth_dashboard/services/reference_service.dart';
import 'package:qth_dashboard/services/web_table_cache.dart';

/// In-memory [RefTableCache] with the same key and stale-entry rules as the
/// browser one (content hash from package:crypto instead of SubtleCrypto).
class _FakeCache implements RefTableCache {
  final store = <String, Uint8List>{};
  int reads = 0, writes = 0;

  @override
  Future<String?> keyFor(String id, Uint8List source) async =>
      refTableCacheKey(id, await contentHashHex(source, (b) async => Uint8List.fromList(crypto.sha256.convert(b).bytes)));

  @override
  Future<Uint8List?> read(String key) async {
    reads++;
    return store[key];
  }

  @override
  Future<void> write(String id, String key, List<Uint8List> parts) async {
    writes++;
    final b = BytesBuilder();
    for (final p in parts) {
      b.add(p);
    }
    store
      ..removeWhere((k, _) => k != key && isRefTableCacheKeyOf(k, id))
      ..[key] = b.takeBytes();
  }
}

void main() {
  group('cache key', () {
    final sha = 'AB' * 32;

    test('id + lower-case content hash + binary format version', () {
      expect(refTableCacheKey('sota', sha), 'sota-${'ab' * 32}-f${RefTable.binaryFormatVersion}');
      expect(refTableCacheKey('sota', sha, format: 7), endsWith('-f7'));
      expect(refTableCacheKey('sota', sha), isNot(refTableCacheKey('sota', 'ac' * 32)));
    });

    test('a key belongs to its category only', () {
      final k = refTableCacheKey('playground', 'ab' * 32);
      expect(isRefTableCacheKeyOf(k, 'playground'), isTrue);
      expect(isRefTableCacheKeyOf(k, 'play'), isFalse);
      expect(isRefTableCacheKeyOf(refTableCacheKey('playground-x', 'ab' * 32), 'playground'), isFalse);
      expect(isRefTableCacheKeyOf(refTableCacheKey('sota', 'ab' * 32, format: 0), 'sota'), isTrue);
      expect(isRefTableCacheKeyOf('sota.tsv', 'sota'), isFalse);
      expect(isRefTableCacheKeyOf('sota-${'ab' * 31}-f1', 'sota'), isFalse);
    });

    test('hexOf', () {
      expect(hexOf(Uint8List.fromList([0, 1, 0x7f, 0xab, 0xff])), '00017fabff');
      final d = crypto.sha256.convert([1, 2, 3]);
      expect(hexOf(Uint8List.fromList(d.bytes)), d.toString());
    });

    test('no table cache off the web', () {
      expect(WebTableCache.open(), isNull);
    });
  });

  group('ReferenceService web path with a table cache', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    final tmp = Directory.systemTemp.createTempSync('qth_table_cache_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    final rs = ReferenceService.instance;
    final fake = _FakeCache();
    const c = PoiCategory.gia;
    final bundled = File('assets/refs/${c.id}.tsv');
    final skip = bundled.existsSync() ? false : 'no bundled reference data';

    setUpAll(() async {
      await GetStorage.init();
      await rs.init();
      rs.debugUseTableCache(fake, writeDelay: Duration.zero);
    });
    tearDownAll(() => rs.debugUseTableCache(null));

    Future<RefTable> reload() async {
      rs.unload(c);
      return (await rs.load(c))!;
    }

    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

    test('miss → parse, then the binary is written (after the load)', () async {
      final hits = rs.tableCacheHits;
      final t = await reload();
      expect(rs.tableCacheHits, hits);
      expect(fake.writes, 0, reason: 'the write is not part of the load');
      await settle();
      expect(fake.writes, 1);
      final key = (await fake.keyFor(c.id, bundled.readAsBytesSync()))!;
      expect(fake.store.keys, [key]);
      expect(t.length, RefTable.fromBytes(bundled.readAsBytesSync()).length);
    }, skip: skip);

    test('hit → restored without parsing, same table', () async {
      final hits = rs.tableCacheHits, writes = fake.writes;
      final t = await reload();
      expect(rs.tableCacheHits, hits + 1);
      await settle();
      expect(fake.writes, writes, reason: 'a hit is not written again');
      final ref = RefTable.fromBytes(bundled.readAsBytesSync());
      expect(t.length, ref.length);
      expect(t.nearestK(50, 20, 5), ref.nearestK(50, 20, 5));
      expect(t.row(3).toTsv(), ref.row(3).toTsv());
    }, skip: skip);

    test('entry of another binary format version → parsed again and replaced', () async {
      final key = fake.store.keys.single;
      final b = Uint8List.fromList(fake.store[key]!);
      b.buffer.asInt32List()[1] = RefTable.binaryFormatVersion + 1;
      fake.store[key] = b;
      final hits = rs.tableCacheHits, writes = fake.writes;
      await reload();
      expect(rs.tableCacheHits, hits);
      await settle();
      expect(fake.writes, writes + 1);
      expect(RefTable.fromBinary(fake.store[key]!, bundled.readAsBytesSync()), isNotNull);
    }, skip: skip);

    test('corrupt entry → parsed again; stale keys of the category dropped, others kept', () async {
      final key = fake.store.keys.single;
      final old = refTableCacheKey(c.id, 'cd' * 32, format: 0);
      final other = refTableCacheKey('sota', 'cd' * 32);
      fake.store
        ..[key] = Uint8List.fromList(List.filled(100, 7))
        ..[old] = Uint8List(8)
        ..[other] = Uint8List(8);
      final t = await reload();
      expect(t.isEmpty, isFalse);
      await settle();
      expect(fake.store.keys.toSet(), {key, other});
    }, skip: skip);
  });

  group('contentHashHex (chunked, so no hash call is a long task on web)', () {
    Future<Uint8List> sha(Uint8List b) async => Uint8List.fromList(crypto.sha256.convert(b).bytes);

    test('up to one chunk: the plain SHA-256 of the file', () async {
      final b = Uint8List.fromList(List.generate(1000, (i) => i * 7));
      expect(await contentHashHex(b, sha, chunk: 1000), crypto.sha256.convert(b).toString());
      expect(await contentHashHex(Uint8List(0), sha, chunk: 16), crypto.sha256.convert(const []).toString());
    });

    test('bigger: one call per chunk, each no larger than the chunk; any change changes the hash', () async {
      final b = Uint8List.fromList(List.generate(10000, (i) => (i * 31) & 255));
      final sizes = <int>[];
      Future<Uint8List> counting(Uint8List x) {
        sizes.add(x.length);
        return sha(x);
      }
      final h = await contentHashHex(b, counting, chunk: 1024);
      expect(h, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(sizes.length, 10 + 1, reason: '10 chunks + the hash of their hashes');
      expect(sizes.take(10).every((n) => n <= 1024), isTrue);
      expect(await contentHashHex(b, sha, chunk: 1024), h, reason: 'deterministic');
      final c = Uint8List.fromList(b)..[9999] ^= 1;
      expect(await contentHashHex(c, sha, chunk: 1024), isNot(h));
      final d = Uint8List.fromList(b)..[0] ^= 1;
      expect(await contentHashHex(d, sha, chunk: 1024), isNot(h));
      expect(await contentHashHex(Uint8List.sublistView(b, 0, 9999), sha, chunk: 1024), isNot(h), reason: 'length');
      expect(await contentHashHex(b, sha, chunk: 2048), isNot(h), reason: 'chunk size is part of it');
      expect(h, isNot(crypto.sha256.convert(b).toString()));
    });
  });
}
