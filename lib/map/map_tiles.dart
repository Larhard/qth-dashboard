/// Raster tile source for [QthMap] (none / online URL / injected provider) and
/// the night-mode recolouring of tiles.
///
/// Web-safe: this file never names a concrete platform provider. The phone
/// builds its MBTiles provider (flutter_map_mbtiles, sqlite — phone-only) and
/// passes it as [ProviderTiles]; the web planner uses [OnlineTiles].
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart' show TileProvider;

import '../config/tuning.dart';
import '../models/map_catalog.dart' show MapBounds;

export '../models/map_catalog.dart' show MapBounds;

/// OpenStreetMap's copyright and licence page.
final osmCopyrightUrl = Uri.parse('https://www.openstreetmap.org/copyright');

/// The page a tap on the attribution line [attribution] opens: the OSM
/// copyright page for OpenStreetMap-based data (OSM, OpenTopoMap, offline map
/// files whose attribution mentions OpenStreetMap); null otherwise (no link).
Uri? attributionLinkFor(String attribution) =>
    attribution.toLowerCase().contains('openstreetmap') ? osmCopyrightUrl : null;

/// Credit for OpenStreetMap-derived POIs (playgrounds) on a map whose tiles
/// don't already credit OpenStreetMap (ODbL attribution).
const osmPoiAttribution = 'POI © OpenStreetMap contributors';

/// The map's attribution line: the [tiles]' credit, plus
/// [osmPoiAttribution] when an OSM-derived POI layer is shown ([osmPoi]) and
/// the tiles' credit doesn't name OpenStreetMap (bundled basemap, GUGiK
/// aerial photo, an offline file without OSM data).
String mapAttributionText(String tiles, {required bool osmPoi}) {
  if (!osmPoi || tiles.toLowerCase().contains('openstreetmap')) return tiles;
  return tiles.isEmpty ? osmPoiAttribution : '$tiles | $osmPoiAttribution';
}

/// Where raster tiles come from. Sealed: [NoTiles], [OnlineTiles], [ProviderTiles].
sealed class MapTiles {
  const MapTiles();

  /// Text that must stay visible while these tiles are shown (empty = none).
  String get attribution;

  /// Highest zoom the source has real tiles for (deeper zooms upscale).
  int get maxNativeZoom;

  /// Area with tiles; none are requested outside it. Null = the whole world.
  MapBounds? get bounds => null;

  /// Aerial photos (orthophoto) rather than map paper: night mode keeps their
  /// luminance instead of inverting it ([nightPhotoMatrix]).
  bool get photo => false;
}

/// Vector basemap only (the phone without an imported MBTiles file).
class NoTiles extends MapTiles {
  const NoTiles();
  @override
  String get attribution => '';
  @override
  int get maxNativeZoom => 0;
}

/// Online XYZ tiles (web planner; on the phone only an online layer the user
/// picks while connected — the phone map never needs them). Interactive
/// viewing only; no prefetch / bulk download.
class OnlineTiles extends MapTiles {
  /// e.g. `https://tile.openstreetmap.org/{z}/{x}/{y}.png`.
  final String urlTemplate;
  @override
  final String attribution;

  /// Sent as `flutter_map (<package>)` User-Agent on native platforms; browsers
  /// send their own User-Agent and Referer.
  final String userAgentPackageName;
  @override
  final int maxNativeZoom;
  @override
  final MapBounds? bounds;
  @override
  final bool photo;

  const OnlineTiles({
    required this.urlTemplate,
    required this.attribution,
    this.userAgentPackageName = 'qth_dashboard',
    this.maxNativeZoom = 19,
    this.bounds,
    this.photo = false,
  });

  /// OpenStreetMap standard tiles (tile usage policy: attribution, no bulk use).
  static const osm = OnlineTiles(
    urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    attribution: '© OpenStreetMap contributors',
  );

  /// OpenTopoMap (CC-BY-SA), contours + hill shading — good for SOTA planning.
  static const openTopoMap = OnlineTiles(
    urlTemplate: 'https://tile.opentopomap.org/{z}/{x}/{y}.png',
    attribution: '© OpenStreetMap contributors, SRTM | style © OpenTopoMap (CC-BY-SA)',
    maxNativeZoom: 17,
  );

