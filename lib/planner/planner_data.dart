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
  Future<PoiSource?> load(PoiCategory c);

  /// Frees a category's data where possible.
  void unload(PoiCategory c);
}

/// The real data: bundled reference tables + city / port lists.
class ServicePlannerData implements PlannerData {
  ServicePlannerData();

  // Cities are parsed only when a city chip is first enabled — keeps the
  // page's start fast (≈ 16 MB of city/port TSV, parsed on the main thread on
  // web).
  Future<void>? _citiesLoading;

  @override
  List<PoiCategory> get categories => [
        for (final c in PoiCategory.values)
          if (!c.isReference || ReferenceService.instance.hasData(c)) c,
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
    // Console timing (web: compute() runs on the main thread, so this is the
    // time the page is blocked).
    debugPrint('[planner] ${c.id}: ${src?.length ?? 0} points, '
        'load ${tLoad}ms + cluster index ${sw.elapsedMilliseconds - tLoad}ms');
    return src;
  }

  Future<PoiSource?> _loadCities(PoiCategory c, CityMode mode) async {
    final cs = CityService.instance;
    await (_citiesLoading ??= cs.load());
    // CityService.load() awaits only the large list; the others are parsed in
    // the background right after it. Wait briefly (bounded) for them.
    var list = cs.allForMode(mode);
    for (var i = 0; list.isEmpty && i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      list = cs.allForMode(mode);
    }
    return list.isEmpty ? null : CityPoiSource(c, list);
  }

  @override
  void unload(PoiCategory c) {
    if (c.isReference) ReferenceService.instance.unload(c);
  }
}
