import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/map/basemap_layer.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_data.dart';
import 'package:qth_dashboard/refdata/basemap.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/services/waypoint_service.dart';

/// GetStorage in a temp dir (mocked path_provider) + an empty waypoint list.
Future<void> initPlannerStorage() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_planner_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
  await GetStorage.init();
  await GetStorage().erase();
  WaypointService.instance.load();
}

/// Removes every waypoint (WaypointService is a singleton shared by tests).
void clearWaypoints() {
  final ws = WaypointService.instance;
  for (final w in ws.waypoints.toList()) {
    ws.remove(w.id);
  }
}

RefTable fakeTable(List<(String, String, double, double)> rows) => RefTable.fromColumns(
      [for (final r in rows) '${r.$1}\t${r.$2}\t${r.$3}\t${r.$4}\t1000\t4\t0\t'],
      Float64List.fromList([for (final r in rows) r.$3]),
      Float64List.fromList([for (final r in rows) r.$4]),
    );

/// In-memory planner data (no assets, no network).
class FakePlannerData implements PlannerData {
  final Map<PoiCategory, RefTable> tables;
  final Map<PoiCategory, List<City>> cities;
  @override
  final DateTime? referenceDate;
  final loads = <PoiCategory>[];
  final unloads = <PoiCategory>[];
  final prefetches = <PoiCategory>[];

  /// Most programs prefetched (each once, as the real one) but not loaded
  /// yet at any moment: their bytes are held meanwhile.
  int maxHeldAhead = 0;
  final _held = <PoiCategory>{};

  FakePlannerData({this.tables = const {}, this.cities = const {}, this.referenceDate});

  @override
  List<PoiCategory> get categories =>
      [for (final c in PoiCategory.values) if (tables.containsKey(c) || cities.containsKey(c)) c];

  @override
  Future<PoiSource?> load(PoiCategory c) async {
    loads.add(c);
    _held.remove(c);
    final t = tables[c];
    if (t != null) return t.isEmpty ? null : RefPoiSource(c, t);
    final l = cities[c];
    return l == null ? null : CityPoiSource(c, l);
  }

  @override
  void unload(PoiCategory c) => unloads.add(c);

  @override
  void prefetch(PoiCategory c) {
    if (!prefetches.contains(c)) _held.add(c);
    prefetches.add(c);
    if (_held.length > maxHeldAhead) maxHeldAhead = _held.length;
  }
}

class _Bundle extends CachingAssetBundle {
  final Map<String, Uint8List> files;
  _Bundle(this.files);
  @override
  Future<ByteData> load(String key) async => ByteData.sublistView(files[key]!);
}

/// A one-square bundled basemap (no assets).
BasemapStore fakeBasemapStore() {
  final bin = encodeBasemap([
    BasemapSourceLayer(kind: BasemapKind.land, minZoom: 0, maxZoom: 255, scale: 10000, features: [
      BasemapSourceFeature([
        [10, 45, 25, 45, 25, 55, 10, 55]
      ]),
    ]),
  ]);
  return BasemapStore(
    bundle: _Bundle({
      'bm/manifest.json': utf8.encode(jsonEncode({
        'files': [
          {'file': 'w.bin', 'minZoom': 0, 'maxZoom': 255}
        ]
      })),
      'bm/w.bin': bin,
    }),
    assetDir: 'bm/',
    decodeInBackground: false,
  );
}
