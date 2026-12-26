import 'dart:ui' show Color;

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/controllers/mob_fix.dart';
import 'package:qth_dashboard/controllers/native_compass.dart';
import 'package:qth_dashboard/controllers/sensor_lifecycle.dart';
import 'package:qth_dashboard/services/overlay_service.dart';

// Battery / correctness policies of the dashboard's sensors (§5.5, §9):
// what keeps running in the background, the compass event format and change
// gate, the overlay frame de-duplication and the MOB stale-fix refresh.

void main() {
  group('backgroundSensorPlan', () {
    BackgroundSensorPlan plan({bool lock = false, bool anchor = false, bool overlay = false, bool on = true}) =>
        backgroundSensorPlan(gpsOnLock: lock, anchorActive: anchor, overlayEnabled: overlay, interactive: on);

    test('no consumer: everything released (screen on or off)', () {
      for (final on in [true, false]) {
        expect(plan(on: on), (gps: false, compass: false, tick: false));
      }
    });

    test('overlay only: all on while visible, all off with the screen off', () {
      expect(plan(overlay: true), (gps: true, compass: true, tick: true));
      expect(plan(overlay: true, on: false), (gps: false, compass: false, tick: false),
          reason: 'the overlay alone must not keep GPS / compass / tick with the screen off');
    });

    test('GPS-on-lock: background GPS only (no compass, no tick with nothing on screen)', () {
      for (final on in [true, false]) {
        expect(plan(lock: true, on: on), (gps: true, compass: false, tick: false));
      }
    });

    test('anchor: GPS + tick always (keep-alive, snapshot), compass never with the screen off', () {
      expect(plan(anchor: true, on: false), (gps: true, compass: false, tick: true));
      expect(plan(anchor: true, overlay: true, on: false), (gps: true, compass: false, tick: true));
      expect(plan(anchor: true, overlay: true), (gps: true, compass: true, tick: true));
    });

    test('background GPS never holds a wake lock', () {
      expect(SensorLifecycle.bgNotification.enableWakeLock, isFalse);
    });
  });

  group('native compass', () {
    test('decodes [heading, accuracy, source]', () {
      final r = CompassReading.fromNative([123.4, 15.0, 0.0])!;
      expect(r.heading, closeTo(123.4, 1e-9));
      expect(r.accuracy, 15);
      expect(r.source, CompassSource.rotationVector);
      final f = CompassReading.fromNative([361.0, -1.0, 1.0])!;
      expect(f.heading, closeTo(1, 1e-9));
      expect(f.accuracy, isNull, reason: '-1 = unknown');
      expect(f.source, CompassSource.accelMag);
      expect(CompassReading.fromNative(null), isNull);
      expect(CompassReading.fromNative([double.nan]), isNull);
      expect(CompassReading.fromNative(<double>[]), isNull);
    });

    test('headingDelta wraps across north', () {
      expect(headingDelta(359.8, 0.1), closeTo(0.3, 1e-9));
      expect(headingDelta(10, 350), closeTo(20, 1e-9));
      expect(headingDelta(0, 180), 180);
      expect(headingDelta(90, 90), 0);
    });
  });

  group('OverlayFrame: only changed frames are sent', () {
    const red = Color(0xFFFF0000), white = Color(0xFFFFFFFF);
    OverlayFrame frame({double heading = 100, double? sec = 50, List<String> labels = const ['Kraków'],
            Color primary = white, List<int> shapes = const [0], List<int> lineShapes = const [0]}) =>
        OverlayFrame(
          heading: heading,
          headingValid: true,
          windRose: false,
          secondaryBearing: sec,
          primaryColor: primary,
          secondaryColor: white,
          northColor: red,
          ringColor: white,
          bgColor: white,
          textColor: white,
          lineLabels: labels,
          lineValues: const ['90°  2 km'],
          lineColors: const [0xFFFFFFFF],
          markerBearings: const [90],
          markerColors: const [0xFFFFFFFF],
          markerScales: const [1],
          markerShapes: shapes,
          lineShapes: lineShapes,
        );

    test('first frame and real changes are sent', () {
      expect(frame().differsFrom(null), isTrue);
      expect(frame(heading: 100.6).differsFrom(frame()), isTrue);
      expect(frame(sec: 51).differsFrom(frame()), isTrue);
      expect(frame(sec: null).differsFrom(frame()), isTrue);
      expect(frame(labels: const ['Nowy Targ']).differsFrom(frame()), isTrue);
      expect(frame(primary: red).differsFrom(frame()), isTrue);
      expect(frame(shapes: const [1]).differsFrom(frame()), isTrue, reason: 'marker shape');
      final stale = OverlayFrame(heading: 100, headingValid: true, windRose: false, gpsStale: true,
          primaryColor: white, secondaryColor: white, northColor: red, ringColor: white, bgColor: white, textColor: white);
      final fresh = OverlayFrame(heading: 100, headingValid: true, windRose: false,
          primaryColor: white, secondaryColor: white, northColor: red, ringColor: white, bgColor: white, textColor: white);
      expect(stale.differsFrom(fresh), isTrue, reason: 'GPS going stale is shown');
      expect(stale.toMap()['gpsStale'], isTrue);
      expect(frame(lineShapes: const [-1]).differsFrom(frame()), isTrue, reason: 'line glyph');
      final m = frame(shapes: const [2], lineShapes: const [2]).toMap();
      expect(m['markerShapes'], [2]);
      expect(m['lineShapes'], [2]);
    });

    test('sub-0.5° jitter and identical frames are dropped (also across north)', () {
      expect(frame().differsFrom(frame()), isFalse);
      expect(frame(heading: 100.3, sec: 50.2).differsFrom(frame()), isFalse);
      expect(frame(heading: 359.9).differsFrom(frame(heading: 0.2)), isFalse);
      expect(OverlayFrame.minHeadingDeltaDeg, DisplayTuning.compassRedrawMinDeltaDeg);
    });
  });

  group('MobFixTracker (MOB from a stale fix, §5.4)', () {
    final t0 = DateTime(2026, 12, 23, 12);
    DateTime at(int s) => t0.add(Duration(seconds: s));
    const id = 'mob1';

    test('a fresh fix: no refresh, no age shown', () {
      final m = MobFixTracker();
      expect(m.onDrop(id, 50, 19, at(0), at(DisplayTuning.mobStaleFixS)), isFalse);
      expect(m.staleAgeS(id, at(60)), isNull);
      expect(m.onFix(50.1, 19.1, at(70), (id: id, lat: 50, lon: 19)), isNull);
    });

    test('a stale fix: age shown, the next newer fix moves the point once', () {
      final m = MobFixTracker();
      expect(m.onDrop(id, 50, 19, at(0), at(30)), isTrue);
      expect(m.staleAgeS(id, at(31)), 31);
      expect(m.staleAgeS('other', at(31)), isNull);
      expect(m.onFix(50.5, 19.5, at(0), (id: id, lat: 50, lon: 19)), isNull, reason: 'not newer than the drop fix');
      expect(m.onFix(50.1, 19.1, at(33), (id: id, lat: 50, lon: 19)), (lat: 50.1, lon: 19.1));
      expect(m.staleAgeS(id, at(34)), isNull);
      expect(m.onFix(50.2, 19.2, at(40), (id: id, lat: 50.1, lon: 19.1)), isNull, reason: 'only once');
    });

    test('a MOB moved, replaced or cleared meanwhile is left alone', () {
      for (final current in [
        (id: id, lat: 50.3, lon: 19.0), // edited by the user
        (id: 'mob2', lat: 50.0, lon: 19.0), // a new MOB
        null, // cleared
      ]) {
        final m = MobFixTracker()..onDrop(id, 50, 19, at(0), at(30));
        expect(m.onFix(50.1, 19.1, at(33), current), isNull, reason: '$current');
        expect(m.refining, isFalse);
      }
    });

    test('clear forgets the MOB', () {
      final m = MobFixTracker()..onDrop(id, 50, 19, at(0), at(30));
      m.clear();
      expect(m.staleAgeS(id, at(31)), isNull);
      expect(m.refining, isFalse);
    });
  });
}
