import '../models/map_catalog.dart';
import '../models/poi_category.dart';
import '../refdata/poi_pack.dart';
import 'map_download_service.dart';
import 'reference_service.dart';

/// Whether catalogue entry [e] is a regional pack that the WORLD table this
/// phone uses already contains (the built-in "playground-world", or an
/// installed world pack): it is never downloaded or merged — it would only
/// duplicate rows (see `selectPackSources`).
bool poiPackCoveredByWorld(MapCatalogPoiPack e, PoiPackRegistry reg) {
  final cat = PoiCategory.byId(e.category);
  if (cat == null || isWorldPack(e.id)) return false;
  final b = reg.bundledPack(cat);
  if (b != null && isWorldPack(b.packId)) return true;
  return reg.installedPacks(cat).any((p) => isWorldPack(p.id));
}

/// What the POI-pack list shows for one catalogue entry: compares the entry's
/// `updated` / `version` / `sha256` with the installed pack of the same id and,
/// for the bundled table's pack (the world), the built-in data ([poiPackState]).
/// A regional pack the world table covers ([poiPackCoveredByWorld]) is
/// [PoiPackState.builtIn]: nothing to download.
PoiPackState poiPackStateFor(MapCatalogPoiPack e, PoiPackRegistry reg) {
  final cat = PoiCategory.byId(e.category);
  if (cat == null) return PoiPackState.notInstalled;
  if (poiPackCoveredByWorld(e, reg)) return PoiPackState.builtIn;
  InstalledPoiPack? inst;
  for (final p in reg.installedPacks(cat)) {
    if (p.id == e.id) inst = p;
  }
  final b = reg.bundledPack(cat);
  return poiPackState(
    catalog: (date: DateTime.tryParse(e.updated) ?? DateTime.utc(1970), version: e.version),
    catalogSha256: e.sha256,
    installed: inst,
    bundled: b != null && b.packId == e.id ? b.stamp : null,
  );
}

/// The data a pack-enabled category uses on this phone, for a settings
/// subtitle: [date] = the data date of the main table (the bundled one, or the
/// installed copy of its pack when that is newer — [updated]); without bundled
/// data, the newest installed pack's date. [extraPacks] = other installed packs.
typedef PoiDataSummary = ({DateTime? date, bool updated, int extraPacks});

/// Only packs actually merged count ([selectPackSources]): regional packs a
/// world table makes redundant are not "extra".
PoiDataSummary poiDataSummary(PoiCategory c, PoiPackRegistry reg) {
  final b = reg.bundledPack(c);
  final used = selectPackSources(hasBundled: b != null, bundledPack: b, installed: reg.installedPacks(c));
  DateTime? date = used.useBundled ? b?.stamp.date : null;
  var updated = false;
  var extra = 0;
  for (final p in used.packs) {
    if (b != null && (p.id == b.packId || isWorldPack(p.id))) {
      // The download replaces the built-in table (its newer copy, or a world
      // pack replacing a regional built-in table).
      date = p.date;
      updated = true;
    } else {
      extra++;
      if (b == null && (date == null || p.date.isAfter(date))) date = p.date;
    }
  }
  return (date: date, updated: updated, extraPacks: extra);
}

/// Result of checking the catalogue for one category ([PoiPackUpdater.check]).
class PoiPackUpdatePlan {
  final PoiCategory category;

  /// Catalogue entries this phone uses (the bundled table's pack + installed
  /// packs) that the catalogue lists.
  final int listed;

  /// The listed entries with newer data ([PoiPackState.updateAvailable]).
  final List<MapCatalogPoiPack> updates;

  const PoiPackUpdatePlan(this.category, this.listed, this.updates);

  bool get upToDate => updates.isEmpty;

  /// Total download size of [updates].
  int get bytes => updates.fold(0, (s, e) => s + e.downloadBytes);
}

/// Pure: which catalogue entries of [c] this phone uses, and which of them
/// have an update. Packs the phone does not have (other regions) are NOT
/// offered here — they are installed from Offline maps → POI packs.
PoiPackUpdatePlan planPackUpdates(MapCatalog catalog, PoiCategory c, PoiPackRegistry reg) {
  final bundledId = reg.bundledPack(c)?.packId;
  final have = {for (final p in reg.installedPacks(c)) p.id};
  var listed = 0;
  final updates = <MapCatalogPoiPack>[];
  final seen = <String>{};
  for (final e in catalog.poiPacks) {
    if (e.category != c.id || !seen.add(e.id)) continue;
    if (e.id != bundledId && !have.contains(e.id)) continue;
    if (poiPackCoveredByWorld(e, reg)) continue; // redundant: never updated
    listed++;
    if (poiPackStateFor(e, reg) == PoiPackState.updateAvailable) updates.add(e);
  }
  return PoiPackUpdatePlan(c, listed, updates);
}

/// "Update" for a pack-enabled category (playgrounds) in Settings: on an
/// explicit tap, fetches the offline-map catalogue ([check]) and installs the
/// newer packs ([install]) through [MapDownloadService]'s verified, resumable
/// POI-pack pipeline — the same code as Offline maps → POI packs. No
/// background checks; no download code of its own.
class PoiPackUpdater {
  final MapDownloadService? _downloads;
  final PoiPackRegistry? _packs;

  PoiPackUpdater({MapDownloadService? downloads, PoiPackRegistry? packs})
      : _downloads = downloads,
        _packs = packs;

  MapDownloadService get downloads => _downloads ?? MapDownloadService.instance;
  PoiPackRegistry get packs => _packs ?? ReferenceService.instance;

  /// Fetches the catalogue (network) and plans the updates of [c]. Throws
  /// [MapDownloadException] with a user-facing message (offline, no
  /// catalogue…). A download already running is fine: [install] queues.
  Future<PoiPackUpdatePlan> check(PoiCategory c) async {
    final catalog = await downloads.fetchCatalog();
    return planPackUpdates(catalog, c, packs);
  }

  /// Queues [plan]'s updates in the offline-download list (after anything
  /// already in it; they run one at a time) and waits for them. Returns the
  /// installed packs; fewer than planned when the user paused / removed one
  /// (resume it in Offline maps). Throws [MapDownloadException] on the first
  /// failure (the rest stay in the list), or when a pack is already in it.
  Future<List<InstalledPoiPack>> install(PoiPackUpdatePlan plan) async {
    final results = <Future<DownloadOutcome>>[];
    for (final e in plan.updates) {
      results.add((await downloads.enqueue(downloads.poiPackJob(e))).result);
    }
    final out = <InstalledPoiPack>[];
    for (final r in results) {
      final o = await r;
      if (o.error != null) throw MapDownloadException(o.error!);
      final p = o.installed;
      if (p is! InstalledPoiPack) break; // paused / cancelled / removed
      out.add(p);
    }
    return out;
  }
}
