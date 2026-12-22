/// The web planner's persistent LRU tile cache (S27): the same behaviour as
/// the phone's (`tile_cache_store.dart`) — cap, least-recently-used eviction,
/// batched read times, ancestors kept with the tiles that use them — over an
/// asynchronous record store ([TileRecordStore]; the browser's is IndexedDB,
/// `tile_cache_web.dart`).
///
/// Pure Dart (no Flutter, no JS interop), so the logic is tested on the VM
/// against an in-memory store (test/support/fake_tile_record_store.dart) and
/// the IndexedDB store runs the same contract in Chrome.
///
/// Threads: everything runs on the page's main thread, but the work there is
/// small — IndexedDB does its reads / writes off the main thread; the tiles a
/// zoom / pan step asks for are read in one transaction ([get]), a download
/// costs one write transaction, and the bytes are handed over without a copy.
/// Eviction runs in transactions of [TileCacheTuning.trimChunk] tiles.
///
/// Size limit: the user's cap (default 100 MB, same choices as the phone),
/// and never more than [TileCacheTuning.webQuotaFraction] of the free storage
/// the browser grants the site (navigator.storage.estimate), read on open,
/// after every [TileCacheTuning.webQuotaRecheckBytes] written and when the
/// dialog asks. A write the browser refuses (QuotaExceededError) shrinks the
/// cache instead of failing the tile.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../config/tuning.dart';
import 'tile_cache_backend.dart';

export 'tile_cache_backend.dart'
    show SourceUsage, StoredTile, TileCacheAdmin, TileCacheBackend, TileCacheStats, TileFallback, TileKey;

/// Record id of a tile: `source/z/x/y`.
String tileRecordId(TileKey k) => '${k.source}/${k.z}/${k.x}/${k.y}';

/// Storage quota of the site: [quota] and what it already uses ([usage]).
typedef StorageEstimate = ({int quota, int usage});

/// What [WebTileCache] needs from the browser's storage. Every method is one
/// atomic transaction; transactions run in the order they were started.
/// Per-source byte / tile counters are kept in the same transaction as every
/// write and delete, so totals never need a scan and stay exact when two
/// planner tabs share the cache.
abstract interface class TileRecordStore {
  /// The stored cap, or null when none was chosen yet.
  Future<int?> readCap();
  Future<void> writeCap(int capBytes);

  /// Bytes and tiles per source (a few records).
  Future<Map<String, SourceUsage>> usage();

  Future<StoredTile?> get(String id);

  /// Stale-at time without reading the bytes, or null when absent.
  Future<int?> staleAt(String id);

  /// The tiles of [ids] (null where absent), in one transaction.
  Future<List<StoredTile?>> getMany(List<String> ids);

  /// Writes the [access] times (id → ms; existing tiles only, never older),
  /// then stores the tile [id] of [source] — or, without [bytes] (a 304),
  /// refreshes the metadata of a stored one (null [lastModifiedMs] / [etag]
  /// keep the stored ones; a missing tile is ignored). [now] is its access
  /// time. Returns the total bytes stored afterwards.
  Future<int> put(
    String id,
    String source, {
    required int now,
    required int staleAtMs,
    int? lastModifiedMs,
    String? etag,
    Uint8List? bytes,
    Map<String, int> access = const {},
  });

  /// Writes access times (see [put]).
  Future<void> touch(Map<String, int> access);

  /// Deletes least recently used tiles (oldest access first, then by id)
  /// while the total exceeds [targetBytes], at most [maxRows] of them.
  /// Returns the number deleted and the total afterwards.
  Future<({int removed, int total})> evict(int targetBytes, int maxRows);

  /// Deletes every tile (the cap stays).
  Future<void> clear();
}

class WebTileCache implements TileCacheBackend, TileCacheAdmin {
  final Future<TileRecordStore?> Function() _openStore;
  final Future<StorageEstimate?> Function()? _estimate;
  final int Function() _now;
  final Duration _flushDelay;
  final int _ancestorLevels;
  final Set<String> _hosts;
  final void Function(String message)? _log;

  WebTileCache({
    required Future<TileRecordStore?> Function() openStore,
    Future<StorageEstimate?> Function()? estimate,
    int Function()? clock,
    Duration flushDelay = TileCacheTuning.accessFlushDelay,
    int? ancestorLevels,
    Set<String> hosts = TileCacheTuning.webCacheHosts,
    void Function(String message)? log,
  })  : _openStore = openStore,
        _estimate = estimate,
        _now = clock ?? _wallClock,
        _flushDelay = flushDelay,
        _ancestorLevels = ancestorLevels ?? TileCacheTuning.ancestorLevels,
        _hosts = hosts,
        _log = log;

  static int _wallClock() => DateTime.now().millisecondsSinceEpoch;

  Future<TileRecordStore?>? _store;
  int _refs = 0;
  int _cap = TileCacheTuning.defaultCapBytes;
  int _total = 0;
  int? _quotaLimit;
  int _writtenSinceEstimate = 0;
  final Map<String, int> _pending = {};
  Timer? _flushTimer;
  bool _logged = false;

