/// The web planner's persistent LRU tile cache (S27): the same behaviour as
/// the phone's (`tile_cache_store.dart`) — cap, least-recently-used eviction,
/// batched read times, ancestors kept with the tiles that use them (an
/// ancestor always counts as used a little more recently than its
/// descendants, so low zooms are evicted last) — over an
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
/// dialog asks. A write the browser refuses for space (QuotaExceededError)
/// shrinks the cache instead of failing the tile; any other failed write (a
/// transaction aborted while the tab closes, a database another tab's upgrade
/// closed) only skips that tile — and a closed database is opened again on
/// the next use.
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

/// A failed store transaction; [name] is the browser's error name
/// (DOMException.name, e.g. `QuotaExceededError`, `InvalidStateError`,
/// `AbortError`).
class TileStoreException implements Exception {
  final String name;
  final String message;
  const TileStoreException(this.name, this.message);

  bool get isQuota => name == 'QuotaExceededError';

  @override
  String toString() => '$name: $message';
}

/// Whether [e] is the browser refusing the space (only then the cache
/// shrinks). Also recognised in an exception that is not a
/// [TileStoreException] (a DOMException thrown straight from a request).
bool isQuotaError(Object e) => e is TileStoreException ? e.isQuota : '$e'.contains('QuotaExceededError');

/// How a new preloaded tile is stored ([TileRecordStore.put]): access time
/// [base] ([preloadAccessAt]) — or, when any of its [children] (ids at z+1)
/// is cached or in the access batch, their newest access + 1, and then its
/// [ancestors] (ids from z−1 down) are marked above it (+1 ms per level).
typedef PreloadInsert = ({int base, List<String> children, List<String> ancestors});

/// Access time of a new preloaded tile ([PreloadInsert]) given the access
/// times of its children (null = not cached): above the newest child, or
/// [PreloadInsert.base] when none is newer.
int preloadAccessFrom(PreloadInsert p, Iterable<int?> childAccess) {
  var a = p.base;
  for (final c in childAccess) {
    if (c != null && c + 1 > a) a = c + 1;
  }
  return a;
}

/// Storage quota of the site: [quota] and what it already uses ([usage]).
typedef StorageEstimate = ({int quota, int usage});

/// What [WebTileCache] needs from the browser's storage. Every method is one
/// atomic transaction; transactions run in the order they were started.
/// Per-source byte / tile counters are kept in the same transaction as every
/// write and delete, so totals never need a scan and stay exact when two
/// planner tabs share the cache.
abstract interface class TileRecordStore {
  /// The connection was closed under the cache (another tab's upgrade, the
  /// browser): it is opened again on the next use.
  bool get isClosed;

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
  ///
  /// [preload] (with [bytes]): a tile fetched ahead of viewing — a new one
  /// is stored per [PreloadInsert]; a stored one keeps its access time.
  Future<int> put(
    String id,
    String source, {
    required int now,
    required int staleAtMs,
    int? lastModifiedMs,
    String? etag,
    Uint8List? bytes,
    Map<String, int> access = const {},
    PreloadInsert? preload,
  });

  /// Access times of the least recently used tiles (oldest first, then by
  /// id) that add up to [bytes] — what evicting that much would delete (the
  /// preload cap guard looks at them).
  Future<List<int>> oldestAccess(int bytes);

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
  final Duration _fallbackWindow;

  /// See [TileCacheTuning.webFallbackWindow].
  static const Duration defaultFallbackWindow = TileCacheTuning.webFallbackWindow;

  WebTileCache({
    required Future<TileRecordStore?> Function() openStore,
    Future<StorageEstimate?> Function()? estimate,
    int Function()? clock,
    Duration flushDelay = TileCacheTuning.accessFlushDelay,
    int? ancestorLevels,
    Set<String> hosts = TileCacheTuning.webCacheHosts,
    void Function(String message)? log,
    Duration fallbackWindow = defaultFallbackWindow,
  })  : _openStore = openStore,
        _fallbackWindow = fallbackWindow,
        _estimate = estimate,
        _now = clock ?? _wallClock,
        _flushDelay = flushDelay,
        _ancestorLevels = ancestorLevels ?? TileCacheTuning.ancestorLevels,
        _hosts = hosts,
        _log = log;

  static int _wallClock() => DateTime.now().millisecondsSinceEpoch;

