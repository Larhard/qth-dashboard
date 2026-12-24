import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'data_assets.dart';
import 'package:get_storage/get_storage.dart';

import '../config/tuning.dart';
import '../models/ham_ref.dart';
import '../models/poi_category.dart';
import '../utils/app_info.dart';
import '../refdata/playgrounds.dart';
import '../refdata/poi_cluster.dart';
import '../refdata/poi_pack.dart';
import '../refdata/ref_table.dart';
import 'ref_storage.dart';
import 'ref_table_cache.dart';
import 'web_table_cache.dart';

/// Where a program's data currently comes from.
enum RefOrigin { bundled, downloaded }

/// Data status of one reference program (for the settings screen).
class RefInfo {
  final RefOrigin origin;
  final DateTime date;
  final int count;
  const RefInfo(this.origin, this.date, this.count);
}

/// What [checkImportAgainstTables] needs from the reference tables — an
/// interface so tests can inject small fake tables. [ReferenceService] is the
/// real implementation.
abstract interface class RefTableLoader {
  bool isLoaded(PoiCategory c);
  Future<RefTable?> load(PoiCategory c);
  void unload(PoiCategory c);
}

/// What the Offline maps screen needs to list POI packs (installed versions,
/// the bundled table's pack, removal) — [ReferenceService] implements it;
/// tests inject fakes.
abstract interface class PoiPackRegistry {
  List<InstalledPoiPack> installedPacks(PoiCategory c);
  ({String packId, PoiDataStamp stamp})? bundledPack(PoiCategory c);
  Future<void> removePack(PoiCategory c, String packId);

  /// Bumps when packs change.
  ValueListenable<int> get revision;
}

/// Loads and caches the amateur-radio reference tables.
///
/// Two possible copies per program:
///   • bundled  — `assets/refs/<id>.tsv`, generated at build time by
///                `tool/fetch_refs.dart` (described by `assets/refs/manifest.json`);
///   • downloaded — `<app-support>/refs/<id>.tsv`, written by "Update via network".
/// Whichever is NEWER is used, so an app update that ships fresher data beats an
/// old download and vice versa. On web (the planner) there is no downloaded
/// copy: [RefStorage] is a stub there, so this file stays free of dart:io.
///
/// Tables are loaded lazily (only categories that are actually shown) and parsed
/// in a background isolate (on web, where there are none, in short time slices),
/// so the UI never janks on SOTA's ~170k rows. Only the
/// tables in use stay in memory (see [retainOnly]).
///
/// Amenity categories (playgrounds) load the same way from
/// `assets/refs/<id>.tsv`; they have no "Update" download. Categories that
/// [PoiCategory.supportsPacks] can additionally have downloaded POI packs
/// installed ([installPack], phone only): the bundled file and every
/// installed pack are merged into ONE table (see `refdata/poi_pack.dart`).
class ReferenceService implements RefTableLoader, PoiPackRegistry {
  ReferenceService._();
  static final instance = ReferenceService._();

  static final _store = GetStorage();
  static String _metaKey(PoiCategory c) => 'refmeta_${c.id}';
  static String _packsKey(PoiCategory c) => 'poipacks_${c.id}';

  final Map<PoiCategory, RefInfo> _bundled = {};
  /// Bundled tables that are also published as a POI pack: pack id + version
  /// (manifest keys `pack` / `version`).
  final Map<PoiCategory, ({String id, int version})> _bundledPack = {};
  /// Asset size per bundled table (manifest `bytes`), part of its copy stamp.
  final Map<PoiCategory, int> _bundledSize = {};
  final Map<PoiCategory, RefTable> _tables = {};
  final Map<PoiCategory, Future<RefTable?>> _loading = {};
  RefStorage? _storage;

  /// Per-category data generation: bumped when the category's files change
  /// (install / remove a pack, a downloaded list). A load that started under
  /// an older generation throws its result away and loads again, so an
  /// install during an in-flight load never leaves a stale table (C2-3).
  final Map<PoiCategory, int> _gen = {};

  /// Recent "Playgrounds within X m" answers computed without the table
  /// (see [playgroundsNearOffline]), newest last; cleared when the data changes.
  final _nearMemo = <(double, double, double, int), List<PlaygroundNearHit>>{};
  static const _nearMemoSize = 16;

