// "Online?" check (P2-10 / O2-6) and the OSM POI attribution (O2-5).
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/map_tiles.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/services/network_status.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  group('NetworkStatus.isOnline', () {
    test('asks its own channel qth_helper/network (not the file picker)', () async {
      MethodCall? call;
      messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/network'), (c) async {
        call = c;
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/network'), null));
      expect(await NetworkStatus.isOnline(), isTrue);
      expect(call?.method, 'isOnline');
    });

    test('no native answer → unknown (null), never an exception', () async {
      expect(await NetworkStatus.isOnline(), isNull);
    });

    test('the Android side registers the same channel and needs a VALIDATED network', () {
      final kt = File('android/app/src/main/kotlin/com/elgassia/qthdashboard/MainActivity.kt').readAsStringSync();
      final at = kt.indexOf('"qth_helper/network"');
      expect(at, greaterThan(0));
      final block = kt.substring(at, kt.indexOf('// ── Anchor alarm', at));
      expect(block, contains('"isOnline"'));
      expect(block, contains('NET_CAPABILITY_VALIDATED'), reason: 'captive portals / no-internet Wi-Fi are offline');
      expect(block, contains('NET_CAPABILITY_INTERNET'));
      final picker = kt.indexOf('"qth_helper/file_picker"');
      final pickerEnd = kt.indexOf('MethodChannel(', picker + 1);
      expect(kt.substring(picker, pickerEnd < 0 ? kt.length : pickerEnd), isNot(contains('"isOnline"')));
    });
  });

  group('mapAttributionText (O2-5)', () {
    test('OSM playgrounds over a non-OSM basemap credit OpenStreetMap', () {
      expect(mapAttributionText('© Esri', osmPoi: true), '© Esri | $osmPoiAttribution');
      expect(mapAttributionText('', osmPoi: true), osmPoiAttribution);
      expect(mapAttributionText('© Esri', osmPoi: false), '© Esri');
    });

    test('an OSM basemap already credits OpenStreetMap — no duplicate', () {
      const osm = '© OpenStreetMap contributors';
      expect(mapAttributionText(osm, osmPoi: true), osm);
    });

    test('only playgrounds are OSM-derived', () {
      expect([for (final c in PoiCategory.values) if (c.isOsmDerived) c], [PoiCategory.playground]);
    });
  });
}