  /// Same server and tile URLs: the map keeps one tile provider (and HTTP
  /// client) per source.
  bool sameSource(OnlineTiles other) =>
      other.urlTemplate == urlTemplate && other.userAgentPackageName == userAgentPackageName;

  @override
  bool operator ==(Object other) =>
      other is OnlineTiles &&
      other.urlTemplate == urlTemplate &&
      other.attribution == attribution &&
      other.userAgentPackageName == userAgentPackageName &&
      other.maxNativeZoom == maxNativeZoom &&
      other.photo == photo &&
      _sameBounds(other.bounds, bounds);
  @override
  int get hashCode => Object.hash(urlTemplate, attribution, maxNativeZoom, photo);
}

bool _sameBounds(MapBounds? a, MapBounds? b) =>
    identical(a, b) ||
    (a != null &&
        b != null &&
        a.west == b.west &&
        a.south == b.south &&
        a.east == b.east &&
        a.north == b.north);

/// Tiles from a provider built by the caller (phone: an MBTiles provider over
/// a file the user imported). [attribution] comes from the file's metadata.
class ProviderTiles extends MapTiles {
  final TileProvider provider;
  @override
  final String attribution;
  @override
  final int maxNativeZoom;
  final int minNativeZoom;
  @override
  final MapBounds? bounds;
  @override
  final bool photo;

  const ProviderTiles({
    required this.provider,
    this.attribution = '',
    this.maxNativeZoom = 19,
    this.minNativeZoom = 0,
    this.bounds,
    this.photo = false,
  });
}

/// 4×5 colour matrix used for raster tiles at night: inverted luminance on the
/// red channel only (green = blue = 0), scaled by [brightness]. Light map paper
/// becomes dark red, dark ink becomes brighter red — no greys, no glare.
List<double> nightTileMatrix([double brightness = MapTuning.nightTileBrightness]) {
  final k = brightness;
  return <double>[
    -0.2126 * k, -0.7152 * k, -0.0722 * k, 0, 255 * k, // R' = k·(255 − luminance)
    0, 0, 0, 0, 0, // G' = 0
    0, 0, 0, 0, 0, // B' = 0
    0, 0, 0, 1, 0, // A' = A
  ];
}

/// 4×5 colour matrix for aerial photos at night: luminance (NOT inverted) on
/// the red channel only, scaled by a low [brightness] — dark fields and forest
/// stay near black, roofs and roads become dim red. Inverting a photo (as
/// [nightTileMatrix] does for map paper) gives a glaring negative.
List<double> nightPhotoMatrix([double brightness = MapTuning.nightPhotoBrightness]) {
  final k = brightness;
  return <double>[
    0.2126 * k, 0.7152 * k, 0.0722 * k, 0, 0, // R' = k·luminance
    0, 0, 0, 0, 0, // G' = 0
    0, 0, 0, 0, 0, // B' = 0
    0, 0, 0, 1, 0, // A' = A
  ];
}

/// The night [ColorFilter] for raster tiles: [nightPhotoMatrix] for aerial
/// photos ([photo]), else [nightTileMatrix].
ColorFilter nightTileFilter({bool photo = false}) =>
    ColorFilter.matrix(photo ? nightPhotoMatrix() : nightTileMatrix());

/// Applies a 4×5 colour [matrix] to one ARGB colour the way the engine does
/// (channels 0–255, clamped). For tests and previews.
Color applyColorMatrix(List<double> matrix, Color c) {
  final argb = c.toARGB32();
  final r = ((argb >> 16) & 0xFF).toDouble(), g = ((argb >> 8) & 0xFF).toDouble();
  final b = (argb & 0xFF).toDouble(), a = ((argb >> 24) & 0xFF).toDouble();
  int ch(int row) {
    final m = row * 5;
    final v = matrix[m] * r + matrix[m + 1] * g + matrix[m + 2] * b + matrix[m + 3] * a + matrix[m + 4];
    return v.round().clamp(0, 255);
  }

  return Color.fromARGB(ch(3), ch(0), ch(1), ch(2));
}
