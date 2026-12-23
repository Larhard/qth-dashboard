import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:get_storage/get_storage.dart';

import '../config/tuning.dart';

/// Driving ("glance-and-go") emphasis for the dashboard (S26).
///
/// Pure Dart, no timers: the detector is fed the fixes the dashboard already
/// receives ([DrivingDetector.onFix]) and the existing 1 Hz stale tick
/// ([DrivingDetector.onTick]); time comes from the caller, so tests drive it
/// with plain [DateTime]s.

/// User override (Settings → Dashboard → Driving layout).
enum DrivingLayoutPref { auto, always, never }

extension DrivingLayoutPrefLabel on DrivingLayoutPref {
  String get label => switch (this) {
        DrivingLayoutPref.auto => 'Auto',
        DrivingLayoutPref.always => 'Always',
        DrivingLayoutPref.never => 'Never',
      };
}

/// Storage key and (de)serialisation of [DrivingLayoutPref]; the store itself
/// (GetStorage on the phone, a map in tests) is the caller's.
abstract final class DrivingLayoutSetting {
  static const key = 'driving_layout';

  static DrivingLayoutPref decode(Object? v) {
    if (v is int && v >= 0 && v < DrivingLayoutPref.values.length) return DrivingLayoutPref.values[v];
    return DrivingLayoutPref.auto;
  }

  static int encode(DrivingLayoutPref p) => p.index;

  /// The persisted preference, shared by Settings and the dashboard (which
  /// listens, so a change made in Settings applies on return). Lazily bound
  /// to GetStorage; tests inject a store with [bind].
  static ValueNotifier<DrivingLayoutPref> get pref => _pref ??= _bindStorage();
  static ValueNotifier<DrivingLayoutPref>? _pref;

  static ValueNotifier<DrivingLayoutPref> _bindStorage() {
    final box = GetStorage();
    return bind(read: () => box.read<Object?>(key), write: (v) => box.write(key, v));
  }

  /// Binds [pref] to a store ([read] the stored value, [write] a new one).
  static ValueNotifier<DrivingLayoutPref> bind({required Object? Function() read, required void Function(int) write}) {
    final n = ValueNotifier<DrivingLayoutPref>(decode(read()));
    n.addListener(() => write(encode(n.value)));
    return _pref = n;
  }
}

/// How the driving layout draws the secondary info (coordinates, locator,
/// altitude, clock). Nothing is ever hidden (no-scroll contract) and the
/// default changes nothing: dimmed text is unreadable in direct sunlight.
///   * normal  — same colours as the normal layout (default);
///   * subdued — one step quieter, still readable in sunlight: day #CCCCCC on
///     black (≈ 13:1; the documented minimum for this option is 4.5:1), night
///     kN2 (the regular secondary red, never the dim kN3/kN4).
enum DrivingSecondary { normal, subdued }

extension DrivingSecondaryLabel on DrivingSecondary {
  String get label => switch (this) {
        DrivingSecondary.normal => 'Normal',
        DrivingSecondary.subdued => 'Subdued',
      };
}

abstract final class DrivingSecondarySetting {
  static const key = 'driving_secondary';

  static DrivingSecondary decode(Object? v) {
    if (v is int && v >= 0 && v < DrivingSecondary.values.length) return DrivingSecondary.values[v];
    return DrivingSecondary.normal;
  }

  static ValueNotifier<DrivingSecondary> get pref => _pref ??= _bindStorage();
  static ValueNotifier<DrivingSecondary>? _pref;

  static ValueNotifier<DrivingSecondary> _bindStorage() {
    final box = GetStorage();
    return bind(read: () => box.read<Object?>(key), write: (v) => box.write(key, v));
  }

  static ValueNotifier<DrivingSecondary> bind({required Object? Function() read, required void Function(int) write}) {
    final n = ValueNotifier<DrivingSecondary>(decode(read()));
    n.addListener(() => write(n.value.index));
    return _pref = n;
  }
}

/// Speed-based auto switch with hysteresis (thresholds in [DrivingTuning]):
///
///   * enter: speed ≥ [DrivingTuning.enterKmh] continuously for
///     [DrivingTuning.enterHoldS] (every fix in that span fast; the hold can
///     complete on a later fix or on a tick while the last fix is still fresh);
///   * leave: speed ≤ [DrivingTuning.exitKmh] continuously for
///     [DrivingTuning.exitHoldS], or no fix for [DrivingTuning.staleAsStoppedS]
///     (the battery GPS profile has a distance filter, so a stopped car gets
///     no fixes at all);
///   * between the two thresholds the current state is kept.
class DrivingDetector {
  bool _active = false;
  DateTime? _fastSince;
  DateTime? _slowSince;
  DateTime? _lastFix;

  bool get active => _active;

  /// Feeds one fix ([speedMps] as reported; NaN / negative = unknown = 0).
  /// Returns true when [active] changed.
  ///
  /// A fix after a silence of [DrivingTuning.staleAsStoppedS] or more starts
  /// afresh: the silence counts as stopped (as [onTick] would have decided
  /// had it run — it does not with the screen off), so a hold begun before
  /// the gap never completes on one fast fix after it.
  bool onFix(double speedMps, DateTime now) {
    final before = _active;
    final prev = _lastFix;
    if (prev != null && now.difference(prev).inMilliseconds >= DrivingTuning.staleAsStoppedS * 1000) {
      _active = false;
      _fastSince = null;
      _slowSince = null;
    }
    _lastFix = now;
    final kmh = (speedMps.isNaN || speedMps < 0) ? 0.0 : speedMps * 3.6;
    if (kmh >= DrivingTuning.enterKmh) {
      _fastSince ??= now;
      _slowSince = null;
    } else if (kmh <= DrivingTuning.exitKmh) {
      _slowSince ??= now;
      _fastSince = null;
    } else {
      _fastSince = null;
      _slowSince = null;
    }
    _evaluate(now);
    return _active != before;
  }

  /// Called from the existing 1 Hz tick; completes a hold between sparse fixes
  /// and treats a long silence as "stopped". Returns true when [active] changed.
  bool onTick(DateTime now) => _evaluate(now);

  bool _evaluate(DateTime now) {
    final before = _active;
    final last = _lastFix;
    final fresh = last != null && now.difference(last).inMilliseconds < DrivingTuning.staleAsStoppedS * 1000;
    if (!_active) {
      final f = _fastSince;
      if (fresh && f != null && now.difference(f).inMilliseconds >= DrivingTuning.enterHoldS * 1000) {
        _active = true;
      }
    } else {
      final s = _slowSince;
      if (!fresh || (s != null && now.difference(s).inMilliseconds >= DrivingTuning.exitHoldS * 1000)) {
        _active = false;
        _fastSince = null;
      }
    }
    return _active != before;
  }

  /// The layout to show for [pref] (Auto follows the detector).
  bool shown(DrivingLayoutPref pref) => switch (pref) {
        DrivingLayoutPref.always => true,
        DrivingLayoutPref.never => false,
        DrivingLayoutPref.auto => _active,
      };
}
