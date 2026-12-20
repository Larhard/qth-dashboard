/// Downloadable POI packs (e.g. a newer copy of the built-in playgrounds): what an installed
/// pack is, and how packs are merged with the bundled table. Pure Dart.
///
/// A pack is a normalized reference file (`models/ham_ref.dart` format, the
/// header's category id = the [PoiCategory] id) published in the offline-map
/// catalogue as an entry of kind "poi" (`models/map_catalog.dart`). On the
/// phone it is stored next to the downloaded reference lists and merged with
/// the bundled file into ONE `RefTable` per category, so every lookup (nearest,
/// in-bounds, clusters) sees bundled + installed data at once.
///
/// ## Versions and updates
/// Every pack file carries, on its second line, a [PoiPackMeta] line
/// (`#pack id=… version=… coverage=…`); the data date is the header's date.
/// The catalogue entry repeats `version`/`updated`/`sha256`, so the app can
/// say "update available" when the user refreshes the catalogue (the only
/// time it checks — never in the background), see [poiPackState].
/// The bundled table (playgrounds: the whole world, "playground-world") is
/// ALSO published as a pack with the same id: an installed copy newer than the
/// bundled one replaces it (never both), an older one is ignored (an app
/// update shipped fresher data).
///
/// A WORLD table ([isWorldPack]) covers every region: while one is in use,
/// regional packs (e.g. "playground-europe" installed by older app versions)
/// are never merged — they would only duplicate its rows — and count as
/// stale (deleted at start-up), see [selectPackSources].
library;

import 'dart:typed_data';

import '../models/ham_ref.dart';

/// Second line of a pack file: `#pack<TAB>id=<id><TAB>version=<n><TAB>coverage=<c>`.
/// Starts with '#', so `RefTable` and older readers skip it.
class PoiPackMeta {
  static const magic = '#pack';

  /// Catalogue id, e.g. "playground-world".
  final String id;

  /// Monotonic pack version (the build tool uses the build date as yyyymmdd).
  final int version;

  /// What the pack covers, e.g. "world" (informational).
  final String coverage;

  const PoiPackMeta(this.id, this.version, [this.coverage = '']);

  String encode() => '$magic\tid=$id\tversion=$version${coverage.isEmpty ? '' : '\tcoverage=$coverage'}';

  static PoiPackMeta? parse(String line) {
    final p = line.trim().split('\t');
    if (p.isEmpty || p.first != magic) return null;
    final kv = <String, String>{
      for (final x in p.skip(1))
        if (x.indexOf('=') case final i when i > 0) x.substring(0, i): x.substring(i + 1),
    };
    final id = kv['id'];
    final v = int.tryParse(kv['version'] ?? '');
    if (id == null || id.isEmpty || v == null) return null;
    return PoiPackMeta(id, v, kv['coverage'] ?? '');
  }

  /// The meta line among the first lines of [bytes], or null.
  static PoiPackMeta? of(Uint8List bytes) {
    var start = 0;
    for (var line = 0; line < 3 && start < bytes.length; line++) {
      var end = start;
      while (end < bytes.length && end - start < 512 && bytes[end] != 0x0A) {
        end++;
      }
      final m = parse(String.fromCharCodes(bytes, start, end));
      if (m != null) return m;
      start = end + 1;
    }
    return null;
  }
}

/// One installed pack (persisted by ReferenceService).
class InstalledPoiPack {
  /// Catalogue entry id, e.g. "playground-north-america".
  final String id;
  final String categoryId;

  /// Data date (the file header's date).
  final DateTime date;
  final int count;
  final int bytes;

  /// Pack version (0 = unknown, e.g. a file without a meta line).
  final int version;

  /// SHA-256 of the downloaded file as listed in the catalogue ('' = unknown).
  final String sha256;

  const InstalledPoiPack({
    required this.id,
    required this.categoryId,
    required this.date,
    required this.count,
    required this.bytes,
    this.version = 0,
    this.sha256 = '',
  });

  Map<String, Object?> toJson() => {
        'id': id,
        'category': categoryId,
        'date': date.toIso8601String().substring(0, 10),
        'count': count,
        'bytes': bytes,
        'version': version,
        'sha256': sha256,
      };

