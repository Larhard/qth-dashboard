import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;

import '../theme/palette.dart';
import '../utils/geo_area.dart';

/// The area a searched locator / MGRS reference / coordinates cover (the
/// precision its notation suggests): a translucent outline in the waypoint
/// colour, plus a cross at the point it names. Not tappable.
class SearchAreaLayer extends StatelessWidget {
  final GeoArea area;
  final bool dayMode;

  const SearchAreaLayer({super.key, required this.area, required this.dayMode});

  /// Outline and fill colours (exposed for tests; night: red only).
  static ({Color fill, Color border}) colors(bool dayMode) {
    final c = Palette.of(dayMode).nav;
    return (fill: c.withValues(alpha: 0.12), border: c);
  }

  @override
  Widget build(BuildContext context) {
    final c = colors(dayMode);
    return IgnorePointer(
      child: Stack(children: [
        PolygonLayer(polygons: [
          Polygon(
            points: [for (final p in area.corners) LatLng(p.lat, p.lon)],
            color: c.fill,
            borderColor: c.border,
            borderStrokeWidth: 2,
          ),
        ]),
        MarkerLayer(markers: [
          Marker(
            point: LatLng(area.lat, area.lon),
            width: 22,
            height: 22,
            child: Icon(Icons.add, key: const ValueKey('searchAreaCentre'), size: 22, color: c.border),
          ),
        ]),
      ]),
    );
  }
}

/// The bounds to fit [area] in view.
({double south, double west, double north, double east}) searchAreaBounds(GeoArea area) =>
    (south: area.south, west: area.west, north: area.north, east: area.east);
