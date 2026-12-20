import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:get_storage/get_storage.dart';

import '../models/ham_ref.dart';
import '../models/poi_category.dart';
import '../refdata/poi_pack.dart';
import '../refdata/ref_table.dart';
import 'ref_storage.dart';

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
class ReferenceService implements RefTableLoader {
  ReferenceService._();
  static final instance = ReferenceService._();

  static final _store = GetStorage();
  static String _metaKey(PoiCategory c) => 'refmeta_${c.id}';
  static String _packsKey(PoiCategory c) => 'poipacks_${c.id}';

  final Map<PoiCategory, RefInfo> _bundled = {};
  final Map<PoiCategory, RefTable> _tables = {};
  final Map<PoiCategory, Future<RefTable?>> _loading = {};
  RefStorage? _storage;

  /// Bumped whenever a table finishes loading or is replaced — listeners
  /// (dashboard, list view) re-query when it changes.
  final revision = ValueNotifier<int>(0);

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
      }
    } catch (_) {
      // No bundled references in this build (fetch_refs not run) — that's fine.
    }
    _storage = await RefStorage.open();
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
      final b = _bundled[c], p = _packsInfo(c);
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

  Future<RefTable?> _load(PoiCategory c) async {
    final which = info(c);
    if (which == null) return null;
    try {
      // Raw bytes → table in ONE background isolate: no UTF-8 decode of the
      // whole file and no copy of a 14 MB String between isolates.
      final RefTable table;
      final packs = installedPacks(c);
      if (c.supportsPacks && packs.isNotEmpty && _storage != null) {
        Uint8List? bundled;
        if (_bundled[c] != null) {
          final bd = await rootBundle.load('assets/refs/${c.id}.tsv');
          bundled = bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
        }
        table = await _storage!.loadMerged(bundled, [for (final p in packs) p.id]);
      } else if (which.origin == RefOrigin.downloaded) {
        table = await _storage!.load(c.id);
      } else {
        final bd = await rootBundle.load('assets/refs/${c.id}.tsv');
        final bytes = bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
        // Web has no isolates (compute() would block the page for ~1 s on
        // SOTA): parse in short slices on the main thread instead.
        table = kIsWeb ? await RefTable.fromBytesAsync(bytes) : await compute(RefTable.fromBytes, bytes);
      }
      if (table.isEmpty) throw const FormatException('empty table');
      _tables[c] = table;
      revision.value++;
      return table;
    } catch (_) {
      // A broken download must not hide the bundled copy: drop it and retry once.
      if (which.origin == RefOrigin.downloaded && c.isReference) {
        await deleteDownloaded(c);
        return _bundled[c] == null ? null : _load(c);
      }
      return null;
    }
  }

  /// Frees memory for a category the user disabled.
  @override
  void unload(PoiCategory c) => _tables.remove(c);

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
    _tables[c] = await compute(RefTable.fromTsv, normalizedText);
    revision.value++;
  }

  /// Forget a download and fall back to the bundled copy (if any).
  Future<void> deleteDownloaded(PoiCategory c) async {
    await _store.remove(_metaKey(c));
    await _storage?.delete(c.id);
    _tables.remove(c);
    revision.value++;
  }

  // ── POI packs ──────────────────────────────────────────────────────────────

  /// Packs installed for [c] (empty on web and for categories without packs).
  List<InstalledPoiPack> installedPacks(PoiCategory c) {
    if (!c.supportsPacks || _storage == null) return const [];
    final raw = _store.read<List>(_packsKey(c)) ?? const [];
    return [
      for (final e in raw)
        if (InstalledPoiPack.fromJson(e) case final p? when p.categoryId == c.id) p,
    ];
  }

  bool isPackInstalled(PoiCategory c, String packId) => installedPacks(c).any((p) => p.id == packId);

  RefInfo? _packsInfo(PoiCategory c) {
    final packs = installedPacks(c);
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
  Future<InstalledPoiPack> installPack(PoiCategory c, String packId, String sourcePath) async {
    if (!c.supportsPacks) throw StateError('${c.id} has no POI packs');
    final storage = _storage ?? (throw StateError('storage unavailable'));
    final h = await storage.installPack(c.id, packId, sourcePath);
    final pack = InstalledPoiPack(
        id: packId, categoryId: c.id, date: h.date, count: h.count, bytes: await storage.packBytes(packId));
    await _store.write(_packsKey(c), [
      for (final p in installedPacks(c))
        if (p.id != packId) p.toJson(),
      pack.toJson(),
    ]);
    _invalidate(c);
    return pack;
  }

  /// Removes an installed pack (its file and record).
  Future<void> removePack(PoiCategory c, String packId) async {
    await _store.write(_packsKey(c), [
      for (final p in installedPacks(c))
        if (p.id != packId) p.toJson(),
    ]);
    await _storage?.deletePack(packId);
    _invalidate(c);
  }

  /// Drops [c]'s table so the next [load] merges the current packs; reloads
  /// right away if the table was in use.
  void _invalidate(PoiCategory c) {
    final wasLoaded = _tables.remove(c) != null;
    revision.value++;
    if (wasLoaded) load(c);
  }
}
