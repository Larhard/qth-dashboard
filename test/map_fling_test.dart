// The map glides on after a one-finger fling (lib/map/qth_map.dart), with a
// decelerating, velocity-dependent glide â€” not flutter_map's fixed-distance
// spring jump â€” and the glide stops on a touch or any other camera move.

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:qth_dashboard/map/qth_map.dart';

void main() {
  const start = LatLng(50, 15);

  Future<MapController> pumpMap(WidgetTester tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final c = MapController();
    addTearDown(c.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        // Tight size: without tiles or basemap the map would shrink to 0×0.
        body: SizedBox.expand(
          child: QthMap(dayMode: true, controller: c, initialCenter: start, initialZoom: 10, showBasemap: false),
        ),
      ),
    ));
    await tester.pump();
    return c;
  }

  /// Longitudes of the camera centre, one per 16 ms frame, until it stops.
  Future<List<double>> glide(WidgetTester tester, MapController c, {int maxFrames = 300}) async {
    final out = [c.camera.center.longitude];
    for (var i = 0; i < maxFrames; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      final lon = c.camera.center.longitude;
      if (lon == out.last && i > 2) break;
      out.add(lon);
    }
    return out;
  }

  testWidgets('a fling glides over many frames, monotonic and decelerating', (tester) async {
    final c = await pumpMap(tester);
    await tester.flingFrom(const Offset(300, 400), const Offset(-200, 0), 1500);
    final released = c.camera.center.longitude;
    expect(released, greaterThan(start.longitude), reason: 'dragging left moves the view east');

    final lons = await glide(tester, c);
    final steps = [for (var i = 1; i < lons.length; i++) lons[i] - lons[i - 1]];
    expect(steps.where((d) => d > 0).length, greaterThan(15), reason: 'many intermediate positions, not one jump');
    expect(steps.every((d) => d >= 0), isTrue, reason: 'keeps going the same way');
    // Decelerating: the first moving steps are larger than the last ones.
    final moving = steps.where((d) => d > 0).toList();
    expect(moving.first, greaterThan(moving.last * 3));
    for (var i = 5; i < moving.length; i++) {
      expect(moving[i], lessThanOrEqualTo(moving[i - 5] + 1e-12), reason: 'speed never picks up again');
    }
    final glideState = tester.state(find.byType(QthMap));
    expect((glideState as dynamic).isFlinging, isFalse, reason: 'stops by itself');
  });

  testWidgets('a faster fling glides further', (tester) async {
    Future<double> distance(double speed) async {
      final c = await pumpMap(tester);
      await tester.flingFrom(const Offset(300, 400), const Offset(-200, 0), speed);
      final released = c.camera.center.longitude;
      final lons = await glide(tester, c);
      return lons.last - released;
    }

    final slow = await distance(800);
    final fast = await distance(3000);
    expect(slow, greaterThan(0));
    expect(fast, greaterThan(slow * 1.5));
  });

  testWidgets('a slow drag release does not glide', (tester) async {
    final c = await pumpMap(tester);
    final g = await tester.startGesture(const Offset(300, 400));
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(-10, 0), timeStamp: Duration(milliseconds: 100 * (i + 1)));
    }
    await tester.pump(const Duration(milliseconds: 500));
    await g.up(timeStamp: const Duration(milliseconds: 1600));
    final released = c.camera.center.longitude;
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(c.camera.center.longitude, released);
  });

  testWidgets('a touch stops the glide', (tester) async {
    final c = await pumpMap(tester);
    await tester.flingFrom(const Offset(300, 400), const Offset(-200, 0), 2000);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect((tester.state(find.byType(QthMap)) as dynamic).isFlinging, isTrue);
    final g = await tester.startGesture(const Offset(200, 400));
    final held = c.camera.center.longitude;
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(c.camera.center.longitude, held);
    expect((tester.state(find.byType(QthMap)) as dynamic).isFlinging, isFalse);
    await g.up();
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('another camera move (re-centre) stops the glide', (tester) async {
    final c = await pumpMap(tester);
    await tester.flingFrom(const Offset(300, 400), const Offset(-200, 0), 2000);
    await tester.pump(const Duration(milliseconds: 16));
    c.move(const LatLng(52, 21), 10);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(c.camera.center.latitude, closeTo(52, 1e-9));
    expect(c.camera.center.longitude, closeTo(21, 1e-9));
    expect((tester.state(find.byType(QthMap)) as dynamic).isFlinging, isFalse);
  });

  testWidgets('a two-finger gesture does not fling', (tester) async {
    final c = await pumpMap(tester);
    final a = await tester.startGesture(const Offset(150, 400), pointer: 1);
    final b = await tester.startGesture(const Offset(250, 400), pointer: 2);
    for (var i = 0; i < 5; i++) {
      await a.moveBy(const Offset(-40, 0), timeStamp: Duration(milliseconds: 10 * (i + 1)));
      await b.moveBy(const Offset(-40, 0), timeStamp: Duration(milliseconds: 10 * (i + 1)));
    }
    await b.up(timeStamp: const Duration(milliseconds: 60));
    await a.moveBy(const Offset(-40, 0), timeStamp: const Duration(milliseconds: 70));
    await a.up(timeStamp: const Duration(milliseconds: 80));
    final released = c.camera.center.longitude;
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(c.camera.center.longitude, released);
  });
}
