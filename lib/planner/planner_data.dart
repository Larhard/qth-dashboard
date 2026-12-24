/// Where the planner's POI data comes from — an interface so widget tests can
/// inject small fake tables, plus the real implementation over
/// [ReferenceService] (bundled reference lists) and [CityService].
library;

import 'package:flutter/foundation.dart';

import '../map/poi_source.dart';
import '../models/poi_category.dart';
import '../services/city_service.dart';
import '../services/poi_service.dart';
import '../services/reference_service.dart';

abstract class PlannerData {
  /// Categories that have data in this build, in display order.
  List<PoiCategory> get categories;

  /// Date of the bundled reference lists (newest program), or null.
  DateTime? get referenceDate;

  /// Loads one category (once) and returns its map source; null if empty.
  /// Called only for enabled categories — the big bundled tables (e.g. the
  /// world playground table) are fetched when their chip is switched on.
  Future<PoiSource?> load(PoiCategory c);

  /// Frees a category's data where possible.
  void unload(PoiCategory c);

  /// Starts reading [c]'s data ahead of its [load] (web: overlapping reads).
  void prefetch(PoiCategory c);
}

/// The real data: bundled reference tables + city / port lists.
class ServicePlannerData implements PlannerData {
  ServicePlannerData();

  @override
  List<PoiCategory> get categories => [
        for (final c in PoiCategory.values)
          if (!c.hasRefTable || ReferenceService.instance.hasData(c)) c,
      ];

  @override
  DateTime? get referenceDate {
    DateTime? best;
    for (final c in PoiCategory.references) {
      final d = ReferenceService.instance.info(c)?.date;
      if (d != null && (best == null || d.isAfter(best))) best = d;
    }
    return best;
  }

  @override
  Future<PoiSource?> load(PoiCategory c) async {
    final sw = Stopwatch()..start();
    final PoiSource? src;
    final mode = PoiService.cityModeOf(c);
    if (mode != null) {
      src = await _loadCities(c, mode);
    } else {
      final t = await ReferenceService.instance.load(c);
      src = t == null ? null : RefPoiSource(c, t);
    }
    final tLoad = sw.elapsedMilliseconds;
    if (src != null) await clusterIndexFor(src);
    // Console timing (web: wall time of the time-sliced parse and cluster
    // index build — the page stays responsive meanwhile).
    debugPrint('[planner] ${c.id}: ${src?.length ?? 0} points, '
        'load ${tLoad}ms + cluster index ${sw.elapsedMilliseconds - tLoad}ms');
    return src;
  }

  /// Only [mode]'s list is fetched and parsed, when its chip is first
  /// enabled — the lists total ≈ 16 MB and parse on the main thread on web,
  /// so the default set (large cities) must not pull in the others. A failed
  /// load is retried the next time the chip is enabled.
  Future<PoiSource?> _loadCities(PoiCategory c, CityMode mode) async {
    final cs = CityService.instance;
    if (!await cs.loadMode(mode)) return null;
    final list = cs.allForMode(mode);
    return list.isEmpty ? null : CityPoiSource(c, list);
  }

  @override
  void unload(PoiCategory c) {
    if (c.hasRefTable) ReferenceService.instance.unload(c);
  }

  @override
  void prefetch(PoiCategory c) {
    if (c.hasRefTable) ReferenceService.instance.prefetch(c);
  }
}
