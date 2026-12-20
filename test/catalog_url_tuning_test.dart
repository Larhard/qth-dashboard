import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/services/map_download_service.dart';

/// The default offline-map catalogue is a build-time setting
/// (`--dart-define=QTH_CATALOG_URL=…`, docs/hosting.md). Users can still set a
/// custom catalogue address in Offline maps (map_download_service_test.dart).
void main() {
  test('default catalogue falls back to the GitHub release when the build sets none', () {
    if (MapDownloadTuning.catalogUrlOverride.isEmpty) {
      expect(MapDownloadTuning.catalogUrl, MapDownloadTuning.defaultCatalogUrl);
    } else {
      // Run with --dart-define=QTH_CATALOG_URL=…: the define wins.
      expect(MapDownloadTuning.catalogUrl, MapDownloadTuning.catalogUrlOverride);
    }
  });

  test('the effective and the built-in default catalogue are http(s) URLs', () {
    expect(isHttpUrl(MapDownloadTuning.defaultCatalogUrl), isTrue);
    expect(isHttpUrl(MapDownloadTuning.catalogUrl), isTrue,
        reason: 'QTH_CATALOG_URL must be a full http(s):// URL');
    expect(MapDownloadTuning.defaultCatalogUrl, startsWith('https://'));
  });

  test('typical self-hosted catalogue addresses are accepted as custom URLs', () {
    for (final u in [
      'https://github.com/someone/fork/releases/download/offline-maps/catalog.json',
      'https://qth.example.org/maps/catalog.json',
      'http://192.168.1.10:8080/maps/catalog.json',
      '  https://example.org/a%20b/catalog.json  ',
    ]) {
      expect(isHttpUrl(u), isTrue, reason: u);
    }
    for (final u in ['qth.example.org/maps/catalog.json', 'ftp://x/catalog.json', 'https://', 'maps/catalog.json']) {
      expect(isHttpUrl(u), isFalse, reason: u);
    }
  });
}
