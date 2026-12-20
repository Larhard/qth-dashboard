import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show LicenseRegistry;
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/data_licences.dart';
import 'package:qth_dashboard/config/ref_sources.dart';
import 'package:qth_dashboard/map/map_tiles.dart';
import 'package:qth_dashboard/services/data_licence_registry.dart';
import 'package:qth_dashboard/services/gugik_tiles.dart';

void main() {
  String all() => dataLicences().map((l) => '${l.packages.join(' ')}\n${l.text}').join('\n');

  test('every map data source has a notice with its required wording', () {
    final text = all();
    for (final needle in [
      'Natural Earth',
      'Public domain',
      '© OpenStreetMap contributors',
      'ODbL',
      'OpenTopoMap',
      'CC BY-SA',
      'SRTM',
      gugikNotice,
      copernicusDemNotice,
      'GeoNames',
      'World Port Index',
    ]) {
      expect(text, contains(needle), reason: 'missing "$needle"');
    }
  });

  test('every ham program source is credited', () {
    final titles = dataLicences().expand((l) => l.packages).toSet();
    for (final e in refSources.entries) {
      expect(titles, contains('${e.key.label} reference list'));
      expect(all(), contains(e.value.attribution));
    }
  });

  test('Copernicus wording matches the offline-map tooling (regions.json)', () {
    final json = jsonDecode(File('scripts/offline_maps/regions.json').readAsStringSync()) as Map<String, dynamic>;
    final attribution = (json['defaults'] as Map<String, dynamic>)['attribution'] as String;
    expect(attribution, contains(copernicusDemNotice));
  });

  test('notices match the attributions the map layers show', () {
    expect(gugikNotice, GugikOrtho.attribution);
    expect(all(), contains(OnlineTiles.osm.attribution));
    expect(OnlineTiles.openTopoMap.attribution, contains('OpenTopoMap'));
  });

  test('registerDataLicences adds the notices once (idempotent)', () async {
    registerDataLicences();
    registerDataLicences();
    final entries = await LicenseRegistry.licenses.toList();
    final natural = entries.where((e) => e.packages.contains('Natural Earth basemap'));
    expect(natural, hasLength(1));
    final gugik = entries.firstWhere((e) => e.packages.contains('GUGiK orthophoto (Geoportal.gov.pl)'));
    expect(gugik.paragraphs.map((p) => p.text).join('\n'), contains(gugikNotice));
  });
}
