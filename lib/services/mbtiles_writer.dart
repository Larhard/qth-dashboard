import 'dart:typed_data';

// Transitive dependency of flutter_map_mbtiles (mbtiles → sqlite3), already a
// direct dependency for offline_map_service. PHONE-ONLY (dart:ffi).
import 'package:sqlite3/sqlite3.dart';

import '../models/map_catalog.dart' show MapBounds;

/// Writes a raster MBTiles 1.3 file: `metadata(name, value)` and
/// `tiles(zoom_level, tile_column, tile_row, tile_data)` with a unique index.
///
/// Callers use XYZ numbering (y = 0 at the north, as tile servers do); rows are
/// stored TMS-flipped (`tile_row = 2^z − 1 − y`) as the MBTiles spec requires.
///
/// Re-opening an existing file keeps its tiles, so an interrupted download
/// resumes by skipping the tiles already present ([has] / [existing]).
class MbtilesWriter {
  final Database _db;
  late final PreparedStatement _put;
  late final PreparedStatement _has;
  int _pending = 0;
  final int batch;

  MbtilesWriter._(this._db, this.batch) {
    _db.execute('CREATE TABLE IF NOT EXISTS metadata (name TEXT, value TEXT)');
    _db.execute('CREATE UNIQUE INDEX IF NOT EXISTS metadata_name ON metadata (name)');
    _db.execute('CREATE TABLE IF NOT EXISTS tiles '
        '(zoom_level INTEGER, tile_column INTEGER, tile_row INTEGER, tile_data BLOB)');
    _db.execute('CREATE UNIQUE INDEX IF NOT EXISTS tile_index ON tiles (zoom_level, tile_column, tile_row)');
    _put = _db.prepare('INSERT OR REPLACE INTO tiles VALUES (?, ?, ?, ?)');
    _has = _db.prepare('SELECT 1 FROM tiles WHERE zoom_level = ? AND tile_column = ? AND tile_row = ?');
  }

  /// Opens (creating if needed) the file at [path]. Tiles are committed every
  /// [batch] writes (one fsync per batch, not per tile).
  factory MbtilesWriter.open(String path, {int batch = 50}) => MbtilesWriter._(sqlite3.open(path), batch);

  /// TMS row for XYZ [y] at zoom [z].
  static int tmsRow(int z, int y) => (1 << z) - 1 - y;

  /// Replaces the metadata table with the standard raster keys.
  void writeMetadata({
    required String name,
    required String format,
    required MapBounds bounds,
    required int minZoom,
    required int maxZoom,
    required String attribution,
    String description = '',
  }) {
    final c = bounds;
    final meta = {
      'name': name,
      'format': format,
      'type': 'baselayer',
      'version': '1',
      'bounds': c.toCsv(),
      'center': '${(c.west + c.east) / 2},${(c.south + c.north) / 2},$maxZoom',
      'minzoom': '$minZoom',
      'maxzoom': '$maxZoom',
      'attribution': attribution,
      'description': description,
    };
    _flush();
    _db.execute('BEGIN');
    final st = _db.prepare('INSERT OR REPLACE INTO metadata (name, value) VALUES (?, ?)');
    meta.forEach((k, v) => st.execute([k, v]));
    st.close();
    _db.execute('COMMIT');
  }

  bool has(int z, int x, int y) => _has.select([z, x, tmsRow(z, y)]).isNotEmpty;

  /// XYZ keys (`z/x/y`) of every stored tile — read once when resuming.
  Set<String> existing() => {
        for (final r in _db.select('SELECT zoom_level AS z, tile_column AS x, tile_row AS r FROM tiles'))
          '${r['z']}/${r['x']}/${tmsRow(r['z'] as int, r['r'] as int)}',
      };

  int get tileCount => _db.select('SELECT COUNT(*) AS n FROM tiles').first['n'] as int;

  void put(int z, int x, int y, Uint8List data) {
    if (_pending == 0) _db.execute('BEGIN');
    _put.execute([z, x, tmsRow(z, y), data]);
    if (++_pending >= batch) _flush();
  }

  void _flush() {
    if (_pending == 0) return;
    _db.execute('COMMIT');
    _pending = 0;
  }

  /// Commits pending tiles and closes the file.
  void close() {
    _flush();
    _put.close();
    _has.close();
    _db.close();
  }
}
