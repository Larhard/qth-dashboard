import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/services/download_http.dart';
import 'package:qth_dashboard/services/gugik_tiles.dart';
import 'package:qth_dashboard/services/map_download_service.dart';
import 'package:qth_dashboard/services/mbtiles_writer.dart';
import 'package:qth_dashboard/services/offline_map_service.dart';
import 'package:qth_dashboard/services/ortho_downloader.dart';
import 'package:sqlite3/sqlite3.dart';

/// In-memory HTTP server: honours Range, can cut a body short once, or answer
/// a fixed status. No real network.
class FakeHttp implements DownloadHttp {
  final files = <String, Uint8List>{};
  final status = <String, int>{};
  final requests = <(String, int)>[];

  /// url → bytes after which the body fails (once).
  final failAfter = <String, int>{};
  bool ignoreRange = false;
  Object? throwOnGet;

  @override
  Future<DownloadResponse> get(Uri url, {int rangeStart = 0}) async {
    final u = url.toString();
    requests.add((u, rangeStart));
    if (throwOnGet != null) throw throwOnGet!;
    final st = status[u];
    if (st != null) return DownloadResponse(statusCode: st, body: const Stream.empty());
    final data = files[u];
    if (data == null) return DownloadResponse(statusCode: 404, body: const Stream.empty());
    final ranged = rangeStart > 0 && !ignoreRange;
    if (ranged && rangeStart >= data.length) {
      return DownloadResponse(statusCode: 416, body: const Stream.empty(), contentRange: 'bytes */${data.length}');
    }
    final from = ranged ? rangeStart : 0;
    final slice = data.sublist(from);
    final cut = failAfter.remove(u);
    Stream<List<int>> body() async* {
      for (var i = 0; i < slice.length; i += 7) {
        if (cut != null && i >= cut) throw const SocketException('connection reset');
        yield slice.sublist(i, i + 7 > slice.length ? slice.length : i + 7);
      }
    }

    return DownloadResponse(
      statusCode: ranged ? 206 : 200,
      contentLength: slice.length,
      contentRange: ranged ? 'bytes $from-${data.length - 1}/${data.length}' : null,
      body: body(),
    );
  }

  @override
  void close() {}
}

Uint8List _bytes(int n, [int seed = 1]) => Uint8List.fromList([for (var i = 0; i < n; i++) (i * 31 + seed) & 0xFF]);
String _sha(List<int> b) => crypto.sha256.convert(b).toString();