  /// Test hook: how many offline playground scans ran.
  @visibleForTesting
  int nearScanCount = 0;

  /// Bumped whenever a table finishes loading or is replaced — listeners
  /// (dashboard, list view) re-query when it changes.
  @override
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  Future<void> init() async {
    try {
      final m = jsonDecode(await rootBundle.loadString('assets/refs/manifest.json'));
      final cats = (m['categories'] as Map?) ?? const {};
      for (final c in PoiCategory.tableBacked) {
        final e = cats[c.id];
        if (e is! Map) continue;
        final date = DateTime.tryParse('${e['date']}');
        final count = (e['count'] as num?)?.toInt() ?? 0;
        if (date != null && count > 0) _bundled[c] = RefInfo(RefOrigin.bundled, date, count);
        _bundledSize[c] = (e['bytes'] as num?)?.toInt() ?? 0;
        final pack = e['pack'];
        if (pack is String && pack.isNotEmpty) {
          _bundledPack[c] = (id: pack, version: (e['version'] as num?)?.toInt() ?? 0);
        }
      }
    } catch (_) {
      // No bundled references in this build (fetch_refs not run) — that's fine.
    }
    _storage = _storageOverride ?? await RefStorage.open();
    _tableCache = _tableCacheOverride ?? WebTableCache.open();
    await _dropStalePacks();
  }

  RefStorage? _storageOverride;

  /// Web planner: built tables kept in the browser (null on the phone, and
  /// on web where Cache Storage is unavailable). See [_webTable].
  RefTableCache? _tableCache, _tableCacheOverride;
  Duration _tableCacheWriteDelay = TableCacheTuning.writeDelay;

  /// Test hooks: tables restored from [_tableCache] / parsed and then
  /// written to it.
  @visibleForTesting
  int tableCacheHits = 0, tableCacheWrites = 0;

  /// Test seam: route bundled loads through [cache] (the web path) and write
  /// after [writeDelay]; also for a later [init]. Null: back to the default.
  @visibleForTesting
  void debugUseTableCache(RefTableCache? cache, {Duration writeDelay = TableCacheTuning.writeDelay}) {
    _tableCache = _tableCacheOverride = cache;
    _tableCacheWriteDelay = writeDelay;
  }

  /// Test seam: use [s] (e.g. a fake) instead of the app-support directory;
  /// also for a later [init].
  @visibleForTesting
  void debugUseStorage(RefStorage s) => _storage = _storageOverride = s;

  /// C2-2: an installed copy of the bundled table's pack that an app update
  /// caught up with (not newer than the bundled data) is never used — it is
  /// deleted here, once at start-up, so its file (tens of MB for the world
  /// table) does not stay stuck with no way to remove it. Regional packs a
  /// world table makes redundant (e.g. "playground-europe" installed by
  /// versions that bundled only Europe) go the same way ([selectPackSources]).
  /// No network; a few file operations.
  Future<void> _dropStalePacks() async {
    for (final c in PoiCategory.values) {
      if (!c.supportsPacks) continue;
      for (final p in packSources(c).stale) {
        await removePack(c, p.id);
      }
    }
  }

  RefInfo? _downloaded(PoiCategory c) {
    if (_storage == null) return null; // web: bundled lists only
    if (!c.isReference) return _packsInfo(c);
    final m = _store.read<Map>(_metaKey(c));
    if (m == null) return null;
    final date = DateTime.tryParse('${m['date']}');
    final count = (m['count'] as num?)?.toInt() ?? 0;
    return (date == null || count <= 0) ? null : RefInfo(RefOrigin.downloaded, date, count);
  }

  /// The copy that will be used (newest of bundled vs downloaded), or null.
  /// For a category with POI packs: the bundled file's date, and the count of
  /// bundled + installed rows (origin "downloaded" when only packs exist).
  RefInfo? info(PoiCategory c) {
    if (c.supportsPacks) {
      final b = _bundledInUse(c) ? _bundled[c] : null, p = _packsInfo(c);
      if (p == null) return b;
      if (b == null) return p;
      return RefInfo(RefOrigin.bundled, b.date, b.count + p.count);
    }
    final b = _bundled[c], d = _downloaded(c);
    if (d == null) return b;
    if (b == null) return d;
    return d.date.isBefore(b.date) ? b : d;
  }

