/// One nearby point of interest, of any category (city, port, or ham reference),
/// with its distance and bearing from the query point. Pure Dart.
library;

import '../utils/geo_utils.dart';
import 'city.dart';
import 'ham_ref.dart';
import 'poi_category.dart';
import 'poi_user_data.dart';

class PoiHit {
  final PoiCategory category;
  final double distKm;
  final double bearingDeg;

  /// Set for city / port categories.
  final City? city;

  /// Set for amateur-radio reference categories.
  final HamRef? ref;

  const PoiHit._(this.category, this.distKm, this.bearingDeg, this.city, this.ref);

  factory PoiHit.city(PoiCategory c, City city, double fromLat, double fromLon,
          {double? distKm}) =>
      PoiHit._(c, distKm ?? haversineKm(fromLat, fromLon, city.lat, city.lon),
          bearing(fromLat, fromLon, city.lat, city.lon), city, null);

  factory PoiHit.ref(PoiCategory c, HamRef ref, double fromLat, double fromLon,
          {double? distKm}) =>
      PoiHit._(c, distKm ?? haversineKm(fromLat, fromLon, ref.lat, ref.lon),
          bearing(fromLat, fromLon, ref.lat, ref.lon), null, ref);

  bool get isRef => ref != null;
  String get name => ref?.name ?? city!.name;
  double get lat => ref?.lat ?? city!.lat;
  double get lon => ref?.lon ?? city!.lon;

  /// Short one-line label: "SP/BZ-005 Turbacz" for references, the name
  /// otherwise; amenities (playgrounds) have no meaningful code: their name,
  /// else the category's noun ("Playground").
  String get label {
    if (!isRef) return name;
    if (category.kind == PoiKind.amenity) return ref!.name.isNotEmpty ? ref!.name : amenityNoun(category);
    return '${ref!.ref} ${ref!.name}';
  }

  /// Id for favourites / notes: the reference code ([poiRefId]) or
  /// [poiPlaceId] of the name and coordinates (cities, ports, …).
  String get userId => isRef ? poiRefId(ref!.ref) : poiPlaceId(city!.name, city!.lat, city!.lon);

  /// "lat, lon" with 5 decimals — pasteable into Google Maps / hiking maps.
  String get coordsText => '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}';
}

/// Singular noun for an amenity POI without a name ("Playground").
String amenityNoun(PoiCategory c) => switch (c) {
      PoiCategory.playground => 'Playground',
      _ => c.label,
    };
