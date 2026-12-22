// Regression: our region maps stored `version` as a date ("2026.12.20");
// package:mbtiles (the map layer) throws on it, so the installed map could not
// be shown and "Offline map file" vanished from the layer menu (2026-12-22).
import 'dart:io';

import 'package:flutter_map_mbtiles/flutter_map_mbtiles.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/services/offline_map_service.dart';
import 'package:sqlite3/sqlite3.dart';

String _make(Directory dir, Map<String, String> meta, {String name = 'm.mbtiles'}) {
  final path = '${dir.path}/$name';
  final db = sqlite3.open(path);
  db.execute('CREATE TABLE metadata (name text PRIMARY KEY, value text)');
  db.execute('CREATE TABLE tiles (zoom_level integer, tile_column integer, tile_row integer, tile_data blob)');
  db.execute('INSERT INTO tiles VALUES (0, 0, 0, ?)', [
    [0xff, 0xd8, 0xff, 0xe0]
  ]);
  for (final e in meta.entries) {
    db.execute('INSERT INTO metadata VALUES (?, ?)', [e.key, e.value]);
  }
  db.close();
  return path;
}

Map<String, String> _meta(String path) {
  final db = sqlite3.open(path, mode: OpenMode.readOnly);
  try {
    return {for (final r in db.select('SELECT name, value FROM metadata')) r['name'] as String: '${r['value']}'};
  } finally {
    db.close();
  }
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('mbt_repair'));
  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows: the throwing MbTiles constructor (the original bug) leaves
      // its database handle open, so the temp file can't be deleted yet.
    }
  });

  // The metadata of dist/offline-maps/pl-country.mbtiles (catalogue region).
  const ours = {
    'name': 'Poland',
    'format': 'jpg',
    'bounds': '14.050000,49.000000,24.200000,54.900000',
    'center': '19.125000,51.950000,10',
    'minzoom': '5',
    'maxzoom': '13',
    'type': 'baselayer',
    'version': '2026.12.20',
    'scheme': 'tms',
  };

  test('date version made numeric → the map layer can open the file', () {
    final path = _make(dir, ours);
    expect(() => MbTilesTileProvider.fromPath(path: path), throwsFormatException, reason: 'the original bug');
    expect(repairMbtilesMetadata([path, 'jpg']), 1);
    expect(_meta(path)['version'], '20261220');
    final p = MbTilesTileProvider.fromPath(path: path);
    p.dispose();
    expect(repairMbtilesMetadata([path, 'jpg']), 0, reason: 'idempotent: nothing left to fix');
  });

  test('other unparsable optional values are dropped; missing name/format filled', () {
    final path = _make(dir, {
      'bounds': '1,2,3',
      'center': 'x,y,z',
      'minzoom': 'low',
      'type': 'base',
      'version': 'v-beta',
    });
    expect(repairMbtilesMetadata([path, 'png']), 7);
    final m = _meta(path);
    expect(m.keys.toSet(), {'name', 'format'});
    expect(m['format'], 'png');
    MbTilesTileProvider.fromPath(path: path).dispose();
  });

  test('a valid file is not written to', () {
    final path = _make(dir, {...ours, 'version': '1.1'});
    final before = File(path).lastModifiedSync();
    expect(repairMbtilesMetadata([path, 'jpg']), 0);
    expect(File(path).lastModifiedSync(), before);
  });
}