  bool hasData(PoiCategory c) => info(c) != null;
  @override
  bool isLoaded(PoiCategory c) => _tables.containsKey(c);
  RefTable? table(PoiCategory c) => _tables[c];

  /// Loads (once) and returns the table for [c]; null if there's no data.
  @override
  Future<RefTable?> load(PoiCategory c) {
    final t = _tables[c];
    if (t != null) return Future.value(t);
    // Block body on purpose: `=> _loading.remove(c)` would RETURN this very
    // future from the whenComplete callback, which then waits on itself forever
    // (awaiting callers such as the Nearby list hang; the dashboard didn't
    // notice because it doesn't await the load).
    return _loading[c] ??= _load(c).whenComplete(() {
      _loading.remove(c);
    });
  }

  Future<RefTable?> _load(PoiCategory c, {bool skipPacks = false}) async {
    final which = info(c);
    if (which == null) return null;
    final gen = _gen[c] ?? 0;
    final sources = c.supportsPacks ? packSources(c) : null;
    final usePacks = !skipPacks && sources != null && sources.packs.isNotEmpty && _storage != null;
    try {
      // Raw bytes → table in ONE background isolate: no UTF-8 decode of the
      // whole file and no copy of a 14 MB String between isolates. Playground
      // tables get their restricted rows computed in the same isolate (P2-2).
      // Phone: a bundled table is read in the worker from its extracted copy
      // (RefStorage.loadMerged) — the compressed asset is inflated on the UI
      // isolate and copied to the worker only once per data version.
      final playground = c == PoiCategory.playground;
      final RefTable table;
      Int32List? restricted;
      if (usePacks) {
        (table, restricted) = await _storage!.loadMerged(
            sources.useBundled ? _bundledAsset(c) : null, [for (final p in sources.packs) p.id],
            playground: playground);
      } else if (which.origin == RefOrigin.downloaded && c.isReference) {
        table = await _storage!.load(c.id);
      } else {
        if (_bundled[c] == null) return null; // only packs, and they were skipped
        if (kIsWeb || _tableCache != null) {
          // Web has no isolates (compute() would block the page for ~1 s on
          // SOTA): restore the table from the browser's table cache, or parse
          // in short slices on the main thread.
          table = await _webTable(c);
          // The map hides restricted playgrounds: their rows, also in slices
          // (computed later in one go, it was a ~100 ms task on web).
          if (playground) restricted = await _webRestrictedRows(c, table);
        } else if (_storage != null) {
          (table, restricted) = await _storage!.loadMerged(_bundledAsset(c), const [], playground: playground);
        } else if (playground) {
          final bytes = await _bundledBytes(c);
          final d = await compute(playgroundTableFromBytes, bytes);
          (table, restricted) = (d.table, d.restricted);
        } else {
          table = await compute(RefTable.fromBytes, await _bundledBytes(c));
        }
      }
      if (table.isEmpty) throw const FormatException('empty table');
      if ((_gen[c] ?? 0) != gen) return _load(c); // data changed meanwhile: start over
      if (restricted != null) rememberRestrictedPlaygroundRows(table, restricted);
      _tables[c] = table;
      revision.value++;
      return table;
    } catch (_) {
      if ((_gen[c] ?? 0) != gen) return _load(c);
      // A broken download must not hide the bundled copy: drop it and retry once.
      if (which.origin == RefOrigin.downloaded && c.isReference) {
        await deleteDownloaded(c);
        return _bundled[c] == null ? null : _load(c);
      }
      // T2-13: a pack that can't be read must not hide the bundled table:
      // fall back to the bundled data alone (the packs stay installed; the
      // Offline maps screen can update or remove them).
      if (usePacks && sources.useBundled) return _load(c, skipPacks: true);
      return null;
    }
  }

