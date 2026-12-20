import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_data.dart';
import 'package:qth_dashboard/services/city_service.dart';

import 'planner_test_support.dart';

/// Asset requests seen by the bundle; [failing] assets answer "not found".
final requested = <String>[];
final failing = <String>{};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await initPlannerStorage();
    // Serve assets from the project folder so requests can be counted and
    // individual files made to fail.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMessageHandler('flutter/assets',
        (msg) async {
      final key = Uri.decodeFull(utf8.decode(msg!.buffer.asUint8List(msg.offsetInBytes, msg.lengthInBytes)));
      requested.add(key);
      final f = File(key);
      if (failing.contains(key) || !f.existsSync()) return null;
      return ByteData.sublistView(Uint8List.fromList(f.readAsBytesSync()));
    });
  });

  // One sequence (the service is a process-wide singleton).
  test('loadMode loads only that mode; a failed load is retried; concurrent calls share one load', () async {
    final cs = CityService.instance;
    // Planner default chip: large cities only — the 16 MB of other lists stay untouched.
    final p = await ServicePlannerData().load(PoiCategory.cityLarge);
    expect(p, isNotNull);
    expect(p!.length, greaterThan(1000));
    expect(requested, ['assets/cities.tsv']);
    expect(cs.availableModes, [CityMode.large]);
    expect(cs.allForMode(CityMode.port), isEmpty);

    // Already loaded → no second request.
    expect(await cs.loadMode(CityMode.large), isTrue);
    expect(requested, ['assets/cities.tsv']);

    // A failure is reported and not remembered.
    if (!File('assets/ports.tsv').existsSync()) return markTestSkipped('ports.tsv not generated');
    failing.add('assets/ports.tsv');
    expect(await ServicePlannerData().load(PoiCategory.port), isNull);
    expect(cs.availableModes, [CityMode.large]);
    failing.clear();
    requested.clear();
    final both = await Future.wait([cs.loadMode(CityMode.port), cs.loadMode(CityMode.port)]);
    expect(both, [isTrue, isTrue]);
    expect(requested, ['assets/ports.tsv']); // one fetch for both callers
    expect(cs.availableModes, [CityMode.large, CityMode.port]);
    expect(cs.allForMode(CityMode.port), isNotEmpty);
    expect(requested.where((k) => k.contains('cities_')), isEmpty);
  });
}