  // In-flight writes / evictions (tests and [idle]).
  final Set<Future<void>> _inFlight = {};
  bool _trimming = false;
  int? _trimAgain;

  /// Users holding the cache (map tile providers).
  int get refs => _refs;

  /// Read times waiting for the next batched write (incl. ancestors).
  int get pendingAccessCount => _pending.length;

  /// Store opens so far (tests: the store is opened once).
  int openCount = 0;

  /// The size limit in force: the cap, or less when the browser's free
  /// storage is short.
  int get effectiveCapBytes => _quotaLimit == null ? _cap : math.min(_cap, _quotaLimit!);

  @override
  bool get conditionalRequests => false;

  @override
  bool cachesHost(String host) {
    final h = host.toLowerCase();
    for (final c in _hosts) {
      if (h == c || h.endsWith('.$c')) return true;
    }
    return false;
  }

  @override
  void acquire() => _refs++;

  @override
  void release() {
    if (_refs == 0) return;
    if (--_refs == 0) flush();
  }

  void _warn(Object e) {
    if (_logged) return;
    _logged = true;
    _log?.call('[tile cache] $e');
  }

  Future<TileRecordStore?> _open() => _store ??= _doOpen();

  Future<TileRecordStore?> _doOpen() async {
    try {
      openCount++;
      final s = await _openStore();
      if (s == null) return null;
      _cap = await s.readCap() ?? TileCacheTuning.defaultCapBytes;
      _total = _sum(await s.usage());
      await _readEstimate();
      return s;
    } catch (e) {
      _warn('unavailable, tiles load from the network only: $e');
      return null;
    }
  }

  static int _sum(Map<String, SourceUsage> u) => u.values.fold(0, (a, v) => a + v.bytes);

  Future<void> _readEstimate() async {
    _writtenSinceEstimate = 0;
    final f = _estimate;
    if (f == null) return;
    try {
      final e = await f();
      if (e == null || e.quota <= 0) return;
      final free = math.max(0, e.quota - e.usage) + _total;
      _quotaLimit = (free * TileCacheTuning.webQuotaFraction).floor();
    } catch (_) {
      // No estimate: the cap alone applies.
    }
  }

  void _track(Future<void> f) {
    _inFlight.add(f);
    f.whenComplete(() => _inFlight.remove(f));
  }

  /// Completes when no write or eviction is running (tests, the dialog).
  Future<void> idle() async {
    while (_inFlight.isNotEmpty) {
      await Future.wait(_inFlight.toList());
    }
  }

  void _mark(TileKey k, int t) {
    _pending[tileRecordId(k)] = t;
    for (var d = 1; d <= _ancestorLevels && k.z - d >= 0; d++) {
      _pending[tileRecordId((source: k.source, z: k.z - d, x: k.x >> d, y: k.y >> d))] = t;
    }
    _flushTimer ??= Timer(_flushDelay, () {
      _flushTimer = null;
      flush();
    });
  }

  Map<String, int> _takePending() {
    if (_pending.isEmpty) return const {};
    final m = Map<String, int>.of(_pending);
    _pending.clear();
    return m;
  }

