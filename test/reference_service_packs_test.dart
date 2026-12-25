// ReferenceService with POI packs over a fake RefStorage and the REAL bundled
// playground table: pack load failure falls back to bundled-only (T2-13),
// install / remove during an in-flight load (C2-3), stale bundled-pack copies
// cleaned at start-up (C2-2), and "Playgrounds within X m" without loading the
// table (P2-1 / C2-4).
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart' as pg show scanPlaygroundsNear;
import 'package:qth_dashboard/refdata/poi_pack.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/poi_service.dart';
import 'package:qth_dashboard/services/ref_storage.dart';
import 'package:qth_dashboard/services/reference_service.dart';
import 'package:qth_dashboard/widgets/playground_widgets.dart';

class _FakeStorage implements RefStorage {
  Future<(RefTable, Int32List?)> Function(Uint8List? bundled, List<String> ids)? merged;
  final deleted = <String>[];
  int scans = 0;

  @override
  Future<bool> hasBundledCopy(String id, String stamp) async => false;

  /// Bundled-only loads (no packs) build the table here, like the real
  /// storage does from its extracted copy.
  @override
  Future<(RefTable, Int32List?)> loadMerged(BundledAsset? bundled, List<String> packIds,
      {bool playground = false, String? cacheId}) async {
    final bytes = bundled == null ? null : await bundled.bytes();
    if (packIds.isEmpty && bytes != null) {
      // In a background isolate, as the real storage does (timing matters
      // for the in-flight tests).
      if (!playground) return (await compute(RefTable.fromBytes, bytes), null);
      final d = await compute(playgroundTableFromBytes, bytes);
      return (d.table, d.restricted);
    }
    return merged!(bytes, packIds);
  }

  @override
  Future<List<PlaygroundNearHit>> scanPlaygroundsNear(
      BundledAsset? bundled, List<String> packIds, double lat, double lon, double radiusM) async {
    scans++;
    final bytes = bundled == null ? null : await bundled.bytes();
    return pg.scanPlaygroundsNear(bytes == null ? const [] : [bytes], lat, lon, radiusM);
  }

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

Map<String, Object?> _record(String id, {int day = 1, int version = 0}) => InstalledPoiPack(
        id: id, categoryId: 'playground', date: DateTime.utc(2026, 12, day), count: 1, bytes: 1, version: version)
    .toJson();

RefTable _tiny() => RefTable.fromTsv(
    encodePlaygroundFile(DateTime.utc(2026, 12, 1), const [Playground(type: OsmType.node, osmId: 9, lat: 1, lon: 1)]));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_refs_packs');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
  final rs = ReferenceService.instance;
  final fake = _FakeStorage();
  final bundled = File('assets/refs/playground.tsv').existsSync();
  final skip = bundled ? false : 'no bundled playground table';

  setUpAll(() async {
    await GetStorage.init();
    await GetStorage().erase();
    rs.debugUseStorage(fake);
    await rs.init();
    PoiService.instance.init();
    // init() warms up the dashboard's category; let that load finish so it
    // can't complete in the middle of a test (C2-3 checks which table wins).
    final cur = PoiService.instance.current;
    if (cur.hasRefTable) await rs.load(cur);
  });

  setUp(() async {
    rs.retainOnly(const {});
    await GetStorage().remove(_key);
    fake.merged = null;
    fake.deleted.clear();
  });