  /// Web: [c]'s table from the bundled [bytes]. A table cached by an earlier
  /// visit for exactly these bytes is restored without parsing
  /// ([RefTable.fromBinary]); otherwise (miss, corrupt entry, other format
  /// version, no cache) the bytes are parsed in time slices and the result is
  /// written to the cache [_tableCacheWriteDelay] later — never awaited by
  /// the load, so it doesn't compete with the cluster index built next.
  /// Web: starts reading [c]'s bundled bytes and its cached table entry now,
  /// so the planner's one-at-a-time load queue finds them ready (the reads
  /// of all enabled programs overlap instead of adding up: ~0.1–0.3 s each
  /// on a page refresh). No-op off the web, when loaded or without data.
  void prefetch(PoiCategory c) {
    if (!kIsWeb || _tables.containsKey(c) || _bundled[c] == null || _webInputs.containsKey(c)) return;
    (_webInputs[c] = _readWebInput(c)).ignore(); // errors surface in _webTable
  }

  final Map<PoiCategory, Future<_WebInput>> _webInputs = {};

  Future<_WebInput> _readWebInput(PoiCategory c) async {
    final sw = Stopwatch()..start();
    final bytes = await _bundledBytes(c);
    final tBytes = sw.elapsedMilliseconds;
    final cache = _tableCache;
    // Web: the SHA of the served file (data store / offline_manifest.json)
    // when known, so no hashing of the bytes; else their content hash.
    final sha = cache == null ? null : await dataAssetSha('assets/refs/${c.id}.tsv');
    final key = cache == null ? null : (sha != null ? refTableCacheKey(c.id, sha) : await cache.keyFor(c.id, bytes));
    final hash = key == null ? null : refTableCacheHashOf(key);
    final tKey = sw.elapsedMilliseconds;
    // The table and what is derived from it (cluster indexes, restricted
    // playground rows) are read side by side.
    Future<Uint8List?> extra(_Derived d) =>
        hash == null || (d == _Derived.restrictedRows && c != PoiCategory.playground) ||
                (d == _Derived.publicIndex && c != PoiCategory.playground)
            ? Future.value()
            : cache!.read(_derivedKey(c, d, hash));
    final r = await Future.wait([
      if (key != null) cache!.read(key) else Future<Uint8List?>.value(),
      for (final d in _Derived.values) extra(d),
    ]);
    return (
      bytes: bytes,
      key: key,
      hash: hash,
      bin: r[0],
      derived: {for (final d in _Derived.values) d: r[1 + d.index]},
      tBytes: tBytes,
      tKey: tKey - tBytes,
      tRead: sw.elapsedMilliseconds - tKey,
    );
  }

  /// Web: table-cache entries derived from [c]'s table, read with it in
  /// [_readWebInput] and taken by [takeCachedClusterIndex] /
  /// [_webRestrictedRows]; and the file hash they are keyed by.
  final Map<PoiCategory, Map<_Derived, Uint8List?>> _derivedBins = {};
  final Map<PoiCategory, String> _tableHash = {};

  static String _derivedKey(PoiCategory c, _Derived d, String hash) => refTableCacheKey(
      '${c.id}~${d.tag}', hash,
      format: switch (d) {
        _Derived.fullIndex => ClusterIndex.binaryFormatVersion,
        // The public view depends on the restricted rule too.
        _Derived.publicIndex => ClusterIndex.binaryFormatVersion * 1000 + restrictedRowsCacheFormat,
        _Derived.restrictedRows => restrictedRowsCacheFormat,
      });

  /// Web: [c]'s cluster index (the whole [table]'s, or with [public] the
  /// public playgrounds' over [lats] / [lons]) as stored by an earlier visit
  /// for exactly this file, or null. Each stored index is handed out once.
  ClusterIndex? takeCachedClusterIndex(PoiCategory c, Float64List lats, Float64List lons, {bool public = false}) {
    final bin = _derivedBins[c]?.remove(public ? _Derived.publicIndex : _Derived.fullIndex);
    if (bin == null) return null;
    final ix = ClusterIndex.fromBinary(bin, lats, lons);
    if (kIsWeb) debugPrint('[table cache] ${c.id}${public ? ' (public)' : ''}: cluster index ${ix != null ? 'restored' : 'unusable'}');
    return ix;
  }