  static InstalledPoiPack? fromJson(Object? j) {
    if (j is! Map) return null;
    final id = j['id'], cat = j['category'], date = DateTime.tryParse('${j['date']}');
    final count = j['count'], bytes = j['bytes'], version = j['version'], sha = j['sha256'];
    if (id is! String || id.isEmpty || cat is! String || date == null || count is! num || bytes is! num) return null;
    return InstalledPoiPack(
        id: id,
        categoryId: cat,
        date: date,
        count: count.toInt(),
        bytes: bytes.toInt(),
        version: version is num ? version.toInt() : 0,
        sha256: sha is String ? sha : '');
  }

  @override
  String toString() => 'InstalledPoiPack($id, $categoryId, $count)';
}

/// Safe file-name stem for a pack id (ids come from a downloaded catalogue).
String packFileStem(String id) => id.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

/// Whether pack [id] covers the whole world (e.g. "playground-world"): such
/// a table makes every regional pack of its category redundant.
bool isWorldPack(String id) => id.endsWith('-world');

/// Gzip magic bytes (packs are published as `.tsv.gz`).
bool isGzip(Uint8List b) => b.length >= 2 && b[0] == 0x1F && b[1] == 0x8B;

/// The header of a normalized file, or null when [bytes] isn't one.
RefFileHeader? refFileHeaderOf(Uint8List bytes) {
  var end = 0;
  while (end < bytes.length && end < 512 && bytes[end] != 0x0A) {
    end++;
  }
  return RefFileHeader.parse(String.fromCharCodes(bytes, 0, end));
}

/// Checks that [bytes] (already decompressed) is a pack for [categoryId];
/// returns its header or throws [FormatException].
RefFileHeader validatePack(Uint8List bytes, String categoryId) {
  final h = refFileHeaderOf(bytes);
  if (h == null) throw const FormatException('not a POI pack (bad header)');
  if (h.categoryId != categoryId) {
    throw FormatException('pack is for "${h.categoryId}", expected "$categoryId"');
  }
  if (h.count <= 0) throw const FormatException('empty POI pack');
  return h;
}

/// Concatenates normalized files into one buffer `RefTable.fromBytes` can
/// index: a line break is put between files that don't end with one; the
/// later files' header lines start with '#', which the table skips (the first
/// file's header stays the table's header).
Uint8List concatRefFiles(List<Uint8List> files) {
  final nonEmpty = files.where((f) => f.isNotEmpty).toList();
  if (nonEmpty.length == 1) return nonEmpty.first;
  var len = 0;
  for (final f in nonEmpty) {
    len += f.length + (f.last == 0x0A ? 0 : 1);
  }
  final out = Uint8List(len);
  var at = 0;
  for (final f in nonEmpty) {
    out.setRange(at, at + f.length, f);
    at += f.length;
    if (f.last != 0x0A) out[at++] = 0x0A;
  }
  return out;
}

/// Data date + version of a table (bundled or installed), for comparisons.
typedef PoiDataStamp = ({DateTime date, int version});

/// True when [a] is newer data than [b]: a higher version, or (when either
/// version is unknown = 0) a later date.
bool isNewerStamp(PoiDataStamp a, PoiDataStamp b) {
  if (a.version > 0 && b.version > 0 && a.version != b.version) return a.version > b.version;
  return _ymd(a.date).compareTo(_ymd(b.date)) > 0;
}

String _ymd(DateTime d) => d.toIso8601String().substring(0, 10);

/// Which files make up a pack-enabled category's ONE merged table.
class PackSources {
  /// Merge the bundled table (false when there is none, or when an installed
  /// copy of its pack is newer and replaces it — never both).
  final bool useBundled;

  /// Installed packs to merge, in installation order.
  final List<InstalledPoiPack> packs;

  /// Installed packs that are not used and never will be: copies of the
  /// bundled table's pack that are NOT newer than the bundled table (an app
  /// update shipped fresher data), and regional packs while a world table is
  /// in use (it contains their rows) — safe to delete (ReferenceService does
  /// so at start-up).
  final List<InstalledPoiPack> stale;

  const PackSources({required this.useBundled, required this.packs, this.stale = const []});

  /// Nothing to load.
  bool get isEmpty => !useBundled && packs.isEmpty;

