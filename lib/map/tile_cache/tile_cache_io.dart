/// The phone's persistent online-tile cache: a [TileCacheStore] (SQLite)
/// owned by a worker isolate, so no database read, write or eviction runs on
/// the UI isolate.
///
/// PHONE-ONLY (dart:io, dart:isolate, sqlite3, path_provider). Reached through
/// `platform_tile_cache.dart`'s conditional import only.
///
/// Lifecycle (battery): nothing runs until a map with an online layer loads
/// its first tile. The worker is spawned then and closed when the last user
/// (map tile provider / Settings) releases it; closing writes the pending
/// read times. While open, the worker arms ONE one-shot flush timer after the
/// first unwritten read ([TileCacheTuning.accessFlushDelay]) — no periodic
/// timer, nothing on the dashboard.
///
/// Files: `<app support>/tile_cache.sqlite` (+ `-wal`, `-shm`). The app-support
/// directory survives restarts and is not cleared by the OS under storage
/// pressure (unlike the cache directory). On open, flutter_map's old built-in
/// cache directory `<app cache>/fm_cache` (used up to 1.11) is deleted once,
/// so the space is not used twice.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../config/tuning.dart';
import 'tile_cache_backend.dart';
import 'tile_cache_store.dart';

export 'tile_cache_backend.dart' show SourceUsage, TileCacheStats;

/// The platform cache (see `platform_tile_cache.dart`).
TileCacheBackend? platformTileCache() => TileCache.instance;

/// The same cache for the Settings dialog.
TileCacheAdmin? platformTileCacheAdmin() => TileCache.instance;

/// Name of flutter_map's built-in cache directory in the app cache directory.
const legacyCacheDirName = 'fm_cache';

class TileCache implements TileCacheBackend, TileCacheAdmin {
  /// The app's cache (paths from path_provider on first use).
  static final TileCache instance = TileCache._(null, null, TileCacheTuning.accessFlushDelay);

  /// A cache in explicit files (tests).
  TileCache.forPaths({required String dbPath, String? legacyDir, Duration flushDelay = TileCacheTuning.accessFlushDelay})
      : this._(dbPath, legacyDir, flushDelay);

  TileCache._(this._dbPath, this._legacyDir, this._flushDelay);

  String? _dbPath;
  String? _legacyDir;
  final Duration _flushDelay;

  int _refs = 0;
  Future<_Conn?>? _conn;
  bool _unavailable = false;

  /// Workers started so far (tests: lifecycle).
  @visibleForTesting
  int spawnCount = 0;

  /// Users holding the cache open.
  int get refs => _refs;

  @override
  bool get conditionalRequests => true;

  @override
  bool cachesHost(String host) => true;

  @override
  void acquire() => _refs++;

  @override
  void release() {
    if (_refs == 0) return;
    if (--_refs == 0) _close();
  }

  void _close() {
    final c = _conn;
    _conn = null;
    if (c != null) _closing = c.then((conn) => conn?.close());
  }

  /// The previous worker's close (a new worker waits for it: one writer).
  Future<void>? _closing;

  Future<_Conn?> _open() => _conn ??= _spawn();

  Future<_Conn?> _spawn() async {
    if (_unavailable) return null;
    await _closing;
    try {
      if (_dbPath == null) {
        final support = await getApplicationSupportDirectory();
        await support.create(recursive: true);
        _dbPath = '${support.path}${Platform.pathSeparator}tile_cache.sqlite';
        try {
          final cache = await getApplicationCacheDirectory();
          _legacyDir = '${cache.path}${Platform.pathSeparator}$legacyCacheDirName';
        } catch (_) {}
      }
      spawnCount++;
      return await _Conn.spawn(_dbPath!, _legacyDir, _flushDelay);
    } catch (e) {
      // No path provider (tests) or a broken file system: run without cache.
      debugPrint('tile cache unavailable: $e');
      _unavailable = true;
      return null;
    }
  }

  /// Without a user (refs 0) nothing is opened: a late call after the last
  /// map closed must not start a worker that nobody closes.
  Future<T?> _call<T>(String op, [Object? arg]) async {
    if (_refs == 0) return null;
    final c = await _open();
    if (c == null) return null;
    return await c.call(op, arg) as T?;
  }

  /// Runs [body] with the cache held open (Settings).
  Future<T> _held<T>(Future<T> Function() body) async {
    acquire();
    try {
      return await body();
    } finally {
      release();
    }
  }

  @override
  Future<StoredTile?> get(TileKey key) => _call<StoredTile>('get', key);

  @override
  Future<int?> staleAt(TileKey key) => _call<int>('staleAt', key);

  @override
  Future<TileMeta?> meta(TileKey key) => _call<TileMeta>('meta', key);

  @override
  Future<TileFallback> fallback(TileKey key, int levels) async =>
      await _call<TileFallback>('fallback', (key, levels)) ?? const TileFallback();

  @override
  void put(TileKey key,
      {required int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes, bool preload = false}) {
    if (_refs == 0) return;
    _open().then((c) => c?.send('put', (key, staleAtMs, lastModifiedMs, etag, bytes, preload)));
  }

