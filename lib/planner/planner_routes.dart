/// The web planner's addresses (bookmarkable plain paths, S28):
///
///   /                              the map at the saved view (as before)
///   /map?lat=49.23&lon=19.98&z=12  the map at that place / zoom
///   /poi/sota/SP/TA-010            the map on that reference of that program,
///                                  details open (the program first — one code
///                                  can exist in several programs, e.g. GMA
///                                  and HEMA —, then the ref with its '/');
///                                  a hand-typed /poi/SP/TA-010 is looked up
///                                  in every program (unique → rewritten to
///                                  the full form, several → a choice)
///   /bandplan[?band=20m&region=r1] the bandplan (band opened, region forced)
///   /guides, /guides/sota          the program guides / one program's guide
///   /search?q=Turbacz              the map search with that query
///
/// Anything else is [UnknownLocation] (the map + an "Unknown address" note).
///
/// Pure Dart: parsing and formatting only, no Flutter (the route list is
/// checked against the server config and the offline worker by
/// test/planner_routes_test.dart).
library;

import '../config/tuning.dart' show MapTuning;
import '../models/poi_category.dart';
import '../models/poi_user_data.dart' show poiRefId;

/// First path segments the planner answers besides `/` and `/index.html`.
///
/// THE list: deploy/nginx/qth.conf (index.html for these prefixes only),
/// web/qth_offline.js (the offline worker answers navigations to them with
/// the cached index.html) and the e2e test server repeat it —
/// test/planner_routes_test.dart keeps them in step.
const plannerRoutePrefixes = ['map', 'poi', 'bandplan', 'guides', 'search'];

/// Longest reference / query / band accepted from an address.
const _maxRefLength = 64;
const _maxQueryLength = 200;

sealed class PlannerLocation {
  const PlannerLocation();

  /// The address (path + query, relative to the site root).
  Uri get uri;

  /// Where an in-app "close" leads when there is no earlier history entry.
  PlannerLocation get parent => const MapLocation();

  @override
  String toString() => uri.toString();
}

/// The map; [lat]/[lon]/[zoom] all set (rounded as in the address) or all null.
final class MapLocation extends PlannerLocation {
  final double? lat, lon, zoom;
  const MapLocation() : lat = null, lon = null, zoom = null;
  const MapLocation._(this.lat, this.lon, this.zoom);

  /// The map at a view; values rounded like the address (5 decimals ≈ 1 m,
  /// zoom 2 decimals), so equal addresses compare equal. Null if invalid.
  static MapLocation? at(double lat, double lon, double zoom) {
    if (!lat.isFinite || !lon.isFinite || !zoom.isFinite) return null;
    if (lat.abs() > 90 || zoom < MapTuning.minZoom || zoom > MapTuning.maxZoom) return null;
    final w = lon.abs() <= 180 ? lon : ((lon + 180) % 360 + 360) % 360 - 180;
    return MapLocation._(_round(lat, 5), _round(w, 5), _round(zoom, 2));
  }

  bool get hasView => lat != null;

  @override
  Uri get uri => hasView
      ? Uri(path: '/map', queryParameters: {'lat': _num(lat!), 'lon': _num(lon!), 'z': _num(zoom!)})
      : Uri(path: '/');

  @override
  bool operator ==(Object other) => other is MapLocation && other.lat == lat && other.lon == lon && other.zoom == zoom;
  @override
  int get hashCode => Object.hash('map', lat, lon, zoom);
}

/// A reference (POI) on the map with its details open.
final class PoiLocation extends PlannerLocation {
  /// The reference code as written ("SP/TA-010").
  final String ref;

  /// The program's [PoiCategory.id]. Null only for a hand-typed address
  /// without one (then looked up in every program); every address the
  /// planner writes has it.
  final String? program;
  const PoiLocation(this.ref, {this.program});

  @override
  Uri get uri => Uri(path: [
        '/poi',
        if (program != null) program!,
        ...ref.split('/').map(Uri.encodeComponent),
      ].join('/'));

  @override
  bool operator ==(Object other) =>
      other is PoiLocation && poiRefId(other.ref) == poiRefId(ref) && other.program == program;
  @override
  int get hashCode => Object.hash('poi', poiRefId(ref), program);
}

/// The bandplan; [band] opened (a band id such as "20m"), [region] (1–3)
/// shown instead of the automatic / chosen one.
final class BandplanLocation extends PlannerLocation {
  final String? band;
  final int? region;
  const BandplanLocation({this.band, this.region});

  @override
  Uri get uri {
    final q = {if (band != null) 'band': band!, if (region != null) 'region': 'r$region'};
    return Uri(path: '/bandplan', queryParameters: q.isEmpty ? null : q);
  }

  @override
  bool operator ==(Object other) => other is BandplanLocation && other.band == band && other.region == region;
  @override
  int get hashCode => Object.hash('bandplan', band, region);
}

