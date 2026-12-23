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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    await GetStorage.init();
  });
  tearDownAll(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {} // Windows: GetStorage may still hold its file
  });

  group('readMbtilesMetadata + validateMbtiles (real sqlite files)', () {
    test('raster PNG file with full metadata', () {
      final p = _mbtiles(
          dir,
          'a.mbtiles',
          {
            'name': 'Tatry',
            'format': 'png',
            'bounds': '19.5,49.1,20.4,49.4',
            'minzoom': '8',
            'maxzoom': '15',
            'attribution': '<a href="https://osm.org">&copy; OpenStreetMap</a> contributors',
          },
          tile: _pngHead);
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
      expect(() => _validate(readMbtilesMetadata(p)),
          throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('vector'))));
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

    test('C1: a tiles table with no rows is rejected (empty map)', () {
      final p = _mbtiles(dir, 'e.mbtiles', {'name': 'x', 'format': 'jpg'});
      expect(readMbtilesMetadata(p)['_anyTile'], '0');
      expect(() => _validate(readMbtilesMetadata(p)),
          throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('no tiles'))));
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
      final i =
          _validate({'_hasTiles': '1', 'format': 'png', 'bounds': '1,2,x,4', 'minzoom': 'low', 'maxzoom': '14.0'});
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

  group('service', () {
    late Directory mapDir;
    setUp(() async {
      // Every test starts from empty storage and an unloaded service (no order dependence).
      await GetStorage().erase();
      OfflineMapService.instance.resetForTest();
      mapDir = Directory('${dir.path}/offline_map');
      if (mapDir.existsSync()) mapDir.deleteSync(recursive: true);
      mapDir.createSync(recursive: true);
    });

    test('persisted map is restored and builds an MBTiles provider; remove deletes it', () async {
      _mbtiles(mapDir, 'map_1.mbtiles', {'name': 'T', 'format': 'png', 'minzoom': '3', 'maxzoom': '12'},
          tile: _pngHead);
      final info = OfflineMapInfo(
          fileName: 'map_1.mbtiles',
          name: 'T',
          format: 'png',
          sizeBytes: 1,
          attribution: '© Test',
          minZoom: 3,
          maxZoom: 12);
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

    test('a listed map whose file is gone is pruned and the list re-saved', () async {
      _mbtiles(mapDir, 'map_1.mbtiles', {'name': 'Here', 'format': 'png'}, tile: _pngHead);
      OfflineMapInfo info(String f, String n) =>
          OfflineMapInfo(fileName: f, name: n, format: 'png', sizeBytes: 1, attribution: 'a');
      await GetStorage()
          .write('offline_maps', [info('map_1.mbtiles', 'Here').toJson(), info('map_2.mbtiles', 'Gone').toJson()]);
      await GetStorage().write('offline_map_active', 'map_2.mbtiles');

      final svc = OfflineMapService.instance;
      expect((await svc.ensureLoaded())?.name, 'Here'); // active one missing → falls back
      expect(svc.maps.map((m) => m.name), ['Here']);
      expect((GetStorage().read<List>('offline_maps'))!.length, 1);
    });

    test('C8: orphan map files and a stale import.tmp are deleted on load; listed and foreign files stay', () async {
      _mbtiles(mapDir, 'map_1.mbtiles', {'name': 'Kept', 'format': 'png'}, tile: _pngHead);
      await GetStorage().write('offline_maps', [
        const OfflineMapInfo(fileName: 'map_1.mbtiles', name: 'Kept', format: 'png', sizeBytes: 1, attribution: 'a')
            .toJson()
      ]);
      // A kill between the move into the directory and saving the list:
      _mbtiles(mapDir, 'map_999.mbtiles', {'name': 'Orphan', 'format': 'png'}, tile: _pngHead);
      File('${mapDir.path}/map_999.mbtiles-wal').writeAsStringSync('w');
      File('${mapDir.path}/import.tmp').writeAsStringSync('half a copy');
      File('${mapDir.path}/notes.txt').writeAsStringSync('not ours to delete');

      await OfflineMapService.instance.ensureLoaded();
      final names = mapDir.listSync().map((e) => e.uri.pathSegments.last).toSet();
      expect(names, {'map_1.mbtiles', 'notes.txt'});
    });

    test('concurrent loads share one pass', () async {
      _mbtiles(mapDir, 'map_1.mbtiles', {'name': 'One', 'format': 'png'}, tile: _pngHead);
      await GetStorage().write('offline_maps', [
        const OfflineMapInfo(fileName: 'map_1.mbtiles', name: 'One', format: 'png', sizeBytes: 1, attribution: 'a')
            .toJson()
      ]);
      final svc = OfflineMapService.instance;
      final r = await Future.wait([svc.ensureLoaded(), svc.ensureLoaded()]);
      expect(r.map((i) => i?.name), ['One', 'One']);
      expect(svc.maps, hasLength(1));
    });

    Future<OfflineMapInfo> install(String name) async {
      final src = Directory('${dir.path}/src')..createSync(recursive: true);
      final p = _mbtiles(src, name, {'name': name, 'format': 'png', 'version': '2026.12.20'}, tile: _pngHead);
      return OfflineMapService.instance.installFromFile(p, displayName: name);
    }

    test('removeSuperseded: deletes the replaced (inactive) map and its sidecars, returns the bytes; '
        'never the active map', () async {
      final svc = OfflineMapService.instance;
      final old = await install('old.mbtiles');
      final neu = await install('new.mbtiles'); // the update: now active
      final oldPath = svc.pathOf(old)!;
      File('$oldPath-wal').writeAsBytesSync(List.filled(100, 1));
      final bytes = File(oldPath).lengthSync() + 100;
      expect(await svc.removeSuperseded(neu.fileName, keep: old.fileName), isNull, reason: 'the active map stays');
      expect(await svc.removeSuperseded(old.fileName, keep: 'map_unknown.mbtiles'), isNull,
          reason: 'the replacement is not installed');
      expect(File(oldPath).existsSync(), isTrue);

      expect(await svc.removeSuperseded(old.fileName, keep: neu.fileName), bytes);
      expect(File(oldPath).existsSync(), isFalse);
      expect(File('$oldPath-wal').existsSync(), isFalse);
      expect(svc.maps.map((m) => m.fileName), [neu.fileName]);
      expect(svc.info?.fileName, neu.fileName);
      expect((GetStorage().read<List>('offline_maps'))!.length, 1);
      expect(await svc.removeSuperseded(old.fileName, keep: neu.fileName), isNull, reason: 'already gone');
    });

    test('removeSuperseded with the old map open on a map screen: listed off at once, deleted on close', () async {
      final svc = OfflineMapService.instance;
      final old = await install('old.mbtiles');
      final tiles = svc.buildTiles()!; // a map screen shows the old map
      expect(svc.isOpen(old.fileName), isTrue);
      final neu = await install('new.mbtiles');
      final oldPath = svc.pathOf(old)!;
      expect(await svc.removeSuperseded(old.fileName, keep: neu.fileName), isNotNull);
      expect(svc.maps.map((m) => m.fileName), [neu.fileName]);
      expect(File(oldPath).existsSync(), isTrue, reason: 'still read by the open screen');
      tiles.provider.dispose(); // the screen switches / closes
      expect(svc.isOpen(old.fileName), isFalse);
      expect(File(oldPath).existsSync(), isFalse, reason: 'deleted once closed');
      tiles.provider.dispose(); // a second dispose is harmless
    });

    test('metadata repair runs once per file version (path + size + mtime stamp), not every launch', () async {
      final svc = OfflineMapService.instance;
      final m = await install('m.mbtiles'); // repaired during install, stamped
      svc.resetForTest(); // app restart
      await svc.ensureLoaded();
      expect(svc.repairRuns, 0, reason: 'stamped at install');

      // A map listed by an older version (no stamp): repaired once, then not again.
      await GetStorage().remove('offline_map_repaired');
      svc.resetForTest();
      await svc.ensureLoaded();
      expect(svc.repairRuns, 1);
      svc.resetForTest();
      await svc.ensureLoaded();
      expect(svc.repairRuns, 0);

      // The file changed (another size / mtime): checked again.
      final f = File(svc.pathOf(m)!);
      f.setLastModifiedSync(DateTime(2020));
      svc.resetForTest();
      await svc.ensureLoaded();
      expect(svc.repairRuns, 1);
      expect(OfflineMapService.fileStamp(f.path), isNotNull);
      expect(OfflineMapService.fileStamp('${f.path}.missing'), isNull);
    });

    test('T8: import reports NO_SPACE from the picker and leaves no temp file', () async {
      const ch = MethodChannel('qth_helper/file_picker');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(ch, (call) async {
        expect(call.method, 'pickFileToPath');
        File(call.arguments['dest'] as String).writeAsStringSync('partial');
        throw PlatformException(code: 'NO_SPACE', message: 'Not enough free storage');
      });
      addTearDown(() => messenger.setMockMethodCallHandler(ch, null));
      await expectLater(OfflineMapService.instance.import(),
          throwsA(isA<OfflineMapException>().having((e) => e.message, 'm', contains('Not enough free storage'))));
      expect(File('${mapDir.path}/import.tmp').existsSync(), isFalse);

      messenger.setMockMethodCallHandler(ch, (call) async => null); // user cancelled
      expect(await OfflineMapService.instance.import(), isNull);
    });
  });
}