  /// Web: stores [index] (built for [c]'s current table; [public]: the
  /// public playgrounds') so the next visit restores it
  /// ([takeCachedClusterIndex]). Written [_tableCacheWriteDelay] later.
  void saveClusterIndex(PoiCategory c, ClusterIndex index, {bool public = false}) {
    final cache = _tableCache, hash = _tableHash[c];
    if (cache == null || hash == null || index.isEmpty) return;
    final d = public ? _Derived.publicIndex : _Derived.fullIndex;
    Timer(_tableCacheWriteDelay, () {
      tableCacheWrites++;
      cache.write('${c.id}~${d.tag}', _derivedKey(c, d, hash), index.binaryParts());
    });
  }

  /// Web: the restricted playground rows of [table] — stored by an earlier
  /// visit for this file, else scanned in slices and stored.
  Future<Int32List> _webRestrictedRows(PoiCategory c, RefTable table) async {
    final bin = _derivedBins[c]?.remove(_Derived.restrictedRows);
    final stored = bin == null ? null : _decodeRows(bin, table.length);
    if (stored != null) return stored;
    final rows = await scanRestrictedPlaygroundRowsSliced(table);
    final cache = _tableCache, hash = _tableHash[c];
    if (cache != null && hash != null) {
      Timer(_tableCacheWriteDelay, () {
        cache.write('${c.id}~${_Derived.restrictedRows.tag}', _derivedKey(c, _Derived.restrictedRows, hash),
            [rows.buffer.asUint8List(rows.offsetInBytes, rows.lengthInBytes)]);
      });
    }
    return rows;
  }

  /// Rows stored by [_webRestrictedRows] (ascending, < [length]), or null.
  static Int32List? _decodeRows(Uint8List bin, int length) {
    if (bin.lengthInBytes % 4 != 0) return null;
    final rows = bin.offsetInBytes % 4 == 0
        ? bin.buffer.asInt32List(bin.offsetInBytes, bin.lengthInBytes ~/ 4)
        : Int32List.sublistView(Uint8List.fromList(bin));
    var prev = -1;
    for (final r in rows) {
      if (r <= prev || r >= length) return null;
      prev = r;
    }
    return rows;
  }

  /// Web: [c]'s table from its bundled bytes. A table cached by an earlier
  /// visit for exactly these bytes is restored without parsing
  /// ([RefTable.fromBinary]); otherwise (miss, corrupt entry, other format
  /// version, no cache) the bytes are parsed in time slices and the result is
  /// written to the cache [_tableCacheWriteDelay] later — never awaited by
  /// the load, so it doesn't compete with the cluster index built next.
  Future<RefTable> _webTable(PoiCategory c) async {
    final cache = _tableCache;
    final pre = _webInputs.remove(c);
    final in_ = await (pre ?? _readWebInput(c));
    final bytes = in_.bytes, key = in_.key, bin = in_.bin;
    _derivedBins[c] = in_.derived;
    final hash = in_.hash;
    hash == null ? _tableHash.remove(c) : _tableHash[c] = hash;
    if (key != null) {
      final sw = Stopwatch()..start();
      final t = bin == null ? null : RefTable.fromBinary(bin, bytes);
      if (kIsWeb) {
        debugPrint('[table cache] ${c.id}: ${t != null ? 'hit' : bin == null ? 'miss' : 'unusable entry'} '
            '(${pre != null ? 'prefetched; ' : ''}bytes ${in_.tBytes}ms, hash ${in_.tKey}ms, read ${in_.tRead}ms, '
            'restore ${sw.elapsedMilliseconds}ms)');
      }
      if (t != null) {
        tableCacheHits++;
        return t;
      }
    }
    final t = await RefTable.fromBytesAsync(bytes);
    if (key != null && !t.isEmpty) {
      Timer(_tableCacheWriteDelay, () {
        tableCacheWrites++;
        cache!.write(c.id, key, t.binaryParts());
      });
    }
    return t;
  }

  /// Test hook: how many times a bundled asset was read (on the UI isolate).
  @visibleForTesting
  int bundledAssetReads = 0;

  Future<Uint8List> _bundledBytes(PoiCategory c) async {
    bundledAssetReads++;
    final bd = await dataBundle.load('assets/refs/${c.id}.tsv');
    return bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
  }