/// The program guides list, or one program's guide ([program] = a
/// reference [PoiCategory.id]).
final class GuidesLocation extends PlannerLocation {
  final String? program;
  const GuidesLocation({this.program});

  @override
  Uri get uri => Uri(path: program == null ? '/guides' : '/guides/$program');

  @override
  PlannerLocation get parent => program == null ? const MapLocation() : const GuidesLocation();

  @override
  bool operator ==(Object other) => other is GuidesLocation && other.program == program;
  @override
  int get hashCode => Object.hash('guides', program);
}

/// The map search with [query].
final class SearchLocation extends PlannerLocation {
  final String query;
  const SearchLocation(this.query);

  @override
  Uri get uri => Uri(path: '/search', queryParameters: {'q': query});

  @override
  bool operator ==(Object other) => other is SearchLocation && other.query == query;
  @override
  int get hashCode => Object.hash('search', query);
}

/// An address the planner does not know (shown as the map + a note). Keeps
/// the address so the browser's address bar is not rewritten behind the user.
final class UnknownLocation extends PlannerLocation {
  @override
  final Uri uri;
  const UnknownLocation(this.uri);

  @override
  bool operator ==(Object other) => other is UnknownLocation && other.uri == uri;
  @override
  int get hashCode => Object.hash('unknown', uri);
}

/// Reads an address (path relative to the site root + query). Never throws.
PlannerLocation parsePlannerLocation(Uri uri) {
  final List<String> segs;
  try {
    segs = [...uri.pathSegments];
  } on FormatException {
    return UnknownLocation(uri); // bad percent-encoding
  }
  while (segs.isNotEmpty && segs.last.isEmpty) {
    segs.removeLast();
  }
  final Map<String, String> q;
  try {
    q = uri.queryParameters;
  } on FormatException {
    return UnknownLocation(uri);
  }
  if (segs.isEmpty || (segs.length == 1 && segs.first == 'index.html')) return const MapLocation();
  final rest = segs.sublist(1);
  switch (segs.first) {
    case 'map' when rest.isEmpty:
      final lat = double.tryParse(q['lat'] ?? ''), lon = double.tryParse(q['lon'] ?? '');
      final z = double.tryParse(q['z'] ?? q['zoom'] ?? '');
      // A broken view is ignored (the map opens where it was), not an error.
      return (lat == null || lon == null || z == null ? null : MapLocation.at(lat, lon, z)) ?? const MapLocation();
    case 'poi' when rest.isNotEmpty:
      // /poi/<program>/<ref…>; a first segment that is no program id: the
      // whole rest is the ref (hand-typed, looked up in every program).
      final p = rest.length > 1 ? _program(rest.first) : null;
      final ref = (p == null ? rest : rest.sublist(1)).join('/').trim();
      if (ref.isEmpty || ref.length > _maxRefLength || _control.hasMatch(ref)) return UnknownLocation(uri);
      return PoiLocation(ref, program: p);
    case 'bandplan' when rest.isEmpty:
      return BandplanLocation(band: _band(q['band']), region: _region(q['region']));
    case 'guides' when rest.isEmpty:
      return const GuidesLocation();
    case 'guides' when rest.length == 1:
      final p = _program(rest.first);
      return p == null ? UnknownLocation(uri) : GuidesLocation(program: p);
    case 'search' when rest.isEmpty:
      final text = (q['q'] ?? '').trim();
      if (text.isEmpty) return const MapLocation();
      if (text.length > _maxQueryLength || _control.hasMatch(text)) return UnknownLocation(uri);
      return SearchLocation(text);
  }
  return UnknownLocation(uri);
}

final _control = RegExp(r'[\x00-\x1F\x7F]');

/// A reference program's id ("sota"), case-insensitive; null otherwise.
String? _program(String? s) {
  if (s == null) return null;
  final c = PoiCategory.byId(s.trim().toLowerCase());
  return c != null && c.isReference ? c.id : null;
}

/// A band id ("20m", "70cm", "1.2cm"); null when malformed.
String? _band(String? s) {
  final b = s?.trim().toLowerCase();
  if (b == null || b.isEmpty || b.length > 10 || !RegExp(r'^[0-9.]+[a-z]+$').hasMatch(b)) return null;
  return b;
}

/// "r1" / "R2" / "3" → 1–3; null otherwise.
int? _region(String? s) {
  final m = RegExp(r'^[rR]?([123])$').firstMatch(s?.trim() ?? '');
  return m == null ? null : int.parse(m.group(1)!);
}

double _round(double v, int decimals) {
  return double.parse(v.toStringAsFixed(decimals)) + 0.0; // + 0.0: no "-0"
}

/// Shortest text of an already rounded number ("49.23", "12", "-0.5").
String _num(double v) {
  final s = v.toString();
  return s.endsWith('.0') ? s.substring(0, s.length - 2) : s;
}
