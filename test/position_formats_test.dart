// A searched position in every notation, copyable (phone map + web planner),
// and the searched area drawn on the map.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/search_area_layer.dart';
import 'package:qth_dashboard/utils/geo_area.dart';
import 'package:qth_dashboard/widgets/position_formats.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('rows: lat,lon first, then locator 6 / 10, MGRS, three degree notations', () {
    final rows = positionFormatRows(50.061234, 19.937654);
    expect([for (final r in rows) r.label],
        ['Lat, lon', 'Locator', 'Locator (10)', 'MGRS', 'Degrees', 'Deg min', 'Deg min sec']);
    expect(rows[0].value, '50.061234, 19.937654');
    expect(rows[1].value, 'JO90xb');
    expect(rows[2].value, startsWith('JO90xb'));
    expect(rows[2].value, hasLength(10));
    expect(rows[3].value, startsWith('34U DA '));
    expect(rows[5].value, "50° 3.674' N  019° 56.259' E");
    // Every row parses back to (nearly) the same point.
    for (final r in rows) {
      final a = parseGeoArea(r.value);
      expect(a, isNotNull, reason: r.label);
      expect(a!.south - 1e-6, lessThanOrEqualTo(50.061234), reason: r.label);
      expect(a.north + 1e-6, greaterThanOrEqualTo(50.061234), reason: r.label);
      expect(a.west - 1e-6, lessThanOrEqualTo(19.937654), reason: r.label);
      expect(a.east + 1e-6, greaterThanOrEqualTo(19.937654), reason: r.label);
    }
    expect(positionFormatRows(85, 10).map((r) => r.label), isNot(contains('MGRS')), reason: 'polar: no MGRS');
    // Southern / western points: signs and hemisphere letters survive a parse.
    for (final (lat, lon) in [(-33.8688, -70.65), (-54.8, 151.2), (64.1, -21.9)]) {
      final rows = positionFormatRows(lat, lon);
      for (final r in rows) {
        final a = parseGeoArea(r.value)!;
        expect(lat, inInclusiveRange(a.south - 1e-6, a.north + 1e-6), reason: '${r.label} ${r.value}');
        expect(lon, inInclusiveRange(a.west - 1e-6, a.east + 1e-6), reason: '${r.label} ${r.value}');
      }
    }
    expect(positionFormatRows(-33.8688, -70.65).first.value, '-33.868800, -70.650000');
  });

  testWidgets('a tap copies one value, the icon copies all (with the area line)', (t) async {
    final copied = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,
        (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    final area = locatorArea('JO90xb')!;
    await t.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: PositionFormats(lat: area.lat, lon: area.lon, area: area, dayMode: true)))));
    expect(find.textContaining('5′ × 2.5′'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('positionRow_Locator')));
    await t.pump();
    expect(copied.last, 'JO90xb');
    expect(find.descendant(of: find.byKey(const ValueKey('positionRow_Locator')), matching: find.text('Copied')),
        findsOneWidget, reason: 'shown in the row (a snackbar would be under the sheet)');
    await t.tap(find.byKey(const ValueKey('positionRow_Lat, lon')));
    await t.pump();
    expect(copied.last, matches(RegExp(r'^50\.06\d+, 19\.9\d+$')));
    expect(find.text('Copied'), findsOneWidget, reason: 'only the last row');
    await t.tap(find.byKey(const ValueKey('positionCopyAll')));
    await t.pump();
    expect(find.descendant(of: find.byKey(const ValueKey('positionCopyAll')), matching: find.text('Copied')),
        findsOneWidget);
    await t.pump(const Duration(seconds: 2));
    expect(find.text('Copied'), findsNothing, reason: 'back to normal');
    expect(copied.last.split('\n').first, startsWith('JO90xb (Locator 5′ × 2.5′'));
    expect(copied.last, contains('MGRS: 34U'));
    expect(copied.last.split('\n'), hasLength(8));
  });

  test('area layer: night is red only', () {
    final n = SearchAreaLayer.colors(false);
    expect(n.border.g == 0 && n.border.b == 0, isTrue);
    expect(n.fill.g == 0 && n.fill.b == 0, isTrue);
    expect(n.fill.a, lessThan(0.3), reason: 'the map shows through');
  });
}