  @override
  String toString() => 'PackSources(bundled: $useBundled, packs: $packs, stale: $stale)';
}

/// The single rule deciding what is merged for a category with POI packs:
///
/// * every installed pack except a copy of the bundled table's pack
///   ([bundledPack], published under the same id) is merged;
/// * that copy replaces the bundled table only when it is NEWER
///   ([isNewerStamp]); otherwise it is ignored ([PackSources.stale]) and the
///   bundled table is used — bundled and its own pack are never both merged;
/// * a WORLD table ([isWorldPack]: the bundled one, its newer installed copy,
///   or — without bundled world data — an installed world pack) is used
///   ALONE: every other pack of the category is stale (it would only
///   duplicate rows). An installed "playground-europe" from older app
///   versions is migrated away this way.
///
/// [hasBundled]: the app has a bundled table for the category (false on
/// builds without it). Pure; ReferenceService only feeds it its records.
PackSources selectPackSources({
  required bool hasBundled,
  ({String packId, PoiDataStamp stamp})? bundledPack,
  required List<InstalledPoiPack> installed,
}) {
  InstalledPoiPack? replacement;
  final stale = <InstalledPoiPack>[];
  final others = <InstalledPoiPack>[];
  for (final p in installed) {
    if (bundledPack != null && hasBundled && p.id == bundledPack.packId) {
      if (isNewerStamp((date: p.date, version: p.version), bundledPack.stamp)) {
        replacement = p;
      } else {
        stale.add(p);
      }
    } else {
      others.add(p);
    }
  }
  final useBundled = hasBundled && replacement == null;
  // The world table in use, if any: the bundled one, its newer copy, or
  // (no bundled world) the last-installed world pack.
  final bundledIsWorld = bundledPack != null && isWorldPack(bundledPack.packId);
  InstalledPoiPack? world;
  var worldIsBundled = false;
  if (useBundled && bundledIsWorld) {
    worldIsBundled = true;
  } else if (replacement != null && isWorldPack(replacement.id)) {
    world = replacement;
  } else {
    for (final p in others) {
      if (isWorldPack(p.id)) world = p;
    }
  }
  if (worldIsBundled || world != null) {
    return PackSources(
      useBundled: worldIsBundled,
      packs: [if (world != null) world],
      stale: [
        for (final p in installed)
          if (!identical(p, world)) p,
      ],
    );
  }
  return PackSources(
    useBundled: useBundled,
    packs: [
      for (final p in installed)
        if (identical(p, replacement) || others.contains(p)) p,
    ],
    stale: stale,
  );
}

/// What the catalogue screen shows for one pack entry.
enum PoiPackState {
  /// Not installed (and not the bundled data, or newer than it): "Download".
  notInstalled,

  /// Installed and the catalogue has nothing newer.
  upToDate,

  /// The catalogue has a newer version: "Update available (date)".
  updateAvailable,

  /// The entry is the bundled table's pack and the app's built-in copy is as
  /// new or newer: nothing to download ("Built in").
  builtIn,
}

/// Compares a catalogue entry ([catalog]: its `updated` date + `version`,
/// plus its [catalogSha256]) with what the phone has: the [installed] pack of
/// the same id, and — when the entry is the bundled table's pack — the
/// [bundled] stamp.
PoiPackState poiPackState({
  required PoiDataStamp catalog,
  String catalogSha256 = '',
  InstalledPoiPack? installed,
  PoiDataStamp? bundled,
}) {
  // What the phone actually uses: the download if it beats the bundled copy.
  final have = installed == null ? null : (date: installed.date, version: installed.version);
  final usingDownload = have != null && (bundled == null || isNewerStamp(have, bundled));
  final current = usingDownload ? have : bundled;
  if (current == null) return PoiPackState.notInstalled;
  final changed = usingDownload &&
      catalog.version == 0 &&
      catalogSha256.isNotEmpty &&
      installed!.sha256.isNotEmpty &&
      catalogSha256 != installed.sha256 &&
      !isNewerStamp(current, catalog);
  if (isNewerStamp(catalog, current) || changed) return PoiPackState.updateAvailable;
  return usingDownload ? PoiPackState.upToDate : PoiPackState.builtIn;
}
