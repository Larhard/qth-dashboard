import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/city_binary.dart';
import 'package:qth_dashboard/refdata/poi_cluster.dart';
import 'package:qth_dashboard/services/city_service.dart';
import 'package:qth_dashboard/services/ref_table_cache.dart';
import 'package:qth_dashboard/services/reference_service.dart';

/// In-memory [RefTableCache] (same key and stale-entry rules as the browser's).
class _FakeCache implements RefTableCache {
  final store = <String, Uint8List>{};
  int writes = 0;

  @override
  Future<String?> keyFor(String id, Uint8List source) async =>
      refTableCacheKey(id, await contentHashHex(source, (b) async => Uint8List.fromList(crypto.sha256.convert(b).bytes)));

  @override
  Future<Uint8List?> read(String key) async => store[key];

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

Uint8List _concat(List<Uint8List> parts) {
  final b = BytesBuilder();
  for (final p in parts) {
    b.add(p);
  }
  return b.takeBytes();
}

List<Object> _fields(City c) => [
      c.name, c.country, c.lat, c.lon, c.population, c.timezone, c.portType, c.harbourSize, c.vhf, c.phone, //
      c.callSign, c.wpiIndex, c.facilities, c.harborType, c.harborUse, c.shelter, c.tidalRangeM, //
      c.channelDepthM, c.maxVesselLengthM, c.chart, c.navarea, c.publication, c.publicationLink, c.pilotage, //
      c.entryRestrictions, c.firstPortEntry,
    ];

void main() {
  group('ClusterIndex binary', () {
    final rnd = math.Random(7);
    final n = 5000;
    final lats = Float64List.fromList([for (var i = 0; i < n; i++) i == 17 ? double.nan : rnd.nextDouble() * 170 - 85]);
    final lons = Float64List.fromList([for (var i = 0; i < n; i++) rnd.nextDouble() * 360 - 180]);
    final built = ClusterIndex(lats, lons);
    final bin = _concat(built.binaryParts());

    test('round trip: same arrays, same clusters', () {
      expect(bin.length, 16 + 12 * built.length);
      final ix = ClusterIndex.fromBinary(bin, lats, lons)!;
      expect(ix.length, built.length);
      expect(ix.order, built.order);
      expect(ix.codes, built.codes);
      expect(ix.latPrefixSums, built.latPrefixSums);
      expect(ix.lonPrefixSums, built.lonPrefixSums);
      for (final z in [1.0, 4.0, 9.0]) {
        final a = built.query(south: 40, west: -10, north: 60, east: 30, zoom: z);
        final b = ix.query(south: 40, west: -10, north: 60, east: 30, zoom: z);
        expect([for (final c in b) '${c.lat} ${c.lon} ${c.count} ${c.index}'],
            [for (final c in a) '${c.lat} ${c.lon} ${c.count} ${c.index}']);
      }
    });

    test('rejects other arrays, versions and truncated entries', () {
      expect(ClusterIndex.fromBinary(bin, Float64List(n + 1), Float64List(n + 1)), isNull);
      final other = Uint8List.fromList(bin);
      ByteData.sublistView(other).setUint32(4, ClusterIndex.binaryFormatVersion + 1, Endian.little);
      expect(ClusterIndex.fromBinary(other, lats, lons), isNull);
      expect(ClusterIndex.fromBinary(Uint8List.sublistView(bin, 0, bin.length - 4), lats, lons), isNull);
      expect(ClusterIndex.fromBinary(Uint8List(3), lats, lons), isNull);
    });

    test('an unaligned copy decodes too', () {
      final shifted = Uint8List(bin.length + 1)..setRange(1, bin.length + 1, bin);
      final ix = ClusterIndex.fromBinary(Uint8List.sublistView(shifted, 1), lats, lons)!;
      expect(ix.codes, built.codes);
    });
  });

  group('city list binary', () {
    for (final asset in ['assets/cities.tsv', 'assets/ports.tsv']) {
      final f = File(asset);
      test('$asset: every field round-trips, in order (also in slices)', () {
        final parsed = (CityTsvParser(f.readAsBytesSync())..run()).cities;
        final bin = _concat(encodeCityList(parsed)!);
        final grid = <int, List<City>>{};
        final d = CityBinaryDecoder(bin, onCity: (c) => (grid[CityService.cellKeyOf(c)] ??= []).add(c));
        expect(d.ok, isTrue);
        var steps = 0;
        final sw = Stopwatch()..start();
        while (!d.run(() => sw.elapsedMicroseconds > 200)) {
          steps++;
          sw.reset();
        }
        expect(d.cities.length, parsed.length);
        for (var i = 0; i < parsed.length; i++) {
          expect(_fields(d.cities[i]), _fields(parsed[i]), reason: 'row $i');
        }
        expect(grid.keys, parseCityBytes(f.readAsBytesSync()).keys, reason: 'same grid, same cell order');
        expect(steps, greaterThan(0));
      }, skip: f.existsSync() ? false : 'no $asset');
    }

    test('rejects a line break, another version, truncation', () {
      expect(encodeCityList([const City(name: 'a\nb', country: 'PL', lat: 1, lon: 2)]), isNull);
      final bin = _concat(encodeCityList([const City(name: 'Kraków', country: 'PL', lat: 50, lon: 20, population: 7)])!);
      expect((CityBinaryDecoder(bin)..run()).cities.single.population, 7);
      final other = Uint8List.fromList(bin);
      ByteData.sublistView(other).setUint32(4, cityBinaryFormatVersion + 1, Endian.little);
      expect(CityBinaryDecoder(other).ok, isFalse);
      expect(CityBinaryDecoder(Uint8List.sublistView(bin, 0, bin.length - 1)).ok, isFalse);
    });
  });

  group('web paths with a table cache', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    final tmp = Directory.systemTemp.createTempSync('qth_derived_cache_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

    test('city list: parsed and stored, then rebuilt from the store (same grid)', () async {
      final fake = _FakeCache();
      CityService.parseSliced = true;
      CityService.debugUseCache(fake, writeDelay: Duration.zero);
      addTearDown(() {
        CityService.parseSliced = false;
        CityService.debugUseCache(null);
      });
      final parses = CityService.parseCount, hits = CityService.cacheHits;
      final a = await CityService.debugParse('assets/cities.tsv');
      expect(CityService.parseCount, parses + 1);
      await settle();
      expect(fake.writes, 1);
      final b = await CityService.debugParse('assets/cities.tsv');
      expect(CityService.parseCount, parses + 1, reason: 'not parsed again');
      expect(CityService.cacheHits, hits + 1);
      expect(b.keys, a.keys);
      for (final k in a.keys) {
        expect([for (final c in b[k]!) _fields(c)], [for (final c in a[k]!) _fields(c)]);
      }

      // The map's cluster index over the flat list: stored, then restored.
      final flat = CityService.flattenGrid(b);
      final lats = Float64List.fromList([for (final c in flat) c.lat]);
      final lons = Float64List.fromList([for (final c in flat) c.lon]);
      final cs = CityService.instance;
      expect(cs.takeCachedClusterIndex(CityMode.large, lats, lons), isNull);
      final built = ClusterIndex(lats, lons);
      cs.saveClusterIndex(CityMode.large, built);
      await settle();
      await CityService.debugParse('assets/cities.tsv');
      expect(cs.takeCachedClusterIndex(CityMode.large, lats, lons)?.codes, built.codes);
    }, skip: File('assets/cities.tsv').existsSync() ? false : 'no cities.tsv');

    test('reference cluster index: stored, then handed out once for the same file', () async {
      await GetStorage.init();
      final rs = ReferenceService.instance;
      await rs.init();
      final fake = _FakeCache();
      rs.debugUseTableCache(fake, writeDelay: Duration.zero);
      addTearDown(() => rs.debugUseTableCache(null));
      const c = PoiCategory.gia;
      rs.unload(c);
      final t = (await rs.load(c))!;
      expect(rs.takeCachedClusterIndex(c, t.lats, t.lons), isNull, reason: 'nothing stored yet');
      final built = ClusterIndex(t.lats, t.lons);
      rs.saveClusterIndex(c, built);
      await settle();
      rs.unload(c);
      final t2 = (await rs.load(c))!;
      final ix = rs.takeCachedClusterIndex(c, t2.lats, t2.lons);
      expect(ix, isNotNull);
      expect(ix!.codes, built.codes);
      expect(rs.takeCachedClusterIndex(c, t2.lats, t2.lons), isNull, reason: 'handed out once');
    }, skip: File('assets/refs/gia.tsv').existsSync() ? false : 'no gia.tsv');
  });
}
