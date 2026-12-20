// S12b: "Find playgrounds around me online" on the Nearby list — explicit tap
// only, enabled when connected (or a saved answer exists), results with their
// fetch age, private ones hidden per the toggle, saved answer offered offline.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:get_storage/get_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qth_dashboard/screens/nearby_poi_screen.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/playground_online.dart';
import 'package:qth_dashboard/services/poi_service.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/utils/formatting.dart';
import 'package:qth_dashboard/widgets/playground_widgets.dart';

String _answer() => jsonEncode({
      'version': 0.6,
      'elements': [
        {'type': 'node', 'id': 1, 'lat': 50.0640, 'lon': 19.9400, 'tags': {'leisure': 'playground'}},
        {
          'type': 'way',
          'id': 2,
          'center': {'lat': 50.0620, 'lon': 19.9380},
          'tags': {'leisure': 'playground', 'access': 'private', 'name': 'Podwórko'}
        },
      ],
    });

Position _pos(double lat, double lon) => Position(
    latitude: lat,
    longitude: lon,
    timestamp: DateTime(2026),
    accuracy: 5,
    altitude: 0,
    altitudeAccuracy: 0,
    heading: 0,
    headingAccuracy: 0,
    speed: 0,
    speedAccuracy: 0);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_nearby_online');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  setUpAll(() async {
    await GetStorage.init();
    await GetStorage().erase();
    ActivationService.instance.init();
    PoiService.instance.init();
  });

  late int calls;
  late MemoryPlaygroundCache cache;
  late PlaygroundOnline online;
  bool? connected;

  setUp(() {
    calls = 0;
    cache = MemoryPlaygroundCache();
    connected = true;
    online = PlaygroundOnline(
      client: () => MockClient((r) async {
        calls++;
        return http.Response.bytes(utf8.encode(_answer()), 200);
      }),
      cache: cache,
      endpoints: const ['https://a.example/api/interpreter'],
    );
  });

  Future<void> pump(WidgetTester tester, {Position? position}) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: NearbyPoiScreen(
        position: position ?? _pos(50.0617, 19.9373),
        dayMode: true,
        speedUnit: SpeedUnit.metric,
        coordFormat: CoordFormat.degDec,
        locatorType: LocatorType.maidenhead,
        playgroundOnline: online,
        isOnline: () async => connected,
      ),
    ));
    await tester.pumpAndSettle();
  }

  IconButton button(WidgetTester tester) =>
      tester.widget<IconButton>(find.byKey(const ValueKey('findPlaygroundsOnline')));

  Future<void> tapAndWait(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('findPlaygroundsOnline')));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  testWidgets('no network on opening; a tap asks once and lists the answer with its age', (tester) async {
    await pump(tester);
    expect(calls, 0, reason: 'never automatic');
    expect(button(tester).onPressed, isNotNull);
    await tapAndWait(tester);
    expect(calls, 1);
    expect(find.byType(PlaygroundList), findsOneWidget);
    expect(find.textContaining('Fetched just now'), findsOneWidget);
    expect(find.textContaining('1 private hidden'), findsOneWidget);
    expect(find.byKey(const ValueKey('playgroundRow_n1')), findsOneWidget);
    expect(find.byKey(const ValueKey('playgroundRow_w2')), findsNothing, reason: 'private hidden by default');
    expect(cache.entries, isNotEmpty, reason: 'saved for offline use');
  });

  testWidgets('private shown when the toggle is on', (tester) async {
    await ActivationService.instance.setShowRestricted(true);
    addTearDown(() => ActivationService.instance.setShowRestricted(false));
    await pump(tester);
    await tapAndWait(tester);
    expect(find.byKey(const ValueKey('playgroundRow_w2')), findsOneWidget);
    expect(find.text('Podwórko'), findsOneWidget);
  });

  testWidgets('offline without a saved answer: disabled', (tester) async {
    connected = false;
    await pump(tester);
    expect(button(tester).onPressed, isNull);
    expect(button(tester).tooltip, contains('needs a connection'));
  });

  testWidgets('offline with a saved answer: enabled, shows it without network', (tester) async {
    await online.lookupAround(50.0617, 19.9373); // saved earlier, while online
    expect(calls, 1);
    connected = false;
    await pump(tester);
    expect(button(tester).onPressed, isNotNull);
    await tapAndWait(tester);
    expect(calls, 1, reason: 'no network offline');
    expect(find.textContaining('saved on this phone (offline)'), findsOneWidget);
  });

  testWidgets('no GPS fix: disabled', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: NearbyPoiScreen(
        position: null,
        dayMode: true,
        speedUnit: SpeedUnit.metric,
        coordFormat: CoordFormat.degDec,
        locatorType: LocatorType.maidenhead,
        playgroundOnline: online,
        isOnline: () async => true,
      ),
    ));
    await tester.pumpAndSettle();
    expect(button(tester).onPressed, isNull);
  });
}