  /// Writes the pending read times now (one transaction).
  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_pending.isEmpty) return;
    final s = await _open();
    final access = _takePending();
    if (s == null || access.isEmpty) return;
    final f = s.touch(access).catchError(_warn);
    _track(f);
    await f;
  }

  /// Reads asked for since the last batch; read together in one transaction.
  final List<(TileKey, Completer<StoredTile?>)> _reads = [];

  /// Read transactions run so far (tests: batching).
  int readBatches = 0;

  /// The cached tile, or null. Reads asked for in the same event-loop turn
  /// (flutter_map starts every new tile of a zoom step in one synchronous
  /// pass) are read in ONE transaction: one transaction per tile queued ~50
  /// of them in IndexedDB at each zoom step, each waiting ~100 ms (S29,
  /// docs/tile-cache.md).
  @override
  Future<StoredTile?> get(TileKey key) {
    if (_refs == 0) return Future.value(null);
    final c = Completer<StoredTile?>();
    _reads.add((key, c));
    if (_reads.length == 1) scheduleMicrotask(_readBatch);
    return c.future;
  }

  Future<void> _readBatch() async {
    final batch = List.of(_reads);
    _reads.clear();
    List<StoredTile?>? got;
    try {
      final s = await _open();
      if (s != null) {
        readBatches++;
        got = await s.getMany([for (final (k, _) in batch) tileRecordId(k)]);
      }
    } catch (e) {
      _warn(e);
    }
    final now = _now();
    for (var i = 0; i < batch.length; i++) {
      final (k, c) = batch[i];
      final t = got?[i];
      if (t != null) _mark(k, now);
      c.complete(t);
    }
  }

  @override
  Future<int?> staleAt(TileKey key) async {
    if (_refs == 0) return null;
    final s = await _open();
    try {
      return await s?.staleAt(tileRecordId(key));
    } catch (e) {
      _warn(e);
      return null;
    }
  }

  @override
  Future<TileFallback> fallback(TileKey key, int levels) async {
    if (_refs == 0) return const TileFallback();
    final s = await _open();
    if (s == null) return const TileFallback();
    final up = <TileKey>[
      for (var d = 1; d <= levels && key.z - d >= 0; d++) (source: key.source, z: key.z - d, x: key.x >> d, y: key.y >> d),
    ];
    const quads = [(0, 0), (1, 0), (0, 1), (1, 1)];
    final kids = [for (final (dx, dy) in quads) (source: key.source, z: key.z + 1, x: key.x * 2 + dx, y: key.y * 2 + dy)];
    try {
      final got = await s.getMany([for (final k in [...up, ...kids]) tileRecordId(k)]);
      var dz = 0;
      StoredTile? ancestor;
      for (var i = 0; i < up.length; i++) {
        if (got[i] != null) {
          dz = i + 1;
          ancestor = got[i];
          break;
        }
      }
      final children = <(int, int), StoredTile>{
        for (var i = 0; i < quads.length; i++)
          if (got[up.length + i] case final StoredTile t) quads[i]: t,
      };
      return TileFallback(dz: dz, ancestor: ancestor, children: children);
    } catch (e) {
      _warn(e);
      return const TileFallback();
    }
  }

  @override
  void put(TileKey key, {required int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes}) {
    if (_refs == 0) return;
    _track(_put(key, _now(), staleAtMs, lastModifiedMs, etag, bytes));
  }

  Future<void> _put(TileKey key, int now, int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes) async {
    final s = await _open();
    if (s == null || effectiveCapBytes <= 0) return;
    try {
      _total = await s.put(tileRecordId(key), key.source,
          now: now,
          staleAtMs: staleAtMs,
          lastModifiedMs: lastModifiedMs,
          etag: etag,
          bytes: bytes,
          access: _takePending());
      _writtenSinceEstimate += bytes?.length ?? 0;
      if (_writtenSinceEstimate >= TileCacheTuning.webQuotaRecheckBytes) await _readEstimate();
    } catch (e) {
      // Most likely the browser refused the space (QuotaExceededError): hold
      // the cache below what it has now and below the fresh estimate.
      _warn(e);
      await _readEstimate();
      final lowered = (_total * TileCacheTuning.trimToFraction).floor();
      _quotaLimit = math.min(_quotaLimit ?? lowered, lowered);
    }
    final cap = effectiveCapBytes;
    if (_total > cap) await _trim(_target(cap));
  }

  static int _target(int cap) => (cap * TileCacheTuning.trimToFraction).floor();

  /// Evicts down to [target] in chunks; one eviction at a time (a request
  /// that comes in meanwhile runs after it with the lowest target).
  Future<void> _trim(int target) async {
    if (_trimming) {
      _trimAgain = math.min(_trimAgain ?? target, target);
      return;
    }
    final s = await _open();
    if (s == null) return;
    _trimming = true;
    try {
      int? next = target;
      while (next != null) {
        _trimAgain = null;
        final access = _takePending();
        if (access.isNotEmpty) await s.touch(access); // eviction sees current reads
        while (true) {
          final r = await s.evict(next, TileCacheTuning.trimChunk);
          _total = r.total;
          if (r.removed == 0 || r.total <= next) break;
        }
        next = _trimAgain;
      }
    } catch (e) {
      _warn(e);
    } finally {
      _trimming = false;
    }
  }

  Future<TileCacheStats?> _stats(TileRecordStore s) async {
    final u = await s.usage();
    _total = _sum(u);
    final q = _quotaLimit;
    return TileCacheStats(_cap, _total, Map.fromEntries(u.entries.where((e) => e.value.tiles > 0).toList()
      ..sort((a, b) => b.value.bytes.compareTo(a.value.bytes))),
        quotaLimitBytes: q != null && q < _cap ? q : null);
  }

  @override
  Future<TileCacheStats?> stats() async {
    final s = await _open();
    if (s == null) return null;
    try {
      await idle();
      await _readEstimate();
      return await _stats(s);
    } catch (e) {
      _warn(e);
      return null;
    }
  }

  @override
  Future<TileCacheStats?> setCap(int bytes) async {
    final s = await _open();
    if (s == null) return null;
    try {
      await idle();
      _cap = bytes < 0 ? 0 : bytes;
      await s.writeCap(_cap);
      if (_cap == 0) {
        _pending.clear();
        await s.clear();
        _total = 0;
      } else {
        await _readEstimate();
        if (_total > effectiveCapBytes) await _trim(_target(effectiveCapBytes));
      }
      return await _stats(s);
    } catch (e) {
      _warn(e);
      return null;
    }
  }

  @override
  Future<TileCacheStats?> clear() async {
    final s = await _open();
    if (s == null) return null;
    try {
      await idle();
      _pending.clear();
      await s.clear();
      _total = 0;
      return await _stats(s);
    } catch (e) {
      _warn(e);
      return null;
    }
  }
}
