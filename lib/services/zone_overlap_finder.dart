/// "Find overlapping": references near a zone whose activation zones overlap
/// it — the places where one activation counts for several programs.
///
/// Only on the user's tap. Candidates come from the reference tables already
/// loaded for the map (grid lookup [RefTable.indicesInBounds] around the
/// zone — no table scan), nearest first, at most
/// [ZoneTuning.overlapMaxCandidates]. Circles and bundled summit zones work
/// offline; park boundaries come from the saved ones, and — only when the
/// device is online — up to [ZoneTuning.overlapMaxParks] nearest parks are
/// looked up (one Overpass request each, cached). The overlap tests run in a
/// background isolate on the phone when the shapes are large.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../config/tuning.dart';
import '../map/activation_zone.dart';
import '../map/zone_geometry.dart';
import '../models/pinned_zone.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../refdata/ref_table.dart';
import 'activation_zone_service.dart';
import 'network_status.dart';

/// One nearby reference and whether its zone overlaps.
class OverlapResult {
  final PoiHit hit;

  /// Its zone (shown → usable for pinning without a reload).
  final ZoneState zone;

  /// True: overlaps; false: does not; null: unknown (no boundary).
  final bool? overlaps;

  /// The overlap involves a summit or park zone (not two exact circles).
  final bool estimated;

  const OverlapResult(this.hit, this.zone, this.overlaps, {this.estimated = false});

  /// Why the overlap is unknown.
  ZoneUnavailable? get reason => overlaps == null ? zone.reason : null;
}

/// The outcome of one search.
class OverlapSearch {
  /// Overlapping references (nearest first), then those that could not be
  /// checked (no boundary).
  final List<OverlapResult> results;

  /// References looked at.
  final int checked;

  /// Categories searched (those loaded on the map with a drawable zone).
  final List<PoiCategory> categories;

  /// The device was offline: parks only from saved boundaries.
  final bool offline;

  const OverlapSearch(this.results, {this.checked = 0, this.categories = const [], this.offline = false});

  List<OverlapResult> get overlapping => [for (final r in results) if (r.overlaps == true) r];
  List<OverlapResult> get unknown => [for (final r in results) if (r.overlaps == null) r];
}

typedef OverlapRunner = Future<List<bool>> Function(GeoRegion base, List<GeoRegion> others, int points);

List<bool> _overlapBatch((GeoRegion, List<GeoRegion>) a) => [for (final o in a.$2) zonesOverlap(a.$1, o)];

Future<List<bool>> _defaultRunner(GeoRegion base, List<GeoRegion> others, int points) async {
  if (!kIsWeb && points > ZoneTuning.backgroundPoints) return compute(_overlapBatch, (base, others));
  return _overlapBatch((base, others));
}

class ZoneOverlapFinder {
  ZoneOverlapFinder({ActivationZoneService? service, Future<bool?> Function()? isOnline, OverlapRunner? runner})
      : _serviceOverride = service,
        _isOnline = isOnline ?? NetworkStatus.isOnline,
        _runner = runner ?? _defaultRunner;

  final ActivationZoneService? _serviceOverride;
  final Future<bool?> Function() _isOnline;
  final OverlapRunner _runner;
  ActivationZoneService get _service => _serviceOverride ?? ActivationZoneService.instance;

  /// Nearby references of [tables] (excluding [base] itself), nearest first:
  /// the reference points within [ZoneTuning.overlapSearchM] of the zone's
  /// bounding box. Grid lookup per table; no full scan.
  static List<PoiHit> candidates(PoiHit base, ActivationZoneShape shape, Map<PoiCategory, RefTable> tables) {
    final b = regionBounds(regionOfShape(shape));
    if (b == null) return const [];
    final dLat = ZoneTuning.overlapSearchM / 111195.0;
    final midLat = (b.south + b.north) / 2;
    final dLon = dLat / math.max(0.01, math.cos(midLat * math.pi / 180));
    final baseKey = PinnedZoneRef.keyOfHit(base);
    final out = <PoiHit>[];
    for (final e in tables.entries) {
      final c = e.key;
      if (!c.isReference) continue;
      final t = e.value;
      final rows = t.indicesInBounds(math.max(-90, b.south - dLat), b.west - dLon, math.min(90, b.north + dLat),
          b.east + dLon,
          limit: 2000);
      for (final i in rows) {
        final row = t.row(i);
        if (zonePlanFor(c, row.ref) == null) continue;
        final h = PoiHit.ref(c, row, base.lat, base.lon);
        if (PinnedZoneRef.keyOfHit(h) == baseKey) continue;
        out.add(h);
      }
    }
    out.sort((p, q) => p.distKm.compareTo(q.distKm));
    return out.length > ZoneTuning.overlapMaxCandidates ? out.sublist(0, ZoneTuning.overlapMaxCandidates) : out;
  }

  /// Checks the [candidates] of [base] (whose zone is [shape]).
  Future<OverlapSearch> find(PoiHit base, ActivationZoneShape shape, Map<PoiCategory, RefTable> tables) async {
    final cands = candidates(base, shape, tables);
    final cats = [
      for (final c in PoiCategory.values)
        if (tables.containsKey(c) && c.isReference) c,
    ];
    if (cands.isEmpty) return OverlapSearch(const [], categories: cats);

    final parks = cands.where((h) => zonePlanFor(h.category, h.ref!.ref)!.source == ZoneSource.park).toList();
    final online = parks.isEmpty ? null : await _isOnline();
    var onlineParks = online == false ? 0 : ZoneTuning.overlapMaxParks;

    final states = <ZoneState>[];
    for (final h in cands) {
      final plan = zonePlanFor(h.category, h.ref!.ref)!;
      final now = ActivationZoneService.immediate(h, plan);
      if (now != null) {
        states.add(now);
        continue;
      }
      var cacheOnly = true;
      if (plan.source == ZoneSource.park && onlineParks > 0) {
        onlineParks--;
        cacheOnly = false;
      }
      try {
        states.add(await _service.load(h, plan, parkCacheOnly: cacheOnly));
      } catch (_) {
        states.add(ZoneState(h, plan, ZoneStatus.unavailable, reason: ZoneUnavailable.busy));
      }
    }

    final baseRegion = regionOfShape(shape);
    final shown = <int>[];
    final regions = <GeoRegion>[];
    var points = shape.pointCount;
    for (var i = 0; i < states.length; i++) {
      final s = states[i].shape;
      if (s == null) continue;
      shown.add(i);
      regions.add(regionOfShape(s));
      points += s.pointCount;
    }
    final hits = regions.isEmpty ? const <bool>[] : await _runner(baseRegion, regions, points);

    final overlapping = <OverlapResult>[];
    for (var k = 0; k < shown.length; k++) {
      if (!hits[k]) continue;
      final i = shown[k];
      final s = states[i].shape!;
      overlapping.add(OverlapResult(cands[i], states[i], true,
          estimated: s.source != ZoneSource.circle || shape.source != ZoneSource.circle));
    }
    final unknown = <OverlapResult>[
      for (var i = 0; i < states.length; i++)
        if (states[i].shape == null && states[i].status == ZoneStatus.unavailable &&
            states[i].plan?.source == ZoneSource.park)
          OverlapResult(cands[i], states[i], null, estimated: true),
    ];
    return OverlapSearch([...overlapping, ...unknown],
        checked: cands.length, categories: cats, offline: online == false);
  }
}
