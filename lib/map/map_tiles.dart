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

/// Where raster tiles come from. Sealed: [NoTiles], [OnlineTiles], [ProviderTiles].
sealed class MapTiles {
  const MapTiles();

  /// Text that must stay visible while these tiles are shown (empty = none).
  String get attribution;

  /// Highest zoom the source has real tiles for (deeper zooms upscale).
  int get maxNativeZoom;
}

/// Vector basemap only (the phone without an imported MBTiles file).
class NoTiles extends MapTiles {
  const NoTiles();
  @override
  String get attribution => '';
  @override
  int get maxNativeZoom => 0;
}

/// Online XYZ tiles (web planner only — the phone never uses the network for
/// maps). Interactive viewing only; no prefetch / bulk download.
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

  const OnlineTiles({
    required this.urlTemplate,
    required this.attribution,
    this.userAgentPackageName = 'qth_dashboard',
    this.maxNativeZoom = 19,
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

  @override
  bool operator ==(Object other) =>
      other is OnlineTiles && other.urlTemplate == urlTemplate && other.attribution == attribution;
  @override
  int get hashCode => Object.hash(urlTemplate, attribution);
}

/// Tiles from a provider built by the caller (phone: an MBTiles provider over
/// a file the user imported). [attribution] comes from the file's metadata.
class ProviderTiles extends MapTiles {
  final TileProvider provider;
  @override
  final String attribution;
  @override
  final int maxNativeZoom;
  final int minNativeZoom;

  const ProviderTiles({
    required this.provider,
    this.attribution = '',
    this.maxNativeZoom = 19,
    this.minNativeZoom = 0,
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

/// The night [ColorFilter] for raster tiles (see [nightTileMatrix]).
ColorFilter nightTileFilter() => ColorFilter.matrix(nightTileMatrix());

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
