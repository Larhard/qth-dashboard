/// Polish aerial photo (orthophoto) from GUGiK's Geoportal WMTS.
///
/// Web-safe (no dart:io, no channels): the phone map's layer menu and later the
/// web planner can both use [GugikOrtho.tiles].
///
/// Derived from GetCapabilities of
/// `https://mapy.geoportal.gov.pl/wss/service/PZGIK/ORTO/WMTS/StandardResolution`
/// (read 2026-12-19): layer `ORTOFOTOMAPA`, style `default`, `image/jpeg`,
/// TileMatrixSet `EPSG:3857` whose matrices `EPSG:3857:0` … `EPSG:3857:19` use
/// the standard Web-Mercator grid (top-left −20037508.34, +20037508.34; 256 px;
/// scale denominators 559082264 / 2^z) — so TileMatrix = `EPSG:3857:{z}`,
/// TileCol = x, TileRow = y of the usual XYZ scheme. GetTile is KVP only (no
/// REST ResourceURL). Matrix limits cover Poland only (WGS84 bbox 13.8–24.4 E,
/// 48.8–55.0 N); outside them the server answers HTTP 200 with an XML
/// ExceptionReport instead of a JPEG.
///
/// Terms: AccessConstraints "brak ograniczeń" (no restrictions); the Geoportal
/// regulations require citing the source → [attribution].
library;

import '../map/map_tiles.dart';
import '../models/map_catalog.dart' show MapBounds;

abstract final class GugikOrtho {
  static const String base = 'https://mapy.geoportal.gov.pl/wss/service/PZGIK/ORTO/WMTS/StandardResolution';
  static const String layer = 'ORTOFOTOMAPA';
  static const String matrixSet = 'EPSG:3857';
  static const String attribution = 'Źródło: Geoportal.gov.pl (GUGiK)';

  /// Deepest TileMatrix in the capabilities.
  static const int maxNativeZoom = 19;

  /// Area with imagery (layer WGS84BoundingBox).
  static const MapBounds coverage = MapBounds(13.8, 48.8, 24.4, 55.0);

  /// KVP GetTile URL with flutter_map's `{z}/{x}/{y}` placeholders.
  static const String urlTemplate = '$base?SERVICE=WMTS&REQUEST=GetTile&VERSION=1.0.0'
      '&LAYER=$layer&STYLE=default&FORMAT=image/jpeg&TILEMATRIXSET=$matrixSet'
      '&TILEMATRIX=$matrixSet:{z}&TILEROW={y}&TILECOL={x}';

  /// URL of one tile (XYZ numbering, y = 0 at the north).
  static String tileUrl(int z, int x, int y) => urlTemplate
      .replaceFirst('{z}', '$z')
      .replaceFirst('{y}', '$y')
      .replaceFirst('{x}', '$x');

  /// Online layer (interactive viewing; the map draws only tiles in view).
  /// No requests outside [coverage] (the server has no imagery there); aerial
  /// photos, so night mode keeps their luminance ([MapTiles.photo]).
  static const OnlineTiles tiles = OnlineTiles(
    urlTemplate: urlTemplate,
    attribution: attribution,
    maxNativeZoom: maxNativeZoom,
    bounds: coverage,
    photo: true,
  );

  /// True when an MBTiles [attribution] (metadata) marks a file made from this
  /// service — i.e. our orthophoto download (ortho_downloader writes
  /// [attribution]) or another GUGiK export.
  static bool isOrthoAttribution(String attribution) =>
      attribution.contains('GUGiK') || attribution.contains('Geoportal.gov.pl');
}
