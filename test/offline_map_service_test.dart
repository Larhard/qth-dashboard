import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/map/map_tiles.dart';
import 'package:qth_dashboard/services/offline_map_service.dart';
import 'package:sqlite3/sqlite3.dart';

final _pngHead = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0x0d]);
final _gzHead = Uint8List.fromList([0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 0x03, 0, 0]);

/// Writes a tiny MBTiles file; [meta] null = no metadata table.
String _mbtiles(Directory dir, String name, Map<String, String>? meta, {Uint8List? tile, bool tiles = true}) {
  final path = '${dir.path}/$name';
  final db = sqlite3.open(path);
  if (meta != null) {
    db.execute('CREATE TABLE metadata (name text, value text)');
    final st = db.prepare('INSERT INTO metadata VALUES (?, ?)');
    meta.forEach((k, v) => st.execute([k, v]));
    st.close();
  }
  if (tiles) {
    db.execute('CREATE TABLE tiles (zoom_level integer, tile_column integer, tile_row integer, tile_data blob)');
    if (tile != null) {
      db.execute('INSERT INTO tiles VALUES (5, 1, 2, ?)', [tile]);
      db.execute('INSERT INTO tiles VALUES (9, 1, 2, ?)', [tile]);
    }
  }
  db.close();
  return path;
}

OfflineMapInfo _validate(Map<String, String> meta) =>
    validateMbtiles(meta, fileName: 'f.mbtiles', displayName: 'picked.mbtiles', sizeBytes: 1234);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('qth_mbtiles_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    await GetStorage.init();
  });
  tearDownAll(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {} // Windows: GetStorage may still hold its file
  });

  group('readMbtilesMetadata + validateMbtiles (real sqlite files)', () {
    test('raster PNG file with full metadata', () {
      final p = _mbtiles(dir, 'a.mbtiles', {
        'name': 'Tatry',
        'format': 'png',
        'bounds': '19.5,49.1,20.4,49.4',
        'minzoom': '8',
        'maxzoom': '15',
        'attribution': '<a href="https://osm.org">&copy; OpenStreetMap</a> contributors',
      }, tile: _pngHead);
      final info = _validate(readMbtilesMetadata(p));
      expect(info.name, 'Tatry');
      expect(info.format, 'png');
      expect(info.bounds, [19.5, 49.1, 20.4, 49.4]);
      expect(info.minZoom, 8);
      expect(info.maxZoom, 15);
      expect(info.attribution, '© OpenStreetMap contributors');
      expect(info.sizeBytes, 1234);
    });

    test('vector pbf file is rejected with a clear message', () {
      final p = _mbtiles(dir, 'v.mbtiles', {'name': 'OMT', 'format': 'pbf'}, tile: _gzHead);
      expect(
          () => _validate(readMbtilesMetadata(p)),
          throwsA(isA<FormatException>()
              .having((e) => e.message, 'message', contains('vector'))));
    });

    test('missing format / zooms / name are derived from the tiles and the file name', () {
      final p = _mbtiles(dir, 'n.mbtiles', {'attribution': ''}, tile: _pngHead);
      final info = _validate(readMbtilesMetadata(p));
      expect(info.format, 'png');
      expect(info.minZoom, 5);
      expect(info.maxZoom, 9);
      expect(info.name, 'picked.mbtiles');
      expect(info.attribution, kOfflineMapDefaultAttribution);
      expect(info.bounds, isNull);
    });

    test('a database without tiles is rejected', () {
      final p = _mbtiles(dir, 't.mbtiles', {'name': 'x', 'format': 'png'}, tiles: false);
      expect(() => _validate(readMbtilesMetadata(p)), throwsFormatException);
    });

    test('a non-sqlite file throws on read', () {
      final f = File('${dir.path}/junk.mbtiles')..writeAsStringSync('not a database at all, sorry');
      expect(() => readMbtilesMetadata(f.path), throwsA(anything));
    });
  });

  group('pure helpers', () {
    test('sniffTileFormat', () {
      expect(sniffTileFormat('89504e470d0a1a0a'), 'png');
      expect(sniffTileFormat('ffd8ffe0'), 'jpg');
      expect(sniffTileFormat('52494646aaaaaaaa57454250'), 'webp');
      expect(sniffTileFormat('1f8b0800'), 'pbf');
      expect(sniffTileFormat('00000000'), isNull);
    });

    test('normaliseFormat accepts media types', () {
      expect(normaliseFormat('image/jpeg'), 'jpg');
      expect(normaliseFormat(' PNG '), 'png');
      expect(normaliseFormat('application/x-protobuf'), 'pbf');
      expect(normaliseFormat(''), isNull);
      expect(normaliseFormat('tiff'), 'tiff');
    });

    test('unknown format is rejected; jpeg / webp accepted', () {
      expect(() => _validate({'_hasTiles': '1', 'format': 'tiff'}), throwsFormatException);
      expect(_validate({'_hasTiles': '1', 'format': 'jpeg'}).format, 'jpg');
      expect(_validate({'_hasTiles': '1', 'format': 'webp'}).format, 'webp');
    });

    test('bad bounds and zooms are ignored, not fatal', () {
      final i = _validate({'_hasTiles': '1', 'format': 'png', 'bounds': '1,2,x,4', 'minzoom': 'low', 'maxzoom': '14.0'});
      expect(i.bounds, isNull);
      expect(i.minZoom, isNull);
      expect(i.maxZoom, 14);
    });

    test('plainAttribution strips HTML and entities', () {
      expect(plainAttribution('<b>A</b> &amp; B &#169;  2024'), 'A & B © 2024');
      expect(plainAttribution(null), '');
    });

    test('OfflineMapInfo json round trip', () {
      final i = _validate({'_hasTiles': '1', 'format': 'png', 'bounds': '1,2,3,4', 'minzoom': '3'});
      final j = OfflineMapInfo.fromJson(i.toJson());
      expect(j.toJson(), i.toJson());
      expect(j.zoomText, 'zoom 3–?');
    });

    test('formatBytes', () {
      expect(formatBytes(512), '512 B');
      expect(formatBytes(3 << 20), '3.0 MB');
      expect(formatBytes(3 << 30), '3.0 GB');
    });
  });

  test('service: persisted map is restored and builds an MBTiles provider; remove deletes it', () async {
    final mapDir = Directory('${dir.path}/offline_map')..createSync(recursive: true);
    _mbtiles(mapDir, 'map_1.mbtiles', {'name': 'T', 'format': 'png', 'minzoom': '3', 'maxzoom': '12'},
        tile: _pngHead);
    final info = OfflineMapInfo(
        fileName: 'map_1.mbtiles', name: 'T', format: 'png', sizeBytes: 1, attribution: '© Test',
        minZoom: 3, maxZoom: 12);
    await GetStorage().write('offline_map', info.toJson());

    final svc = OfflineMapService.instance;
    expect((await svc.ensureLoaded())?.name, 'T');
    final tiles = svc.buildTiles()!;
    expect(tiles, isA<ProviderTiles>());
    expect(tiles.attribution, '© Test');
    expect(tiles.minNativeZoom, 3);
    expect(tiles.maxNativeZoom, 12);
    tiles.provider.dispose(); // closes the database so the file can be deleted

    await svc.remove();
    expect(svc.info, isNull);
    expect(svc.buildTiles(), isNull);
    expect(File('${mapDir.path}/map_1.mbtiles').existsSync(), isFalse);
    expect(GetStorage().read('offline_map'), isNull);
  });
}