  @override
  Future<bool> preloadRoom(int incomingBytes) async => await _call<bool>('preloadRoom', incomingBytes) ?? false;

  /// Writes pending read times now.
  Future<void> flush() => _call<void>('flush');

  @override
  Future<TileCacheStats?> stats() => _held(() => _call<TileCacheStats>('stats'));

  @override
  Future<TileCacheStats?> setCap(int bytes) => _held(() => _call<TileCacheStats>('setCap', bytes));

  @override
  Future<TileCacheStats?> clear() => _held(() => _call<TileCacheStats>('clear'));
}

/// Main-isolate end of one worker.
class _Conn {
  final SendPort _to;
  final ReceivePort _from;
  final Map<int, Completer<Object?>> _waiting = {};
  int _next = 0;
  bool _closing = false;

  _Conn(this._to, this._from);

  static Future<_Conn> spawn(String dbPath, String? legacyDir, Duration flushDelay) async {
    final from = ReceivePort('tile cache');
    final first = Completer<SendPort>();
    late final _Conn conn;
    from.listen((m) {
      if (m is SendPort) {
        first.complete(m);
      } else if (m is String && !first.isCompleted) {
        first.completeError(StateError(m)); // the worker could not open the file
      } else if (m is (int, Object?, String?)) {
        conn._reply(m);
      }
    });
    try {
      await Isolate.spawn(_workerMain, (from.sendPort, dbPath, legacyDir, flushDelay.inMilliseconds),
          debugName: 'tile cache', errorsAreFatal: false);
      conn = _Conn(await first.future, from);
    } catch (_) {
      from.close();
      rethrow;
    }
    return conn;
  }

  void _reply((int, Object?, String?) m) {
    final c = _waiting.remove(m.$1);
    if (c == null) return;
    if (m.$3 != null) {
      c.completeError(StateError(m.$3!));
    } else {
      c.complete(m.$2);
    }
    if (_closing && _waiting.isEmpty) _from.close();
  }

  void send(String op, Object? arg) => _to.send((-1, op, arg));

  Future<Object?> call(String op, Object? arg) {
    final id = _next++;
    final c = Completer<Object?>();
    _waiting[id] = c;
    _to.send((id, op, arg));
    return c.future.catchError((Object e) {
      debugPrint('tile cache $op failed: $e');
      return null;
    });
  }

  /// Completes when the worker has written everything and closed the file.
  Future<void> close() {
    _closing = true;
    final id = _next++;
    final done = Completer<Object?>();
    _waiting[id] = done;
    _to.send((id, 'close', null));
    return done.future.then((_) {}, onError: (_) {});
  }
}

void _workerMain((SendPort, String, String?, int) args) {
  final (reply, dbPath, legacyDir, flushMs) = args;
  if (legacyDir != null) {
    try {
      final d = Directory(legacyDir);
      if (d.existsSync()) d.deleteSync(recursive: true);
    } catch (_) {}
  }
  final TileCacheStore store;
  try {
    store = TileCacheStore.open(dbPath);
  } catch (e) {
    Isolate.exit(reply, 'open failed: $e');
  }
  Timer? flushTimer;
  void armFlush() {
    if (flushTimer != null || store.pendingAccessCount == 0) return;
    flushTimer = Timer(Duration(milliseconds: flushMs), () {
      flushTimer = null;
      try {
        store.flushAccess();
      } catch (_) {}
    });
  }

  TileCacheStats stats() => TileCacheStats(store.capBytes, store.totalBytes, store.usage());

  final port = ReceivePort();
  reply.send(port.sendPort);
  port.listen((m) {
    final (id, op, arg) = m as (int, String, Object?);
    Object? result;
    String? error;
    try {
      switch (op) {
        case 'get':
          result = store.get(arg as TileKey);
          armFlush();
        case 'staleAt':
          result = store.staleAt(arg as TileKey);
        case 'meta':
          result = store.meta(arg as TileKey);
        case 'fallback':
          final (k, levels) = arg as (TileKey, int);
          result = store.fallback(k, levels);
        case 'put':
          final (k, staleAt, lastModified, etag, bytes, preload) =
              arg as (TileKey, int, int?, String?, Uint8List?, bool);
          store.put(k, staleAtMs: staleAt, lastModifiedMs: lastModified, etag: etag, bytes: bytes, preload: preload);
        case 'preloadRoom':
          result = store.preloadRoom(arg as int);
        case 'flush':
          flushTimer?.cancel();
          flushTimer = null;
          store.flushAccess();
        case 'stats':
          result = stats();
        case 'setCap':
          store.setCap(arg as int);
          result = stats();
        case 'clear':
          store.clear();
          result = stats();
        case 'close':
          flushTimer?.cancel();
          store.close();
          port.close();
          reply.send((id, null, null));
          Isolate.exit();
      }
    } catch (e) {
      error = '$e';
    }
    if (id >= 0) reply.send((id, result, error));
  });
}
