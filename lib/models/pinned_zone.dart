/// A pinned activation zone: the reference it belongs to, with enough to
/// reload its zone without searching the reference table (category, code,
/// name, position). Pure Dart — persisted as a small JSON-able map.
library;

import 'ham_ref.dart';
import 'poi_category.dart';
import 'poi_hit.dart';
import 'poi_user_data.dart' show poiRefId;

class PinnedZoneRef {
  final PoiCategory category;
  final String ref;
  final String name;
  final double lat;
  final double lon;

  const PinnedZoneRef({
    required this.category,
    required this.ref,
    required this.name,
    required this.lat,
    required this.lon,
  });

  factory PinnedZoneRef.ofHit(PoiHit h) =>
      PinnedZoneRef(category: h.category, ref: h.ref!.ref, name: h.ref!.name, lat: h.ref!.lat, lon: h.ref!.lon);

  /// Identity: category + normalised reference code (letter case ignored).
  String get key => keyOf(category, ref);

  static String keyOf(PoiCategory c, String ref) => '${c.id}:${poiRefId(ref)}';

  static String keyOfHit(PoiHit h) => h.isRef ? keyOf(h.category, h.ref!.ref) : '';

  /// "SP/BZ-005 Turbacz".
  String get label => name.isEmpty ? ref : '$ref $name';

  /// A hit for the zone loaders (distance / bearing from the point itself).
  PoiHit toHit() => PoiHit.ref(category, HamRef(ref: ref, name: name, lat: lat, lon: lon), lat, lon, distKm: 0);

  Map<String, Object?> toJson() => {
        'c': category.id,
        'r': ref,
        'n': name,
        'la': (lat * 1e6).round() / 1e6,
        'lo': (lon * 1e6).round() / 1e6,
      };

  /// Null for anything malformed or of an unknown / non-reference category.
  static PinnedZoneRef? fromJson(Object? j) {
    if (j is! Map) return null;
    final c = PoiCategory.byId('${j['c']}');
    final r = j['r'], n = j['n'], la = j['la'], lo = j['lo'];
    if (c == null || !c.isReference || r is! String || r.trim().isEmpty || la is! num || lo is! num) return null;
    if (la.abs() > 90 || lo.abs() > 180) return null;
    return PinnedZoneRef(category: c, ref: r, name: n is String ? n : '', lat: la.toDouble(), lon: lo.toDouble());
  }

  /// Decodes a stored list: malformed entries and duplicates dropped, at most
  /// [max] kept (first ones win).
  static List<PinnedZoneRef> decodeList(Object? stored, int max) {
    if (stored is! List) return [];
    final out = <PinnedZoneRef>[];
    final seen = <String>{};
    for (final e in stored) {
      final p = fromJson(e);
      if (p == null || !seen.add(p.key)) continue;
      out.add(p);
      if (out.length >= max) break;
    }
    return out;
  }

  @override
  bool operator ==(Object other) => other is PinnedZoneRef && other.key == key;

  @override
  int get hashCode => key.hashCode;
}