  /// [c]'s bundled table for [RefStorage]: the stamp of its extracted copy
  /// changes with the data (manifest date, count, size, pack version) and
  /// with every app build, so a copy never outlives the data it came from.
  BundledAsset _bundledAsset(PoiCategory c) {
    final b = _bundled[c];
    return (
      id: c.id,
      stamp: 'refs:${c.id}:${b?.date.toIso8601String()}:${b?.count}:${_bundledSize[c]}:'
          '${_bundledPack[c]?.version ?? 0}:${AppInfo.short}',
      bytes: () => _bundledBytes(c),
    );
  }

  /// Playgrounds within [radiusM] of ([lat], [lon]) for a program POI's
  /// detail sheet when the playground table is NOT in memory: a background
  /// isolate reads only the 1° cells around the point from the cell-sorted
  /// copies of the bundled file and the packs (built once per data version —
  /// the 34 MB world table is never inflated, built or kept for a sheet)
  /// and returns only the hits (P2-1); nothing is loaded or unloaded here
  /// (C2-4). Recent answers are reused. Null on web or without playground
  /// data.
  Future<List<PlaygroundNearHit>?> playgroundsNearOffline(double lat, double lon, double radiusM) async {
    const c = PoiCategory.playground;
    final storage = _storage;
    if (storage == null || !hasData(c)) return null;
    final gen = _gen[c] ?? 0;
    final key = (lat, lon, radiusM, gen);
    final hit = _nearMemo.remove(key);
    if (hit != null) return _nearMemo[key] = hit;
    final sources = packSources(c);
    if (sources.isEmpty) return null;
    final bundled = sources.useBundled ? _bundledAsset(c) : null;
    nearScanCount++;
    final out = await storage.scanPlaygroundsNear(bundled, [for (final p in sources.packs) p.id], lat, lon, radiusM);
    if ((_gen[c] ?? 0) == gen) {
      _nearMemo[key] = out;
      if (_nearMemo.length > _nearMemoSize) _nearMemo.remove(_nearMemo.keys.first);
    }
    return out;
  }

  /// Frees memory for a category the user disabled.
  @override
  void unload(PoiCategory c) {
    _tables.remove(c);
    _webInputs.remove(c);
    _derivedBins.remove(c);
  }

  /// Frees every loaded table except [keep]. A table costs about its file size
  /// in RAM (SOTA ≈ 14 MB) and reloads in about a second, so only what's on
  /// screen stays resident; this keeps the app small while it runs in the
  /// background with the overlay.
  void retainOnly(Set<PoiCategory> keep) => _tables.removeWhere((c, _) => !keep.contains(c));

  /// Stores a freshly downloaded, already-normalized file and swaps it in.
  Future<void> installDownloaded(PoiCategory c, String normalizedText) async {
    final header = RefFileHeader.parse(normalizedText.substring(
        0, normalizedText.indexOf('\n').clamp(0, normalizedText.length)));
    if (header == null || header.count <= 0) throw const FormatException('empty reference file');
    final storage = _storage ?? (throw StateError('storage unavailable'));
    await storage.write(c.id, normalizedText);
    await _store.write(_metaKey(c), {
      'date': header.date.toIso8601String().substring(0, 10),
      'count': header.count,
    });
    _bumpGen(c);
    _tables[c] = await compute(RefTable.fromTsv, normalizedText);
    revision.value++;
  }

  /// Forget a download and fall back to the bundled copy (if any).
  Future<void> deleteDownloaded(PoiCategory c) async {
    _bumpGen(c);
    await _store.remove(_metaKey(c));
    await _storage?.delete(c.id);
    _tables.remove(c);
    revision.value++;
  }

  // ── POI packs ──────────────────────────────────────────────────────────────

  /// Packs installed for [c] (empty on web and for categories without packs).
  @override
  List<InstalledPoiPack> installedPacks(PoiCategory c) {
    if (!c.supportsPacks || _storage == null) return const [];
    final raw = _store.read<List>(_packsKey(c)) ?? const [];
    return [
      for (final e in raw)
        if (InstalledPoiPack.fromJson(e) case final p? when p.categoryId == c.id) p,
    ];
  }

  bool isPackInstalled(PoiCategory c, String packId) => installedPacks(c).any((p) => p.id == packId);

  InstalledPoiPack? installedPack(PoiCategory c, String packId) {
    for (final p in installedPacks(c)) {
      if (p.id == packId) return p;
    }
    return null;
  }