  test('T2-13: a pack that cannot be read falls back to the bundled table alone', () async {
    final europe = rs.info(_play)!.count;
    await GetStorage().write(_key, [_record('playground-na')]);
    fake.merged = (_, __) async => throw const FileSystemException('read error');
    final t = await rs.load(_play).timeout(const Duration(seconds: 60));
    expect(t, isNotNull, reason: 'the bundled table is not hidden by a broken pack');
    expect(t!.length, europe, reason: 'bundled rows only');
    expect(rs.installedPacks(_play).map((p) => p.id), ['playground-na'], reason: 'the pack stays installed');
    expect(restrictedPlaygroundRows(t), isNotEmpty, reason: 'restricted rows came with the table');
  }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

  test('C2-3: a pack removed while a merged load is in flight → the stale result is dropped', () async {
    await GetStorage().write(_key, [_record('playground-na')]);
    final gate = Completer<(RefTable, Int32List?)>();
    fake.merged = (_, ids) => gate.future;
    final loading = rs.load(_play);
    await Future<void>.delayed(Duration.zero);
    await rs.removePack(_play, 'playground-na');
    expect(fake.deleted, ['playground-na']);
    gate.complete((_tiny(), Int32List(0))); // the old merge finishes late
    final t = await loading.timeout(const Duration(seconds: 60));
    expect(t!.length, greaterThan(1), reason: 'reloaded from the current files (bundled), not the stale merge');
    expect(rs.table(_play), same(t));
  }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

  test('C2-2: an installed copy of the bundled pack that is not newer is deleted at start-up', () async {
    final bp = rs.bundledPack(_play)!;
    await GetStorage().write(_key, [
      _record(bp.packId, day: 1, version: bp.stamp.version - 1), // caught up by the app's data
      _record('playground-na'),
    ]);
    // A bundled WORLD table (S14) also makes the regional pack redundant
    // (reference_service_world_test.dart covers that rule in detail).
    final world = isWorldPack(bp.packId);
    expect(rs.packSources(_play).stale.map((p) => p.id), [bp.packId, if (world) 'playground-na']);
    await rs.init();
    expect(fake.deleted, [bp.packId, if (world) 'playground-na']);
    expect(rs.installedPacks(_play).map((p) => p.id), [if (!world) 'playground-na']);
    // A NEWER copy is kept (it replaces the bundled table).
    await GetStorage().write(_key, [_record(bp.packId, day: 28, version: bp.stamp.version + 1)]);
    fake.deleted.clear();
    await rs.init();
    expect(fake.deleted, isEmpty);
    expect(rs.packSources(_play).useBundled, isFalse);
  }, skip: skip);

  test('S13: the dashboard\'s nearest playground follows the shared "Private playgrounds" setting', () async {
    // A newer copy of the bundled pack replaces the bundled table (with any
    // bundled pack id, regional or world) — the fake merge supplies its rows.
    final bp = rs.bundledPack(_play)!;
    await GetStorage().write(_key, [_record(bp.packId, day: 28, version: bp.stamp.version + 1)]);
    // A private playground right here, a public one ~1 km away.
    final t = RefTable.fromTsv(encodePlaygroundFile(DateTime.utc(2026, 12, 1), const [
      Playground(type: OsmType.node, osmId: 1, lat: 10, lon: 10, flags: PlaygroundFlags(restricted: true)),
      Playground(type: OsmType.node, osmId: 2, lat: 10.01, lon: 10),
    ]));
    fake.merged = (_, __) async => (t, restrictedPlaygroundRows(t));
    await rs.load(_play).timeout(const Duration(seconds: 60));
    final act = ActivationService.instance..init();
    addTearDown(() => act.setShowRestricted(false));
    await act.setShowRestricted(false);
    expect(PoiService.instance.nearestIn(_play, 10, 10)!.ref!.ref, 'n2', reason: 'private one hidden');
    await act.setShowRestricted(true);
    expect(PoiService.instance.nearestIn(_play, 10, 10)!.ref!.ref, 'n1', reason: 'private one shown');
  });

  test('S15: the dashboard\'s nearest POI follows the rating filter', () async {
    final bp = rs.bundledPack(_play)!;
    await GetStorage().write(_key, [_record(bp.packId, day: 28, version: bp.stamp.version + 1)]);
    // Three public playgrounds north of (10, 10): n1 here, n2 ~1 km, n3 ~2 km.
    final t = RefTable.fromTsv(encodePlaygroundFile(DateTime.utc(2026, 12, 1), const [
      Playground(type: OsmType.node, osmId: 1, lat: 10, lon: 10),
      Playground(type: OsmType.node, osmId: 2, lat: 10.01, lon: 10),
      Playground(type: OsmType.node, osmId: 3, lat: 10.02, lon: 10),
    ]));
    fake.merged = (_, __) async => (t, restrictedPlaygroundRows(t));
    await rs.load(_play).timeout(const Duration(seconds: 60));
    final act = ActivationService.instance..init();
    addTearDown(() async {
      await act.setRatingFilter(PoiRatingFilter.normal);
      await act.setRating(_play, 'n1', PoiRating.none);
      await act.setRating(_play, 'n3', PoiRating.none);
    });
    await act.setRatingFilter(PoiRatingFilter.normal);
    String? nearest() => PoiService.instance.nearestIn(_play, 10, 10)?.ref!.ref;
    expect(nearest(), 'n1');
    await act.setAvoided(_play, 'N1', true);
    expect(nearest(), 'n2', reason: 'Default hides the avoided one');
    await act.setRatingFilter(PoiRatingFilter.all);
    expect(nearest(), 'n1', reason: 'All shows it again');
    await act.setRatingFilter(PoiRatingFilter.favourites);
    expect(nearest(), isNull, reason: 'Favourites: none yet');
    await act.setFavourite(_play, 'n3', true);
    expect(nearest(), 'n3', reason: 'the nearest favourite, however far');
  });

  group('P2-1: "Playgrounds within X m" never loads the playground table', () {
    test('switched off in Settings → no line, no work', () async {
      await PoiService.instance.setEnabled(_play, false);
      addTearDown(() => PoiService.instance.setEnabled(_play, true));
      final scans = rs.nearScanCount;
      expect(await defaultPlaygroundsNear(52.2297, 21.0122, 500), isNull);
      expect(rs.nearScanCount, scans);
      expect(rs.isLoaded(_play), isFalse);
    });

    test('enabled, table not in memory → one background scan returning only hits; reused; refreshed on change',
        () async {
      final before = fake.scans;
      final hits = await defaultPlaygroundsNear(52.2297, 21.0122, 500); // Warsaw centre
      expect(hits, isNotNull);
      expect(hits, isNotEmpty);
      for (var i = 1; i < hits!.length; i++) {
        expect(hits[i].distM, greaterThanOrEqualTo(hits[i - 1].distM));
      }
      expect(hits.every((h) => h.distM <= 500), isTrue);
      expect(rs.isLoaded(_play), isFalse, reason: 'nothing loaded (and so nothing to unload — C2-4)');
      expect(fake.scans, before + 1);
      await defaultPlaygroundsNear(52.2297, 21.0122, 500);
      expect(fake.scans, before + 1, reason: 'the same question is answered from memory');
      await GetStorage().write(_key, [_record('playground-na')]);
      await rs.removePack(_play, 'playground-na'); // data changed
      await defaultPlaygroundsNear(52.2297, 21.0122, 500);
      expect(fake.scans, before + 2);
    }, skip: skip);

    test('table in memory → answered from it (same hits as the scan)', () async {
      final scanned = await rs.playgroundsNearOffline(52.2297, 21.0122, 500);
      final t = await rs.load(_play).timeout(const Duration(seconds: 60));
      expect(t, isNotNull);
      final scans = fake.scans;
      final fromTable = await defaultPlaygroundsNear(52.2297, 21.0122, 500);
      expect(fake.scans, scans);
      expect([for (final h in fromTable!) (h.row.ref, h.restricted)],
          [for (final h in scanned!) (h.row.ref, h.restricted)]);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));
  });
}
