import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/controllers/driving_mode.dart';

void main() {
  final t0 = DateTime(2026, 12, 22, 12);
  DateTime at(num s) => t0.add(Duration(milliseconds: (s * 1000).round()));
  double mps(double kmh) => kmh / 3.6;

  group('DrivingDetector (fixes + existing tick, no timers)', () {
    test('enters only after enterKmh held for enterHoldS', () {
      final d = DrivingDetector();
      expect(d.onFix(mps(20), at(0)), isFalse);
      expect(d.onFix(mps(20), at(DrivingTuning.enterHoldS - 1)), isFalse);
      expect(d.active, isFalse);
      expect(d.onFix(mps(20), at(DrivingTuning.enterHoldS)), isTrue);
      expect(d.active, isTrue);
    });

    test('a slow fix in between restarts the enter hold', () {
      final d = DrivingDetector();
      d.onFix(mps(20), at(0));
      d.onFix(mps(5), at(2));
      d.onFix(mps(20), at(3));
      expect(d.onFix(mps(20), at(3 + DrivingTuning.enterHoldS - 1)), isFalse);
      expect(d.onFix(mps(20), at(3 + DrivingTuning.enterHoldS)), isTrue);
    });

    test('a speed between the thresholds neither enters nor leaves', () {
      final d = DrivingDetector();
      for (var s = 0; s < 60; s += 2) {
        d.onFix(mps(12), at(s));
      }
      expect(d.active, isFalse);
      d.onFix(mps(30), at(100));
      d.onFix(mps(30), at(100 + DrivingTuning.enterHoldS));
      expect(d.active, isTrue);
      for (var s = 0; s < 60; s += 2) {
        d.onFix(mps(10), at(110 + s)); // above exitKmh (8): stays
      }
      expect(d.active, isTrue);
    });

    test('hysteresis: leaves only after exitKmh held for exitHoldS', () {
      final d = DrivingDetector();
      d.onFix(mps(50), at(0));
      d.onFix(mps(50), at(DrivingTuning.enterHoldS));
      expect(d.active, isTrue);
      d.onFix(mps(4), at(10)); // red light
      expect(d.onFix(mps(0), at(10 + DrivingTuning.exitHoldS - 1)), isFalse);
      expect(d.active, isTrue);
      d.onFix(mps(40), at(10 + DrivingTuning.exitHoldS - 0.5)); // green
      expect(d.onFix(mps(0), at(40 + DrivingTuning.exitHoldS)), isFalse, reason: 'slow clock restarted at 40');
      final slowFrom = 40 + DrivingTuning.exitHoldS;
      expect(d.onTick(at(slowFrom + 1)), isFalse);
      // Slow ever since: the tick completes the exit hold.
      expect(d.onTick(at(slowFrom + DrivingTuning.exitHoldS)), isTrue);
      expect(d.active, isFalse);
    });

    test('the tick completes the enter hold between sparse fixes (battery GPS profile)', () {
      final d = DrivingDetector();
      d.onFix(mps(60), at(0));
      expect(d.onTick(at(DrivingTuning.enterHoldS - 1)), isFalse);
      expect(d.onTick(at(DrivingTuning.enterHoldS)), isTrue);
    });

    test('no fixes for staleAsStoppedS (distance filter while stopped) leaves; stale fix never enters', () {
      final d = DrivingDetector();
      d.onFix(mps(60), at(0));
      d.onFix(mps(60), at(DrivingTuning.enterHoldS));
      expect(d.active, isTrue);
      expect(d.onTick(at(DrivingTuning.enterHoldS + DrivingTuning.staleAsStoppedS - 1)), isFalse);
      expect(d.onTick(at(DrivingTuning.enterHoldS + DrivingTuning.staleAsStoppedS)), isTrue);
      expect(d.active, isFalse);
      // A tick long after one old fast fix does not re-enter.
      expect(d.onTick(at(1000)), isFalse);
      final e = DrivingDetector();
      e.onFix(mps(60), at(0));
      expect(e.onTick(at(DrivingTuning.staleAsStoppedS + 1)), isFalse);
      expect(e.active, isFalse);
    });

    test('a fix gap of staleAsStoppedS restarts the holds (screen off: no ticks ran)', () {
      // Fast, then silence (no ticks — screen off), then ONE fast fix: the
      // hold begun before the gap must not complete on it.
      final d = DrivingDetector();
      d.onFix(mps(60), at(0));
      expect(d.onFix(mps(60), at(DrivingTuning.staleAsStoppedS + 10)), isFalse);
      expect(d.active, isFalse);
      // It enters only after a fresh full hold.
      expect(d.onFix(mps(60), at(DrivingTuning.staleAsStoppedS + 10 + DrivingTuning.enterHoldS)), isTrue);

      // Driving, then a long gap: the gap counts as stopped (the tick would
      // have left), and the next fast fix starts a new enter hold.
      final e = DrivingDetector();
      e.onFix(mps(60), at(0));
      e.onFix(mps(60), at(DrivingTuning.enterHoldS));
      expect(e.active, isTrue);
      final back = DrivingTuning.enterHoldS + DrivingTuning.staleAsStoppedS;
      expect(e.onFix(mps(60), at(back)), isTrue, reason: 'changed: left');
      expect(e.active, isFalse);
      expect(e.onFix(mps(60), at(back + DrivingTuning.enterHoldS)), isTrue);

      // A gap just below staleAsStoppedS keeps the holds (battery profile spacing).
      final g = DrivingDetector();
      g.onFix(mps(60), at(0));
      expect(g.onFix(mps(60), at(DrivingTuning.staleAsStoppedS - 1)), isTrue);
    });

    test('NaN / negative speed counts as stopped', () {
      final d = DrivingDetector();
      d.onFix(mps(60), at(0));
      d.onFix(mps(60), at(DrivingTuning.enterHoldS));
      d.onFix(double.nan, at(10));
      d.onFix(-1, at(10 + DrivingTuning.exitHoldS));
      expect(d.active, isFalse);
    });

    test('override: Always / Never ignore the detector', () {
      final d = DrivingDetector();
      expect(d.shown(DrivingLayoutPref.auto), isFalse);
      expect(d.shown(DrivingLayoutPref.always), isTrue);
      d.onFix(mps(60), at(0));
      d.onFix(mps(60), at(DrivingTuning.enterHoldS));
      expect(d.shown(DrivingLayoutPref.auto), isTrue);
      expect(d.shown(DrivingLayoutPref.never), isFalse);
    });

    test('thresholds: enter above exit (hysteresis), sane holds', () {
      expect(DrivingTuning.enterKmh, greaterThan(DrivingTuning.exitKmh));
      expect(DrivingTuning.enterHoldS, greaterThan(0));
      expect(DrivingTuning.staleAsStoppedS,
          greaterThan(GpsTuning.navIntervalBattery.inSeconds),
          reason: 'moving on the battery profile must not look stopped between fixes');
    });
  });

  group('setting', () {
    test('decode/encode round trip, junk → auto', () {
      for (final p in DrivingLayoutPref.values) {
        expect(DrivingLayoutSetting.decode(DrivingLayoutSetting.encode(p)), p);
      }
      expect(DrivingLayoutSetting.decode(null), DrivingLayoutPref.auto);
      expect(DrivingLayoutSetting.decode(7), DrivingLayoutPref.auto);
      expect(DrivingLayoutSetting.decode('x'), DrivingLayoutPref.auto);
    });
  });
}
