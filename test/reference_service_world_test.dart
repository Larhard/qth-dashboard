// S14: the bundled playground table is the whole world ("playground-world").
// Packs a world table makes redundant — regional packs, e.g. a
// "playground-europe" installed by app versions that bundled only Europe —
// are deleted at start-up and never merged (no duplicate rows). Independent
// of the generated assets: the manifest is served by a mock asset handler.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/services/ref_storage.dart';
import 'package:qth_dashboard/services/reference_service.dart';

class _FakeStorage implements RefStorage {
  final deleted = <String>[];
  final mergedWith = <List<String>>[];

  @override
  Future<bool> hasBundledCopy(String id, String stamp) async => false;

  @override
  Future<(RefTable, Int32List?)> loadMerged(BundledAsset? bundled, List<String> packIds,
      {bool playground = false, String? cacheId}) async {
    if (packIds.isNotEmpty) mergedWith.add(packIds); // bundled-only loads come here too
    final bytes = bundled == null ? null : await bundled.bytes();
    return (RefTable.fromBytes(concatRefFiles([if (bytes != null) bytes])), null);
  }

  @override
  Future<List<PlaygroundNearHit>> scanPlaygroundsNear(
          BundledAsset? bundled, List<String> packIds, double lat, double lon, double radiusM) async =>
      const [];
  @override
  Future<void> deletePack(String packId) async => deleted.add(packId);
  @override
  Future<int> packBytes(String packId) async => 1;
  @override
  Future<(RefFileHeader, int)> installPack(String categoryId, String packId, String sourcePath) =>
      throw UnimplementedError();
  @override
  Future<RefTable> load(String id) => throw UnimplementedError();
  @override
  Future<void> write(String id, String text) => throw UnimplementedError();
  @override
  Future<void> delete(String id) async {}
}

const _key = 'poipacks_playground';
const _play = PoiCategory.playground;
const _worldVersion = 2026122012;

Map<String, Object?> _record(String id, {int day = 1, int version = 0}) => InstalledPoiPack(
        id: id, categoryId: 'playground', date: DateTime.utc(2026, 12, day), count: 1, bytes: 1, version: version)
    .toJson();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_refs_world');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  // A bundled world table of two playgrounds (one in Europe, one in the US).
  final worldTsv = encodePlaygroundFile(
      DateTime.utc(2026, 12, 20),
      const [
        Playground(type: OsmType.node, osmId: 1, lat: 52.2, lon: 21.0),
        Playground(type: OsmType.node, osmId: 2, lat: 40.7, lon: -74.0),
      ],
      meta: const PoiPackMeta('playground-world', _worldVersion, 'world'));
  final manifest = jsonEncode({
    'categories': {
      'playground': {'date': '2026-12-20', 'count': 2, 'bytes': worldTsv.length, 'pack': 'playground-world', 'version': _worldVersion},
    },
  });
  messenger.setMockMessageHandler('flutter/assets', (msg) async {
    final key = utf8.decode(msg!.buffer.asUint8List(msg.offsetInBytes, msg.lengthInBytes));
    final body = switch (key) {
      'assets/refs/manifest.json' => manifest,
      'assets/refs/playground.tsv' => worldTsv,
      _ => null,
    };
    return body == null ? null : ByteData.sublistView(Uint8List.fromList(utf8.encode(body)));
  });

  final rs = ReferenceService.instance;
  final fake = _FakeStorage();

  setUpAll(() async {
    await GetStorage.init();
    await GetStorage().erase();
    rs.debugUseStorage(fake);
  });

  setUp(() async {
    rs.retainOnly(const {});
    fake.deleted.clear();
    fake.mergedWith.clear();
  });

  tearDownAll(() {
    messenger.setMockMessageHandler('flutter/assets', null);
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('the bundled pack id comes from the manifest: playground-world', () async {
    await GetStorage().write(_key, const []);
    await rs.init();
    final bp = rs.bundledPack(_play)!;
    expect(bp.packId, 'playground-world');
    expect(bp.stamp.version, _worldVersion);
  });

  test('migration: an installed playground-europe (and other regional packs) are deleted at start-up', () async {
    await GetStorage().write(_key, [
      _record('playground-europe', day: 25, version: 2026122512), // newer than the world, still redundant
      _record('playground-north-america'),
    ]);
    expect(rs.packSources(_play).stale.map((p) => p.id), ['playground-europe', 'playground-north-america']);
    await rs.init();
    expect(fake.deleted, ['playground-europe', 'playground-north-america']);
    expect(rs.installedPacks(_play), isEmpty);
    // The table is the bundled world alone: no merge with any pack.
    final t = await rs.load(_play);
    expect(t!.length, 2);
    expect(fake.mergedWith, isEmpty);
    expect(rs.info(_play)!.count, 2, reason: 'no double counting of regional rows');
  });

  test('a newer installed playground-world replaces the bundled table; a regional pack beside it is dropped', () async {
    await GetStorage().write(_key, [
      _record('playground-world', day: 28, version: _worldVersion + 100),
      _record('playground-oceania'),
    ]);
    await rs.init();
    expect(fake.deleted, ['playground-oceania']);
    final s = rs.packSources(_play);
    expect(s.useBundled, isFalse);
    expect([for (final p in s.packs) p.id], ['playground-world']);
    await rs.load(_play);
    expect(fake.mergedWith, [
      ['playground-world'],
    ]);
  });

  test('an installed playground-world that is not newer is deleted (the app update shipped newer data)', () async {
    await GetStorage().write(_key, [_record('playground-world', day: 1, version: _worldVersion - 1)]);
    await rs.init();
    expect(fake.deleted, ['playground-world']);
    expect(rs.packSources(_play).useBundled, isTrue);
  });
}