  Future<TileRecordStore?>? _store;
  TileRecordStore? _opened;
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
      _opened = s;
      _cap = await s.readCap() ?? TileCacheTuning.defaultCapBytes;
      _total = _sum(await s.usage());
      await _readEstimate();
      return s;
    } catch (e) {
      _warn('unavailable, tiles load from the network only: $e');
      return null;
    }
  }

  /// A failed store call: logged once; when the database was closed under
  /// the cache, the next use opens it again (the tile goes to the network
  /// meanwhile).
  void _failed(Object e) {
    _warn(e);
    final s = _opened;
    if (s != null && (s.isClosed || '$e'.contains('InvalidStateError'))) {
      _opened = null;
      _store = null;
      reopens++;
    }
  }

  /// Times the store was dropped to be opened again (tests).
  int reopens = 0;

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

  void _markAt(String id, int t) {
    final prev = _pending[id];
    if (prev == null || prev < t) _pending[id] = t;
  }

  void _markAncestors(TileKey k, int t) {
    for (var d = 1; d <= _ancestorLevels && k.z - d >= 0; d++) {
      // A millisecond per level above the tile: never older than it (LRU).
      _markAt(tileRecordId((source: k.source, z: k.z - d, x: k.x >> d, y: k.y >> d)), t + d);
    }
  }

  void _mark(TileKey k, int t) {
    _markAt(tileRecordId(k), t);
    _markAncestors(k, t);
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
    final f = s.touch(access).catchError(_failed);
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
      _failed(e);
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
      _failed(e);
      return null;
    }
  }

  /// Web: no conditional requests ([conditionalRequests] false), so only the
  /// stale-at time matters; the validators are not read.
  @override
  Future<TileMeta?> meta(TileKey key) async {
    final s = await staleAt(key);
    return s == null ? null : (staleAtMs: s, lastModifiedMs: null, etag: null);
  }

  /// Fallbacks asked for in the current window; read together.
  final List<(TileKey, int, Completer<TileFallback>)> _fallbacks = [];

  /// Fallback read transactions run so far (tests: batching).
  int fallbackBatches = 0;

  static const _quads = [(0, 0), (1, 0), (0, 1), (1, 1)];

  /// The nearest (highest-zoom) cached ancestor that may still be shown
  /// ([staleTileUsable]; up to [levels] up) and the cached children of a
  /// missing tile. Asked for one by one (each after its request failed),
  /// answered together: every fallback asked for within [_fallbackWindow]
  /// is read in ONE transaction over the union of their near ancestor
  /// ([TileCacheTuning.webFallbackNearLevels]) and child ids (neighbours
  /// share most ancestors); only tiles with no usable near ancestor read the
  /// farther levels (down to z0) in a second one. Was one transaction per
  /// missing tile — ~50 per zoom step offline.
  @override
  Future<TileFallback> fallback(TileKey key, int levels) {
    if (_refs == 0) return Future.value(const TileFallback());
    final c = Completer<TileFallback>();
    _fallbacks.add((key, levels, c));
    if (_fallbacks.length == 1) {
      if (_fallbackWindow <= Duration.zero) {
        scheduleMicrotask(_fallbackBatch);
      } else {
        Timer(_fallbackWindow, _fallbackBatch);
      }
    }
    return c.future;
  }

  Future<void> _fallbackBatch() async {
    final batch = List.of(_fallbacks);
    _fallbacks.clear();
    final near = TileCacheTuning.webFallbackNearLevels;
    final kids = <List<String>>[
      for (final (key, _, _) in batch)
        [for (final (dx, dy) in _quads) tileRecordId((source: key.source, z: key.z + 1, x: key.x * 2 + dx, y: key.y * 2 + dy))],
    ];
    List<String> ups(TileKey key, int from, int to) => [
          for (var d = from; d <= to && key.z - d >= 0; d++)
            tileRecordId((source: key.source, z: key.z - d, x: key.x >> d, y: key.y >> d)),
        ];
    // Pass 1: near ancestors + children of every tile.
    final first = await _readUnion([
      for (var i = 0; i < batch.length; i++) [...ups(batch[i].$1, 1, math.min(near, batch[i].$2)), ...kids[i]],
    ]);
    if (first == null) {
      for (final (_, _, c) in batch) {
        c.complete(const TileFallback());
      }
      return;
    }
    final now = _now();
    final found = List<(int, StoredTile)?>.filled(batch.length, null);
    (int, StoredTile)? pick(TileKey key, int from, List<String> ids, Map<String, StoredTile> got) {
      for (var j = 0; j < ids.length; j++) {
        final t = got[ids[j]];
        if (t != null && staleTileUsable(key.source, t.staleAtMs, now)) return (from + j, t);
      }
      return null;
    }

    final far = <int>[];
    for (var i = 0; i < batch.length; i++) {
      final (key, levels, _) = batch[i];
      found[i] = pick(key, 1, ups(key, 1, math.min(near, levels)), first);
      if (found[i] == null && levels > near && key.z > near) far.add(i);
    }
    // Pass 2 (rare): the farther ancestors of the tiles that found none.
    if (far.isNotEmpty) {
      final second = await _readUnion([for (final i in far) ups(batch[i].$1, near + 1, batch[i].$2)]);
      if (second != null) {
        for (final i in far) {
          final (key, levels, _) = batch[i];
          found[i] = pick(key, near + 1, ups(key, near + 1, levels), second);
        }
      }
    }
    for (var i = 0; i < batch.length; i++) {
      final children = <(int, int), StoredTile>{
        for (var q = 0; q < _quads.length; q++)
          if (first[kids[i][q]] case final StoredTile t) _quads[q]: t,
      };
      final a = found[i];
      batch[i].$3.complete(TileFallback(dz: a?.$1 ?? 0, ancestor: a?.$2, children: children));
    }
  }

  /// Reads the union of [idLists] in one transaction (id → tile, present
  /// ones only); null when the store is unavailable.
  Future<Map<String, StoredTile>?> _readUnion(List<List<String>> idLists) async {
    final ids = <String>{for (final l in idLists) ...l}.toList();
    try {
      final s = await _open();
      if (s == null) return null;
      fallbackBatches++;
      final got = ids.isEmpty ? const <StoredTile?>[] : await s.getMany(ids);
      return {
        for (var i = 0; i < ids.length; i++)
          if (got[i] case final StoredTile t) ids[i]: t,
      };
    } catch (e) {
      _failed(e);
      return null;
    }
  }

  @override
  void put(TileKey key,
      {required int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes, bool preload = false}) {
    if (_refs == 0) return;
    final now = _now();
    final pre = preload && bytes != null;
    if (bytes != null && !pre) _markAncestors(key, now); // written with the tile
    _track(_put(key, now, staleAtMs, lastModifiedMs, etag, bytes, pre ? _preloadInsert(key, now) : null));
  }

  PreloadInsert _preloadInsert(TileKey k, int now) => (
        base: preloadAccessAt(now),
        children: [
          for (final (dx, dy) in _quads) tileRecordId((source: k.source, z: k.z + 1, x: k.x * 2 + dx, y: k.y * 2 + dy)),
        ],
        ancestors: [
          for (var d = 1; d <= _ancestorLevels && k.z - d >= 0; d++)
            tileRecordId((source: k.source, z: k.z - d, x: k.x >> d, y: k.y >> d)),
        ],
      );

  @override
  Future<bool> preloadRoom(int incomingBytes) async {
    if (_refs == 0) return false;
    final s = await _open();
    final cap = effectiveCapBytes;
    if (s == null || cap <= 0) return false;
    if (_total + incomingBytes <= cap) return true;
    try {
      await flush(); // eviction would see the current reads
      final now = _now();
      return !(await s.oldestAccess(_total + incomingBytes - _target(cap))).any((a) => usedRecently(a, now));
    } catch (e) {
      _failed(e);
      return false;
    }
  }

  Future<void> _put(TileKey key, int now, int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes,
      PreloadInsert? preload) async {
    final s = await _open();
    if (s == null || effectiveCapBytes <= 0) return;
    try {
      _total = await s.put(tileRecordId(key), key.source,
          now: now,
          staleAtMs: staleAtMs,
          lastModifiedMs: lastModifiedMs,
          etag: etag,
          bytes: bytes,
          access: _takePending(),
          preload: preload);
      _writtenSinceEstimate += bytes?.length ?? 0;
      if (_writtenSinceEstimate >= TileCacheTuning.webQuotaRecheckBytes) await _readEstimate();
    } catch (e) {
      if (!isQuotaError(e)) {
        // Transient (aborted while the tab closes, the database closed by
        // another tab's upgrade, …): this tile is just not kept. Shrinking
        // here evicted ~19 % of the cache and, from empty, disabled it for
        // the session.
        _failed(e);
        return;
      }
      // The browser refused the space: hold the cache below what it has now
      // and below the fresh estimate (from empty: the estimate alone — a
      // limit of 0 would turn the cache off for the session).
      _warn(e);
      await _readEstimate();
      if (_total > 0) {
        final lowered = (_total * TileCacheTuning.trimToFraction).floor();
        _quotaLimit = math.min(_quotaLimit ?? lowered, lowered);
      }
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
      _failed(e);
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
      _failed(e);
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
      _failed(e);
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
      _failed(e);
      return null;
    }
  }
}
