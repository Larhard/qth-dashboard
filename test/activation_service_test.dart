import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/services/activation_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_activation_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  final svc = ActivationService.instance;

  setUpAll(() async {
    await GetStorage.init();
    await GetStorage().erase();
    svc.init();
  });

  test('add / remove / clear persist and survive a reload', () async {
    var bumps = 0;
    void l() => bumps++;
    svc.revision.addListener(l);
    await svc.addActivation(PoiCategory.sota, 'SP/BT-001', DateTime(2025, 7, 14, 9));
    await svc.addActivation(PoiCategory.sota, 'SP/BT-001', DateTime(2024, 6, 1));
    await svc.addActivation(PoiCategory.sota, 'SP/BT-001', DateTime(2025, 7, 14, 20)); // same day
    await svc.addActivation(PoiCategory.pota, 'PL-0001', DateTime(2025, 1, 1));
    await svc.removeActivation(PoiCategory.pota, 'PL-0002', DateTime(2025, 1, 1)); // no-op
    expect(bumps, 3, reason: 'one bump per real change only');
    svc.revision.removeListener(l);

    expect(GetStorage().read<Map>(ActivationService.activationsKey), {
      'sota|SP/BT-001': ['2024-06-01', '2025-07-14'],
      'pota|PL-0001': ['2025-01-01'],
    });

    svc.init(); // reload from storage
    expect(svc.isActivated(PoiCategory.sota, 'SP/BT-001'), isTrue);
    expect(svc.lastActivation(PoiCategory.sota, 'SP/BT-001'), DateTime(2025, 7, 14));
    expect(svc.datesFor(PoiCategory.sota, 'SP/BT-001'), [DateTime(2024, 6, 1), DateTime(2025, 7, 14)]);
    expect(svc.refsFor(PoiCategory.pota), {'PL-0001'});

    await svc.clearActivations(PoiCategory.pota, 'PL-0001');
    await svc.removeActivation(PoiCategory.sota, 'SP/BT-001', DateTime(2024, 6, 1));
    svc.init();
    expect(svc.isActivated(PoiCategory.pota, 'PL-0001'), isFalse);
    expect(svc.datesFor(PoiCategory.sota, 'SP/BT-001'), [DateTime(2025, 7, 14)]);
  });

  test('filter persists; hiddenRefs / markFor follow it', () async {
    expect(svc.filter, ActivationFilter.all);
    final today = DateTime(2025, 9, 1);
    expect(svc.hiddenRefs(PoiCategory.sota, today: today), isEmpty);
    await svc.setFilter(ActivationFilter.notLast3Months);
    expect(GetStorage().read<String>(ActivationService.filterKey), 'not_3m');
    svc.init();
    expect(svc.filter, ActivationFilter.notLast3Months);
    expect(svc.hiddenRefs(PoiCategory.sota, today: today), {'SP/BT-001'});
    expect(svc.hiddenRefs(PoiCategory.sota, today: DateTime(2026, 1, 1)), isEmpty);
    expect(svc.markFor(PoiCategory.sota, 'SP/BT-001', today: today), ActivationMark.recent);
    expect(svc.markFor(PoiCategory.sota, 'SP/BT-001', today: DateTime(2027, 1, 1)), ActivationMark.old);
    expect(svc.markFor(PoiCategory.sota, 'nope', today: today), ActivationMark.none);

    final r = svc.revision.value;
    await svc.setFilter(ActivationFilter.notLast3Months);
    expect(svc.revision.value, r, reason: 'unchanged filter does not bump');
    await svc.setFilter(ActivationFilter.all);
    expect(svc.revision.value, r + 1);
  });

  test('merge (import) adds only new days and persists', () async {
    final other = ActivationLog()
      ..add(PoiCategory.sota, 'SP/BT-001', DateTime(2025, 7, 14))
      ..add(PoiCategory.gma, 'DL/AB-001', DateTime(2023, 3, 3));
    expect(await svc.merge(other), 1);
    svc.init();
    expect(svc.isActivated(PoiCategory.gma, 'DL/AB-001'), isTrue);
  });
}