  /// Date + version of the bundled table and the pack id it is published
  /// under (e.g. "playground-world"), or null — for [poiPackState].
  @override
  ({String packId, PoiDataStamp stamp})? bundledPack(PoiCategory c) {
    final b = _bundled[c], p = _bundledPack[c];
    if (b == null || p == null) return null;
    return (packId: p.id, stamp: (date: b.date, version: p.version));
  }

  /// What [c]'s table is merged from — the pure rule in [selectPackSources]
  /// (bundled + every installed pack; an installed copy of the bundled
  /// table's pack replaces it only when newer — never both; a world table is
  /// used alone).
  PackSources packSources(PoiCategory c) => selectPackSources(
        hasBundled: _bundled[c] != null,
        bundledPack: bundledPack(c),
        installed: installedPacks(c),
      );

  bool _bundledInUse(PoiCategory c) => packSources(c).useBundled;

  /// Installed packs that are merged into [c]'s table ([PackSources.packs]).
  List<InstalledPoiPack> activePacks(PoiCategory c) => packSources(c).packs;

  RefInfo? _packsInfo(PoiCategory c) {
    final packs = activePacks(c);
    if (packs.isEmpty) return null;
    var newest = packs.first.date;
    var count = 0;
    for (final p in packs) {
      count += p.count;
      if (p.date.isAfter(newest)) newest = p.date;
    }
    return RefInfo(RefOrigin.downloaded, newest, count);
  }

  /// Installs a downloaded, checksum-verified pack file (`.tsv.gz` or `.tsv`)
  /// for [c] under the catalogue id [packId] (replacing an older version of
  /// the same pack). The file is validated (header category must be [c]) and
  /// copied into app storage; [sourcePath] can be deleted afterwards. The
  /// merged table is rebuilt on next use. Throws [FormatException] for a file
  /// that isn't a pack of [c], [StateError] where packs aren't supported.
  ///
  /// Updating = installing the newer file under the same [packId]: the old
  /// file stays in use until the new one has been verified (by the download
  /// pipeline, [sha256] = the catalogue's checksum, recorded for update checks)
  /// and validated here, then it is swapped atomically.
  Future<InstalledPoiPack> installPack(PoiCategory c, String packId, String sourcePath, {String sha256 = ''}) async {
    if (!c.supportsPacks) throw StateError('${c.id} has no POI packs');
    final storage = _storage ?? (throw StateError('storage unavailable'));
    final (h, version) = await storage.installPack(c.id, packId, sourcePath);
    final pack = InstalledPoiPack(
        id: packId,
        categoryId: c.id,
        date: h.date,
        count: h.count,
        bytes: await storage.packBytes(packId),
        version: version,
        sha256: sha256.toLowerCase());
    await _store.write(_packsKey(c), [
      for (final p in installedPacks(c))
        if (p.id != packId) p.toJson(),
      pack.toJson(),
    ]);
    _invalidate(c);
    return pack;
  }

  /// Removes an installed pack (its file and record).
  @override
  Future<void> removePack(PoiCategory c, String packId) async {
    await _store.write(_packsKey(c), [
      for (final p in installedPacks(c))
        if (p.id != packId) p.toJson(),
    ]);
    await _storage?.deletePack(packId);
    _invalidate(c);
  }

  /// Drops [c]'s table so the next [load] merges the current packs; reloads
  /// right away if the table was in use. A load already in flight sees the
  /// new generation and starts over with the current files.
  void _invalidate(PoiCategory c) {
    _bumpGen(c);
    final wasLoaded = _tables.remove(c) != null;
    revision.value++;
    if (wasLoaded) load(c);
  }

  void _bumpGen(PoiCategory c) {
    _gen[c] = (_gen[c] ?? 0) + 1;
    if (c == PoiCategory.playground) _nearMemo.clear();
  }
}

typedef _WebInput = ({
  Uint8List bytes,
  String? key,
  String? hash,
  Uint8List? bin,
  Map<_Derived, Uint8List?> derived,
  int tBytes,
  int tKey,
  int tRead,
});

/// Table-cache entries derived from a reference table (web planner).
enum _Derived {
  fullIndex('ci'),
  publicIndex('cip'),
  restrictedRows('rr');

  final String tag;
  const _Derived(this.tag);
}
