/// Persistent LRU cache of online map tiles (phone only): one SQLite file.
///
/// PHONE-ONLY: imports sqlite3 (dart:ffi). Reached only through
/// `platform_tile_cache.dart`'s conditional import, never from the web
/// planner's import graph. Synchronous by design: it runs inside the tile
/// cache worker isolate (`tile_cache_io.dart`), never on the UI isolate.
///
/// Why an indexed `last_access` column and not a splay tree: a splay tree
/// moves recently used keys to the root, so it adapts to the access pattern —
/// but only in memory; its order is lost when the app stops, and rebuilding it
/// means reading every row. The B-tree index on `last_access` keeps the same
/// "least recently used first" order on disk: finding the oldest tile is
/// O(log n), eviction walks the index from its oldest end, and the order
/// survives restarts. Reads only touch an in-memory map of pending access
/// times; they are written in one batched UPDATE ([flushAccess]).
///
/// Size bookkeeping: per-source byte and tile counters live in the small
/// `sources` table and are updated in the same transaction as every insert /
/// replace / delete, so the total is always exact and never needs a scan of
/// the tile rows (whose blobs would make a scan read the whole file).
///
/// Keys: (source, z, x, y) where source is the tile server's host (one URL
/// template per host in this app). Reading or storing a tile also marks its
/// ancestors ([TileCacheTuning.ancestorLevels] levels up: all of them, to z0)
/// as used — each a millisecond per level MORE recently than the tile — so an
/// ancestor is never older in the LRU order than any descendant that uses
/// it: eviction drops deep tiles first and keeps the few low-zoom tiles that
/// zooming out (and the missing-tile fallback) of a still-used area need.
library;

import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import '../../config/tuning.dart';
import 'tile_cache_backend.dart';

export 'tile_cache_backend.dart' show SourceUsage, StoredTile, TileFallback, TileKey;

class TileCacheStore {
  final Database _db;
  final int Function() _now;
  final int _ancestorLevels;

  /// Access times not yet written, keyed `source|z|x|y`.
  final Map<String, (TileKey, int)> _pendingAccess = {};

  late final PreparedStatement _get;
  late final PreparedStatement _has;
  late final PreparedStatement _metaOf;
  late final PreparedStatement _touchMetaKeep;
  late final PreparedStatement _find;
  late final PreparedStatement _insert;
  late final PreparedStatement _replace;
  late final PreparedStatement _replaceKeep;
  late final PreparedStatement _childMax;
  late final PreparedStatement _lruAccess;
  late final PreparedStatement _touchMeta;
  late final PreparedStatement _touch;
  late final PreparedStatement _addSource;
  late final PreparedStatement _lru;
  late final PreparedStatement _delete;

  int _cap = TileCacheTuning.defaultCapBytes;
  int _total = 0;