final _jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  var n = 0;
  Directory fresh() => Directory('${root.path}/t${n++}')..createSync(recursive: true);

  setUpAll(() async {
    root = Directory.systemTemp.createTempSync('qth_dl_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => root.path);
    await GetStorage.init();
  });
  tearDownAll(() {
    try {
      root.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('downloadToFile (Range resume)', () {
    test('an interrupted download resumes from the bytes on disk', () async {
      final http = FakeHttp();
      final data = _bytes(1000);
      http.files['https://x/a'] = data;
      http.failAfter['https://x/a'] = 400;
      final f = File('${fresh().path}/a.part');

      await expectLater(
          downloadToFile(http: http, url: 'https://x/a', file: f, expectedBytes: 1000, isCancelled: () => false),
          throwsA(isA<SocketException>()));
      final partial = f.lengthSync();
      expect(partial, greaterThan(0));
      expect(partial, lessThan(1000));

      final size =
          await downloadToFile(http: http, url: 'https://x/a', file: f, expectedBytes: 1000, isCancelled: () => false);
      expect(size, 1000);
      expect(http.requests.last, ('https://x/a', partial));
      expect(f.readAsBytesSync(), data);
    });

    test('a server that ignores Range restarts the file from zero', () async {
      final http = FakeHttp()..ignoreRange = true;
      final data = _bytes(300);
      http.files['https://x/b'] = data;
      final f = File('${fresh().path}/b.part')..writeAsBytesSync([9, 9, 9, 9, 9]);
      await downloadToFile(http: http, url: 'https://x/b', file: f, expectedBytes: 300, isCancelled: () => false);
      expect(f.readAsBytesSync(), data);
    });

    test('a complete file is not requested again; unknown size learns it', () async {
      final http = FakeHttp();
      final data = _bytes(50);
      http.files['https://x/c'] = data;
      final f = File('${fresh().path}/c.part')..writeAsBytesSync(data);
      expect(await downloadToFile(http: http, url: 'https://x/c', file: f, expectedBytes: 50, isCancelled: () => false),
          50);
      expect(http.requests, isEmpty);

      final g = File('${fresh().path}/d.part');
      expect(await downloadToFile(http: http, url: 'https://x/c', file: g, isCancelled: () => false), 50);
      // Unknown size + complete file → 416 → treated as done.
      expect(await downloadToFile(http: http, url: 'https://x/c', file: g, isCancelled: () => false), 50);
    });

    test('pause keeps the partial file and throws DownloadCancelled', () async {
      final http = FakeHttp();
      http.files['https://x/e'] = _bytes(500);
      final f = File('${fresh().path}/e.part');
      var calls = 0;
      await expectLater(
          downloadToFile(
              http: http, url: 'https://x/e', file: f, expectedBytes: 500, isCancelled: () => ++calls > 3),
          throwsA(isA<DownloadCancelled>()));
      expect(f.existsSync(), isTrue);
      expect(f.lengthSync(), lessThan(500));
    });

    test('HTTP errors and a short body are reported', () async {
      final http = FakeHttp();
      final f = File('${fresh().path}/x.part');
      await expectLater(downloadToFile(http: http, url: 'https://x/missing', file: f, isCancelled: () => false),
          throwsA(isA<MapDownloadException>().having((e) => e.message, 'msg', contains('404'))));
      http.files['https://x/short'] = _bytes(10);
      await expectLater(
          downloadToFile(http: http, url: 'https://x/short', file: f, expectedBytes: 20, isCancelled: () => false),
          throwsA(isA<MapDownloadException>()));
    });
  });

  group('runFileJob (parts, SHA-256, concatenation)', () {
    DownloadJob job(List<Uint8List> parts, {String? wholeSha, List<String>? partShas}) {
      final all = [for (final p in parts) ...p];
      return DownloadJob(
        kind: JobKind.region,
        key: 'region_t',
        name: 'T',
        parts: [
          for (var i = 0; i < parts.length; i++)
            MapCatalogPart(url: 'https://x/p$i', bytes: parts[i].length, sha256: partShas?[i] ?? _sha(parts[i])),
        ],
        sha256: wholeSha ?? _sha(all),
        bytes: all.length,
        attribution: '',
      );
    }

    test('parts are verified and concatenated in order; part files are deleted', () async {
      final http = FakeHttp();
      final parts = [_bytes(100, 1), _bytes(70, 2), _bytes(33, 3)];
      for (var i = 0; i < 3; i++) {
        http.files['https://x/p$i'] = parts[i];
      }
      final dir = fresh();
      final j = job(parts);
      var persisted = 0;
      final out = await runFileJob(
          job: j, dir: dir, http: http, isCancelled: () => false, onProgress: (a, b) {},
          persist: () async => persisted++);
      expect(out.readAsBytesSync(), [...parts[0], ...parts[1], ...parts[2]]);
      expect(j.appended, 3);
      expect(persisted, 3);
      expect(dir.listSync().map((e) => e.uri.pathSegments.last), ['region_t.mbtiles.tmp']);
    });

    test('resume after a crash mid-append truncates the output and continues', () async {
      final http = FakeHttp();
      final parts = [_bytes(40, 1), _bytes(40, 2)];
      for (var i = 0; i < 2; i++) {
        http.files['https://x/p$i'] = parts[i];
      }
      final dir = fresh();
      final j = job(parts)..appended = 1;
      // Part 0 appended (count saved) + half of a crashed append of part 1.
      File('${dir.path}/region_t.mbtiles.tmp').writeAsBytesSync([...parts[0], ...parts[1].sublist(0, 13)]);
      final out = await runFileJob(job: j, dir: dir, http: http, isCancelled: () => false, onProgress: (a, b) {});
      expect(out.readAsBytesSync(), [...parts[0], ...parts[1]]);
      expect(http.requests.map((r) => r.$1), ['https://x/p1']);
    });

    test('a part with a wrong SHA-256 fails, is deleted, and nothing is assembled', () async {
      final http = FakeHttp();
      final parts = [_bytes(30, 1), _bytes(30, 2)];
      for (var i = 0; i < 2; i++) {
        http.files['https://x/p$i'] = parts[i];
      }
      final dir = fresh();
      final j = job(parts, partShas: [_sha(parts[0]), 'a' * 64]);
      await expectLater(
          runFileJob(job: j, dir: dir, http: http, isCancelled: () => false, onProgress: (a, b) {}),
          throwsA(isA<MapDownloadException>().having((e) => e.message, 'msg', contains('checksum'))));
      expect(j.appended, 1);
      expect(File('${dir.path}/region_t.part1').existsSync(), isFalse);
    });

    test('a wrong whole-file SHA-256 deletes the output and resets the job', () async {
      final http = FakeHttp();
      final parts = [_bytes(30, 1), _bytes(30, 2)];
      for (var i = 0; i < 2; i++) {
        http.files['https://x/p$i'] = parts[i];
      }
      final dir = fresh();
      final j = job(parts, wholeSha: 'b' * 64);
      await expectLater(runFileJob(job: j, dir: dir, http: http, isCancelled: () => false, onProgress: (a, b) {}),
          throwsA(isA<MapDownloadException>()));
      expect(File('${dir.path}/region_t.mbtiles.tmp').existsSync(), isFalse);
      expect(j.appended, 0);
    });

    test('sha256OfFile matches crypto', () async {
      final f = File('${fresh().path}/h')..writeAsBytesSync(_bytes(3 << 20));
      expect(await sha256OfFile(f.path), _sha(f.readAsBytesSync()));
    });
  });

  group('MapDownloadService', () {
    late FakeHttp http;
    late Directory work;
    late List<(String, String, String?)> installs;
    int? free;

    MapDownloadService svc() => MapDownloadService(
          httpFactory: () => http,
          workDir: () async => work,
          freeBytes: (_) async => free,
          installer: (path, {required displayName, fallbackAttribution}) async {
            installs.add((File(path).readAsStringSync(), displayName, fallbackAttribution));
            File(path).deleteSync();
            return OfflineMapInfo(fileName: 'f', name: displayName, format: 'png', sizeBytes: 1, attribution: 'a');
          },
        );

    setUp(() async {
      http = FakeHttp();
      work = fresh();
      installs = [];
      free = null;
      await GetStorage().erase();
    });

    String catalogJson(String url, List<int> data, {int format = 1}) => jsonEncode({
          'format': format,
          'regions': [
            {
              'id': 'pl-test',
              'name': 'Test region',
              'bounds': [19, 49, 20, 50],
              'minZoom': 6,
              'maxZoom': 12,
              'format': 'png',
              'attribution': '© OSM',
              'bytes': data.length,
              'sha256': _sha(data),
              'parts': [
                {'url': url, 'bytes': data.length, 'sha256': _sha(data)}
              ],
            }
          ],
        });

    test('catalogue: parsed, cached; errors are user-facing', () async {
      final s = svc();
      final data = utf8.encode('MAPDATA');
      http.files[MapDownloadTuning.catalogUrl] = utf8.encode(catalogJson('https://x/m', data));
      final c = await s.fetchCatalog();
      expect(c.regions.single.id, 'pl-test');
      expect(s.cachedCatalog?.regions.single.name, 'Test region');

      http.files[MapDownloadTuning.catalogUrl] = utf8.encode(catalogJson('https://x/m', data, format: 2));
      await expectLater(s.fetchCatalog(),
          throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('update the app'))));

      http.files[MapDownloadTuning.catalogUrl] = utf8.encode('{"format":1,"regions":[{"id":1}]}');
      await expectLater(s.fetchCatalog(),
          throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('damaged'))));

      http.files.clear();
      await expectLater(s.fetchCatalog(),
          throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('404'))));

      http.throwOnGet = const SocketException('offline');
      await expectLater(s.fetchCatalog(),
          throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('No connection'))));
    });

    test('custom catalogue URL is used and validated', () async {
      final s = svc();
      await s.setCustomCatalogUrl('https://example.org/cat.json');
      expect(s.catalogUrl, 'https://example.org/cat.json');
      await expectLater(s.setCustomCatalogUrl('ftp://nope'), throwsA(isA<MapDownloadException>()));
      await s.setCustomCatalogUrl('');
      expect(s.catalogUrl, MapDownloadTuning.catalogUrl);
    });

    test('region download installs the verified file and clears the job', () async {
      final s = svc();
      final data = utf8.encode('MAPDATA-0123456789');
      final region = MapCatalog.parse(catalogJson('https://x/m', data)).regions.single;
      http.files['https://x/m'] = Uint8List.fromList(data);
      final info = await s.startRegion(region);
      expect(info?.name, 'Test region');
      expect(installs.single, ('MAPDATA-0123456789', 'Test region', '© OSM'));
      expect(s.status.value.phase, DownloadPhase.done);
      expect(GetStorage().read(MapDownloadService.jobKey), isNull);
      expect(work.listSync(), isEmpty);

      // A finished job does not block the next download.
      http.files['https://x/b.mbtiles'] = utf8.encode('NEXT');
      expect((await s.startLink('https://x/b.mbtiles'))?.name, 'b.mbtiles');
    });

    test('checksum mismatch → error, no install, job resumable', () async {
      final s = svc();
      final data = utf8.encode('MAPDATA');
      final region = MapCatalog.parse(catalogJson('https://x/m', data)).regions.single;
      http.files['https://x/m'] = utf8.encode('EVILMAP');
      await expectLater(s.startRegion(region), throwsA(isA<MapDownloadException>()));
      expect(installs, isEmpty);
      expect(s.status.value.phase, DownloadPhase.failed);
      expect(s.status.value.resumable, isTrue);
      expect(GetStorage().read(MapDownloadService.jobKey), isNotNull);

      // The server is fixed; Resume (also after an app restart) finishes it.
      http.files['https://x/m'] = Uint8List.fromList(data);
      final again = svc()..restore();
      expect(again.status.value.phase, DownloadPhase.paused);
      expect((await again.resume())?.name, 'Test region');
      expect(installs.single.$1, 'MAPDATA');
    });

    test('not enough free space stops before downloading', () async {
      final s = svc();
      free = 10;
      final data = utf8.encode('MAPDATA');
      final region = MapCatalog.parse(catalogJson('https://x/m', data)).regions.single;
      http.files['https://x/m'] = Uint8List.fromList(data);
      await expectLater(s.startRegion(region),
          throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('free storage'))));
      expect(http.requests, isEmpty);
    });

    test('link download validates input and works with an optional SHA-256', () async {
      final s = svc();
      expect(() => s.startLink('not a url'), throwsA(isA<MapDownloadException>()));
      expect(() => s.startLink('https://x/a.mbtiles', sha256: 'xyz'), throwsA(isA<MapDownloadException>()));
      http.files['https://x/a.mbtiles'] = utf8.encode('LINKMAP');
      final m = await s.startLink('https://x/a.mbtiles');
      expect(m?.name, 'a.mbtiles');
      expect(installs.single.$1, 'LINKMAP');
      expect(installs.single.$3, isNull);
    });
  });

  group('GUGiK aerial photo', () {
    test('WMTS tile URL for z/x/y (EPSG:3857 KVP)', () {
      expect(
          GugikOrtho.tileUrl(15, 18199, 11211),
          'https://mapy.geoportal.gov.pl/wss/service/PZGIK/ORTO/WMTS/StandardResolution'
          '?SERVICE=WMTS&REQUEST=GetTile&VERSION=1.0.0&LAYER=ORTOFOTOMAPA&STYLE=default'
          '&FORMAT=image/jpeg&TILEMATRIXSET=EPSG:3857&TILEMATRIX=EPSG:3857:15&TILEROW=11211&TILECOL=18199');
      expect(GugikOrtho.tiles.urlTemplate, contains('TILEMATRIX=EPSG:3857:{z}&TILEROW={y}&TILECOL={x}'));
      expect(GugikOrtho.tiles.attribution, 'Źródło: Geoportal.gov.pl (GUGiK)');
    });

    test('tile ranges: Zakopane at z15 is x 18199, y 11211', () {
      final r = tileRangeFor(const MapBounds(19.9496, 49.2992, 19.9496, 49.2992), 15);
      expect((r.minX, r.maxX, r.minY, r.maxY), (18199, 18199, 11211, 11211));
      final big = tileRangeFor(const MapBounds(19.0, 49.0, 20.0, 50.0), 10);
      expect(big.minY, lessThanOrEqualTo(big.maxY)); // y grows southwards
      expect(big.count, (big.maxX - big.minX + 1) * (big.maxY - big.minY + 1));
    });

    test('plan: clipped to Poland, counts tiles, enforces the cap', () {
      expect(OrthoPlan.of(const MapBounds(2, 48, 3, 49)), isNull); // Paris
      final clipped = OrthoPlan.of(const MapBounds(10, 50, 15, 51))!;
      expect(clipped.bounds.west, 13.8);

      final small = OrthoPlan.of(const MapBounds(19.94, 49.27, 19.98, 49.30), maxZoom: 15)!;
      expect(small.ranges.first.z, MapDownloadTuning.orthoMinZoom);
      expect(small.tileCount, small.ranges.fold<int>(0, (a, r) => a + r.count));
      expect(small.tiles().length, small.tileCount);
      expect(small.overCap, isFalse);
      expect(small.estimatedBytes, small.tileCount * MapDownloadTuning.orthoAvgTileBytes);

      final huge = OrthoPlan.of(const MapBounds(19, 49, 21, 50.5), maxZoom: 25)!;
      expect(huge.maxZoom, MapDownloadTuning.orthoMaxZoom);
      expect(huge.overCap, isTrue);
      final z = huge.maxZoomUnderCap!;
      expect(OrthoPlan.of(const MapBounds(19, 49, 21, 50.5), maxZoom: z)!.overCap, isFalse);
      expect(OrthoPlan.of(const MapBounds(19, 49, 21, 50.5), maxZoom: z + 1)!.overCap, isTrue);
    });

    test('boundsAround gives the view box around the centre', () {
      final b = boundsAround(50, 20, 10, 400, 800);
      expect(b.west, lessThan(20));
      expect(b.east, greaterThan(20));
      expect(b.south, lessThan(50));
      expect(b.north, greaterThan(50));
      // 400 px at z10 = 400/256/1024 of 360°.
      expect(b.east - b.west, closeTo(400 / 256 / 1024 * 360, 1e-9));
    });

    test('downloader writes raster MBTiles (TMS rows, metadata), skips non-JPEG, resumes', () async {
      final http = FakeHttp();
      final plan = OrthoPlan.of(const MapBounds(19.94, 49.29, 19.95, 49.30), minZoom: 12, maxZoom: 14)!;
      final tiles = plan.tiles().toList();
      for (final (z, x, y) in tiles) {
        http.files[GugikOrtho.tileUrl(z, x, y)] = _jpeg;
      }
      // One tile answers with the server's XML exception (outside coverage).
      final (ez, ex, ey) = tiles.last;
      http.files[GugikOrtho.tileUrl(ez, ex, ey)] = utf8.encode('<?xml version="1.0"?><ExceptionReport/>');

      final path = '${fresh().path}/ortho.mbtiles';
      var cancelAfter = 2;
      var calls = 0;
      // First run: stopped early (pause).
      await downloadOrtho(
          plan: plan, path: path, http: http, delayMs: 0, onProgress: (a, b, c) {}, isCancelled: () => ++calls > cancelAfter);
      final firstRequests = http.requests.length;
      expect(firstRequests, lessThan(tiles.length));

      // Resume: tiles already stored are not requested again.
      http.requests.clear();
      final r = await downloadOrtho(
          plan: plan, path: path, http: http, delayMs: 0, onProgress: (a, b, c) {}, isCancelled: () => false);
      expect(http.requests.length, tiles.length - firstRequests);
      expect(r.skipped, 1);

      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        final count = db.select('SELECT COUNT(*) AS n FROM tiles').first['n'];
        expect(count, tiles.length - 1);
        final (z, x, y) = tiles.first;
        final row = db.select('SELECT tile_row FROM tiles WHERE zoom_level = ? AND tile_column = ?', [z, x]);
        expect(row.first['tile_row'], (1 << z) - 1 - y);
      } finally {
        db.close();
      }
      final info = validateMbtiles(readMbtilesMetadata(path),
          fileName: 'f', displayName: 'd', sizeBytes: File(path).lengthSync());
      expect(info.format, 'jpg');
      expect(info.minZoom, 12);
      expect(info.maxZoom, 14);
      expect(info.attribution, GugikOrtho.attribution);
      expect(info.bounds![0], closeTo(19.94, 1e-9));
    });

    test('MbtilesWriter TMS flip and has()', () {
      expect(MbtilesWriter.tmsRow(15, 11211), 32767 - 11211);
      final path = '${fresh().path}/w.mbtiles';
      final w = MbtilesWriter.open(path, batch: 2);
      w.put(3, 4, 1, _jpeg);
      expect(w.has(3, 4, 1), isTrue);
      expect(w.has(3, 4, 6), isFalse);
      expect(w.existing(), {'3/4/1'});
      w.close();
    });
  });

  group('OfflineMapService: several maps, installFromFile', () {
    String mbtiles(String name, String title) {
      final path = '${fresh().path}/$name';
      final w = MbtilesWriter.open(path);
      w.writeMetadata(
          name: title, format: 'jpg', bounds: const MapBounds(19, 49, 20, 50), minZoom: 5, maxZoom: 9, attribution: '');
      w.put(5, 1, 1, _jpeg);
      w.close();
      return path;
    }

    test('installs move files in, newest is active, remove falls back', () async {
      await GetStorage().erase();
      final svc = OfflineMapService.instance..resetForTest();
      await svc.ensureLoaded();
      final a = mbtiles('a.mbtiles', 'Map A');
      final ia = await svc.installFromFile(a, displayName: 'a', fallbackAttribution: '© Cat');
      expect(File(a).existsSync(), isFalse); // moved
      expect(ia.attribution, '© Cat');
      final ib = await svc.installFromFile(mbtiles('b.mbtiles', 'Map B'), displayName: 'b');
      expect(svc.maps.map((m) => m.name), ['Map A', 'Map B']);
      expect(svc.info?.name, 'Map B');

      await svc.setActive(ia.fileName);
      svc.resetForTest(); // as after an app restart
      expect((await svc.ensureLoaded())?.name, 'Map A');
      expect(svc.maps, hasLength(2));

      await svc.remove(ia.fileName);
      expect(svc.info?.fileName, ib.fileName);
      await svc.remove();
      expect(svc.maps, isEmpty);
    });

    test('an invalid file is deleted and reported', () async {
      final svc = OfflineMapService.instance..resetForTest();
      final bad = File('${fresh().path}/bad.mbtiles')..writeAsStringSync('not sqlite');
      await expectLater(svc.installFromFile(bad.path, displayName: 'bad'), throwsA(isA<OfflineMapException>()));
      expect(bad.existsSync(), isFalse);
    });
  });
}