  TileCacheStore._(this._db, int Function()? clock, int? ancestorLevels)
      : _now = clock ?? _wallClock,
        _ancestorLevels = ancestorLevels ?? TileCacheTuning.ancestorLevels {
    _db.execute('PRAGMA busy_timeout = 3000'); // a closing worker may still hold the file
    _db.execute('PRAGMA auto_vacuum = INCREMENTAL'); // only effective on a new file
    _db.execute('PRAGMA journal_mode = WAL');
    _db.execute('PRAGMA synchronous = NORMAL');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS tiles (
        id INTEGER PRIMARY KEY,
        source TEXT NOT NULL,
        z INTEGER NOT NULL,
        x INTEGER NOT NULL,
        y INTEGER NOT NULL,
        size INTEGER NOT NULL,
        last_access INTEGER NOT NULL,
        stale_at INTEGER NOT NULL,
        last_modified INTEGER,
        etag TEXT,
        bytes BLOB NOT NULL,
        UNIQUE (source, z, x, y)
      )''');
    _db.execute('CREATE INDEX IF NOT EXISTS tiles_lru ON tiles (last_access)');
    _db.execute(
        'CREATE TABLE IF NOT EXISTS sources (source TEXT PRIMARY KEY, bytes INTEGER NOT NULL, tiles INTEGER NOT NULL)');
    _db.execute('CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value INTEGER NOT NULL)');
    final cap = _db.select("SELECT value FROM meta WHERE key = 'cap'");
    if (cap.isNotEmpty) _cap = cap.first.columnAt(0) as int;
    _total = _db.select('SELECT COALESCE(SUM(bytes), 0) FROM sources').first.columnAt(0) as int;

    const where = 'source = ? AND z = ? AND x = ? AND y = ?';
    _get = _db.prepare('SELECT stale_at, last_modified, etag, bytes FROM tiles WHERE $where');
    _has = _db.prepare('SELECT stale_at FROM tiles WHERE $where');
    _metaOf = _db.prepare('SELECT stale_at, last_modified, etag FROM tiles WHERE $where');
    _touchMetaKeep = _db.prepare('UPDATE tiles SET stale_at = ?, '
        'last_modified = COALESCE(?, last_modified), etag = COALESCE(?, etag) WHERE id = ?');
    _find = _db.prepare('SELECT id, size FROM tiles WHERE $where');
    _insert = _db.prepare('INSERT INTO tiles (source, z, x, y, size, last_access, stale_at, last_modified, etag, bytes) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)');
    _replace = _db.prepare('UPDATE tiles SET size = ?, last_access = ?, stale_at = ?, last_modified = ?, '
        'etag = ?, bytes = ? WHERE id = ?');
    _replaceKeep = _db.prepare('UPDATE tiles SET size = ?, stale_at = ?, last_modified = ?, '
        'etag = ?, bytes = ? WHERE id = ?');
    _childMax = _db.prepare('SELECT MAX(last_access) FROM tiles '
        'WHERE source = ? AND z = ? AND x BETWEEN ? AND ? AND y BETWEEN ? AND ?');
    _lruAccess = _db.prepare('SELECT size, last_access FROM tiles ORDER BY last_access, id');
    _touchMeta = _db.prepare('UPDATE tiles SET last_access = ?, stale_at = ?, '
        'last_modified = COALESCE(?, last_modified), etag = COALESCE(?, etag) WHERE id = ?');
    _touch = _db.prepare('UPDATE tiles SET last_access = MAX(last_access, ?) WHERE $where');
    _addSource = _db.prepare('INSERT INTO sources (source, bytes, tiles) VALUES (?, ?, ?) '
        'ON CONFLICT(source) DO UPDATE SET bytes = bytes + excluded.bytes, tiles = tiles + excluded.tiles');
    _lru = _db.prepare('SELECT id, source, size FROM tiles ORDER BY last_access, id LIMIT ?');
    _delete = _db.prepare('DELETE FROM tiles WHERE id = ?');
  }

  static int _wallClock() => DateTime.now().millisecondsSinceEpoch;

  /// Opens (creating if needed) the cache file at [path].
  factory TileCacheStore.open(String path, {int Function()? clock, int? ancestorLevels}) =>
      TileCacheStore._(sqlite3.open(path), clock, ancestorLevels);

  /// A throw-away cache (tests).
  factory TileCacheStore.inMemory({int Function()? clock, int? ancestorLevels}) =>
      TileCacheStore._(sqlite3.openInMemory(), clock, ancestorLevels);

  /// Size limit in bytes; 0 = the cache is off (nothing is stored).
  int get capBytes => _cap;

  /// Bytes of tile data stored (exact; from the per-source counters).
  int get totalBytes => _total;

  /// Tiles whose access time is waiting for [flushAccess] (incl. ancestors).
  int get pendingAccessCount => _pendingAccess.length;

  static String _k(TileKey k) => '${k.source}|${k.z}|${k.x}|${k.y}';

  void _mark(TileKey k, int t) {
    final id = _k(k);
    final prev = _pendingAccess[id];
    if (prev == null || prev.$2 < t) _pendingAccess[id] = (k, t);
    _markAncestors(k, t);
  }

  void _markAncestors(TileKey k, int t) {
    for (var d = 1; d <= _ancestorLevels && k.z - d >= 0; d++) {
      final a = (source: k.source, z: k.z - d, x: k.x >> d, y: k.y >> d);
      final id = _k(a);
      final at = t + d; // above its descendants in the LRU order
      final prev = _pendingAccess[id];
      if (prev == null || prev.$2 < at) _pendingAccess[id] = (a, at);
    }
  }

  /// The tile at [k], or null. With [touch] the access (and that of its
  /// ancestors) is recorded in memory — no write until [flushAccess].
  StoredTile? get(TileKey k, {bool touch = true}) {
    final r = _get.select([k.source, k.z, k.x, k.y]);
    if (r.isEmpty) return null;
    final row = r.first;
    if (touch) _mark(k, _now());
    return StoredTile(
      staleAtMs: row.columnAt(0) as int,
      lastModifiedMs: row.columnAt(1) as int?,
      etag: row.columnAt(2) as String?,
      bytes: row.columnAt(3) as Uint8List,
    );
  }

  /// Stale-at time of the tile at [k] (no bytes read), or null when absent.
  int? staleAt(TileKey k) {
    final r = _has.select([k.source, k.z, k.x, k.y]);
    return r.isEmpty ? null : r.first.columnAt(0) as int;
  }

  /// Stale-at time and validators of the tile at [k] (no bytes read, no
  /// access recorded), or null when absent.
  TileMeta? meta(TileKey k) {
    final r = _metaOf.select([k.source, k.z, k.x, k.y]);
    if (r.isEmpty) return null;
    final row = r.first;
    return (staleAtMs: row.columnAt(0) as int, lastModifiedMs: row.columnAt(1) as int?, etag: row.columnAt(2) as String?);
  }

  /// Nearest (highest-zoom) cached ancestor of [k] at most [levels] up that
  /// may still be shown ([staleTileUsable]), or null. Reads only the stale-at
  /// column per level and the bytes of the one it picks.
  (int dz, StoredTile tile)? nearestAncestor(TileKey k, int levels) {
    final now = _now();
    for (var d = 1; d <= levels && k.z - d >= 0; d++) {
      final a = (source: k.source, z: k.z - d, x: k.x >> d, y: k.y >> d);
      final staleAt = this.staleAt(a);
      if (staleAt == null || !staleTileUsable(k.source, staleAt, now)) continue;
      final t = get(a, touch: false);
      if (t != null) return (d, t);
    }
    return null;
  }

  /// The cached children of [k] at z+1, as (dx, dy) quadrant → tile.
  Map<(int, int), StoredTile> children(TileKey k) {
    final out = <(int, int), StoredTile>{};
    for (var dy = 0; dy < 2; dy++) {
      for (var dx = 0; dx < 2; dx++) {
        final t = get((source: k.source, z: k.z + 1, x: k.x * 2 + dx, y: k.y * 2 + dy), touch: false);
        if (t != null) out[(dx, dy)] = t;
      }
    }
    return out;
  }

  /// What the missing-tile fallback can draw [k] from.
  TileFallback fallback(TileKey k, int levels) {
    final a = nearestAncestor(k, levels);
    return TileFallback(dz: a?.$1 ?? 0, ancestor: a?.$2, children: children(k));
  }

  /// Stores or refreshes the tile at [k]. Without [bytes] (a 304 answer)
  /// only the metadata of an existing tile is updated (a missing tile is
  /// ignored); null [lastModifiedMs] / [etag] keep the stored ones. Evicts the
  /// least recently used tiles when the cap is exceeded. No-op when off.
  ///
  /// [preload] (a tile fetched ahead of viewing): not marked as used. A new
  /// one gets [preloadAccessAt] — or, when it has cached children, their
  /// newest access + 1 (and its ancestors are marked above that), so an
  /// ancestor is never older than its descendants; a re-fetched one keeps
  /// its access time.
  void put(
    TileKey k, {
    required int staleAtMs,
    int? lastModifiedMs,
    String? etag,
    Uint8List? bytes,
    bool preload = false,
  }) {
    if (_cap <= 0) return;
    final now = _now();
    if (bytes != null && !preload) _markAncestors(k, now);
    _db.execute('BEGIN');
    try {
      final found = _find.select([k.source, k.z, k.x, k.y]);
      if (bytes == null) {
        if (found.isNotEmpty) {
          // A preload's 304 keeps the access time (not viewed).
          preload
              ? _touchMetaKeep.execute([staleAtMs, lastModifiedMs, etag, found.first.columnAt(0)])
              : _touchMeta.execute([now, staleAtMs, lastModifiedMs, etag, found.first.columnAt(0)]);
        }
      } else if (found.isEmpty) {
        final access = preload ? _preloadAccess(k, now) : now;
        _insert.execute([k.source, k.z, k.x, k.y, bytes.length, access, staleAtMs, lastModifiedMs, etag, bytes]);
        _addSource.execute([k.source, bytes.length, 1]);
        _total += bytes.length;
      } else {
        final oldSize = found.first.columnAt(1) as int;
        if (preload) {
          _replaceKeep.execute([bytes.length, staleAtMs, lastModifiedMs, etag, bytes, found.first.columnAt(0)]);
        } else {
          _replace.execute([bytes.length, now, staleAtMs, lastModifiedMs, etag, bytes, found.first.columnAt(0)]);
        }
        _addSource.execute([k.source, bytes.length - oldSize, 0]);
        _total += bytes.length - oldSize;
      }
      // After the insert: a read of a descendant marked this tile (and its
      // ancestors) before it existed — those marks now land.
      _writePendingAccess();
      _db.execute('COMMIT');
    } catch (_) {
      _rollback();
      rethrow;
    }
    if (_total > _cap) trimTo(_target(_cap));
  }

  static int _target(int cap) => (cap * TileCacheTuning.trimToFraction).floor();

  /// Access time of a new preloaded tile: [preloadAccessAt], or above its
  /// cached children (stored or pending) — then its ancestors are marked
  /// above it too (written with this put).
  int _preloadAccess(TileKey k, int now) {
    final base = preloadAccessAt(now);
    final r = _childMax.select([k.source, k.z + 1, k.x * 2, k.x * 2 + 1, k.y * 2, k.y * 2 + 1]);
    var child = r.isEmpty ? null : r.first.columnAt(0) as int?;
    for (var dy = 0; dy < 2; dy++) {
      for (var dx = 0; dx < 2; dx++) {
        final p = _pendingAccess[_k((source: k.source, z: k.z + 1, x: k.x * 2 + dx, y: k.y * 2 + dy))];
        if (p != null && (child == null || p.$2 > child)) child = p.$2;
      }
    }
    if (child == null || child + 1 <= base) return base;
    _markAncestors(k, child + 1);
    return child + 1;
  }

  /// The cap guard for preloading: whether [incomingBytes] more fit without
  /// evicting a tile [usedRecently]. Over the cap, eviction deletes the
  /// least recently used tiles down to 90 %; this looks at the tiles that
  /// would go (walking the LRU index from its oldest end; ~10 % of the cap,
  /// a few hundred index entries, in the worker isolate).
  bool preloadRoom(int incomingBytes) {
    if (_cap <= 0) return false;
    if (_total + incomingBytes <= _cap) return true;
    flushAccess(); // eviction would see the current reads
    final now = _now();
    return !oldestAccess(_total + incomingBytes - _target(_cap)).any((a) => usedRecently(a, now));
  }

  /// Access times of the least recently used tiles (LRU order) that add up
  /// to [bytes] — what eviction of that much would delete.
  List<int> oldestAccess(int bytes) {
    final out = <int>[];
    var sum = 0;
    final cur = _lruAccess.selectCursor();
    try {
      while (sum < bytes && cur.moveNext()) {
        sum += cur.current.columnAt(0) as int;
        out.add(cur.current.columnAt(1) as int);
      }
    } finally {
      _lruAccess.reset(); // ends the read
    }
    return out;
  }

  /// Writes the pending access times in one transaction.
  void flushAccess() {
    if (_pendingAccess.isEmpty) return;
    _db.execute('BEGIN');
    try {
      _writePendingAccess();
      _db.execute('COMMIT');
    } catch (_) {
      _rollback();
      rethrow;
    }
  }

  void _writePendingAccess() {
    for (final (k, t) in _pendingAccess.values) {
      _touch.execute([t, k.source, k.z, k.x, k.y]);
    }
    _pendingAccess.clear();
  }

  /// Deletes least recently used tiles until at most [targetBytes] remain
  /// (one transaction). Returns the number of tiles removed.
  int trimTo(int targetBytes) {
    if (_total <= targetBytes) return 0;
    var removed = 0;
    _db.execute('BEGIN');
    try {
      _writePendingAccess();
      final freed = <String, List<int>>{}; // source → [bytes, tiles]
      var total = _total;
      while (total > targetBytes) {
        // Oldest first via the index; deleted rows leave it, so no OFFSET.
        final r = _lru.select([TileCacheTuning.trimChunk]);
        if (r.isEmpty) break;
        for (final row in r) {
          if (total <= targetBytes) break;
          final size = row.columnAt(2) as int;
          _delete.execute([row.columnAt(0)]);
          final f = freed.putIfAbsent(row.columnAt(1) as String, () => [0, 0]);
          f[0] += size;
          f[1]++;
          total -= size;
          removed++;
        }
      }
      freed.forEach((s, f) => _addSource.execute([s, -f[0], -f[1]]));
      _db.execute('DELETE FROM sources WHERE tiles <= 0');
      _db.execute('COMMIT');
      _total = total;
    } catch (_) {
      _rollback();
      rethrow;
    }
    return removed;
  }

  /// Sets the cap (0 = off), stores it and trims at once if over it.
  void setCap(int bytes) {
    _cap = bytes < 0 ? 0 : bytes;
    _db.execute("INSERT OR REPLACE INTO meta (key, value) VALUES ('cap', ?)", [_cap]);
    if (_cap == 0) {
      clear();
    } else if (_total > _cap) {
      trimTo(_target(_cap));
      _shrinkFile();
    }
  }

  /// Removes every tile and gives the space back to the file system.
  void clear() {
    _pendingAccess.clear();
    _db.execute('BEGIN');
    try {
      _db.execute('DELETE FROM tiles');
      _db.execute('DELETE FROM sources');
      _db.execute('COMMIT');
    } catch (_) {
      _rollback();
      rethrow;
    }
    _total = 0;
    _shrinkFile();
  }

  void _shrinkFile() {
    _db.execute('PRAGMA incremental_vacuum');
    _db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
  }

  /// Usage per source, largest first (a few rows; no scan of the tiles).
  Map<String, SourceUsage> usage() => {
        for (final r in _db.select('SELECT source, bytes, tiles FROM sources WHERE tiles > 0 ORDER BY bytes DESC'))
          r.columnAt(0) as String: SourceUsage(r.columnAt(1) as int, r.columnAt(2) as int),
      };

  /// Sum of the stored tile sizes counted from the rows (tests / checks only:
  /// walks the whole table).
  int debugScanBytes() => _db.select('SELECT COALESCE(SUM(size), 0) FROM tiles').first.columnAt(0) as int;

  /// Stored last-access time of [k] (tests).
  int? debugLastAccess(TileKey k) {
    final r = _db.select('SELECT last_access FROM tiles WHERE source = ? AND z = ? AND x = ? AND y = ?',
        [k.source, k.z, k.x, k.y]);
    return r.isEmpty ? null : r.first.columnAt(0) as int;
  }

  void _rollback() {
    if (!_db.autocommit) _db.execute('ROLLBACK');
  }

  /// Writes pending access times and closes the file.
  void close() {
    try {
      flushAccess();
    } finally {
      for (final s in [
        _get, _has, _metaOf, _touchMetaKeep, _find, _insert, _replace, _replaceKeep, _childMax, _lruAccess, //
        _touchMeta, _touch, _addSource, _lru, _delete,
      ]) {
        s.close();
      }
      _db.close();
    }
  }
}
