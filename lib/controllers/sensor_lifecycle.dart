import 'dart:async';
import 'package:geolocator/geolocator.dart';

import 'native_compass.dart';

/// What runs while the dashboard is NOT in front (app paused), per background
/// consumer — pure policy, tested in sensor_lifecycle_test.dart (§5.5, §9).
///
///   * GPS-on-lock / anchor: background GPS (foreground service). The 1 Hz tick
///     only while anchoring (snapshot poll + GPS keep-alive); GPS-on-lock alone
///     needs no tick with nothing on screen.
///   * Floating overlay: compass + tick + GPS while it is VISIBLE, i.e. another
///     app is in front and the screen is on ([interactive]). With the screen
///     off nothing is visible: the overlay alone keeps nothing running.
///   * No consumer: everything released.
typedef BackgroundSensorPlan = ({bool gps, bool compass, bool tick});

BackgroundSensorPlan backgroundSensorPlan({
  required bool gpsOnLock,
  required bool anchorActive,
  required bool overlayEnabled,
  required bool interactive,
}) {
  final overlayVisible = overlayEnabled && interactive;
  return (
    gps: gpsOnLock || anchorActive || overlayVisible,
    compass: overlayVisible,
    tick: anchorActive || overlayVisible,
  );
}

/// Owns the dashboard's sensor *plumbing* — the GPS position stream, the compass
/// subscription, and the 1 Hz tick timer — plus their start/stop/pause lifecycle.
///
/// It deliberately holds NO sensor state and does NO orchestration: the owning
/// widget supplies the event handlers ([onPosition], [onCompass], [onTick]) and a
/// [buildSettings] callback (which still reads live state like charger/anchoring),
/// so the data flow and ordering are identical to having the subscriptions inline.
/// This separates "how the sensor subscriptions are managed across the app
/// lifecycle" from the widget's layout and orchestration. No `BuildContext`.
class SensorLifecycle {
  final void Function(Position) onPosition;
  final void Function(CompassReading) onCompass;
  final void Function() onTick;
  final AndroidSettings Function({ForegroundNotificationConfig? fg}) buildSettings;

  SensorLifecycle({
    required this.onPosition,
    required this.onCompass,
    required this.onTick,
    required this.buildSettings,
  });

  StreamSubscription<Position>? _posSub;
  StreamSubscription<CompassReading>? _compassSub;
  Timer? _timer;

  static const _tick = Duration(seconds: 1);

  /// Whether a GPS stream asks geolocator for MSL altitude (`useMSLAltitude`).
  /// On Android that registers an NMEA listener whose sentences (~1/s) are
  /// parsed on the main thread for the life of the stream. MSL altitude is
  /// only SHOWN (dashboard altitude, the summit Δ estimate) while the screen is
  /// on, so only the foreground stream asks for it; the screen-off background
  /// stream (GPS-on-lock, anchor, overlay) does not. Fix delivery is the same
  /// either way, so the anchor's liveness-based GPS-loss detection is
  /// unaffected. (A finer rule — MSL only near a summit — was rejected: the
  /// dashboard altitude would then switch between ellipsoid and MSL heights,
  /// 30-50 m apart in Central Europe.)
  static bool useMslAltitude({required bool background}) => !background;

  // Foreground-service notification for background (screen-off) GPS — required by
  // Android API 26+ to keep location updates flowing while the app is backgrounded.
  // No wake lock: geolocator's would be an untimed PARTIAL_WAKE_LOCK held for the
  // whole session (CPU never sleeps). Location updates are still delivered to a
  // foreground service with the CPU asleep (the system wakes it per fix), and the
  // anchor alarm holds its own native wake lock (AnchorMonitorService).
  static const bgNotification = ForegroundNotificationConfig(
    notificationTitle: 'QTH Helper',
    notificationText: 'GPS tracking active',
    enableWakeLock: false,
  );

  // ── Compass ────────────────────────────────────────────────────────────────
  bool _compassStarted = false;

  void startCompass() {
    _compassStarted = true;
    _compassSub ??= NativeCompass.events.listen(onCompass);
  }

  /// Whether compass events are currently subscribed (tests / policy checks).
  bool get compassRunning => _compassSub != null;

  /// Whether the 1 Hz tick is running.
  bool get timerRunning => _timer != null;

  /// Whether a GPS stream is open; [gpsBackground] tells which kind.
  bool get gpsRunning => _posSub != null;
  bool get gpsBackground => _gpsBackground;
  bool _gpsBackground = false;

  /// Stops compass events. Cancels (not `pause`s) the subscription: the compass
  /// is a broadcast EventChannel stream, so a paused subscription keeps the
  /// native sensor registered and BUFFERS every event until resumed. Cancelling
  /// the last listener unregisters the sensor.
  void pauseCompass() {
    _compassSub?.cancel();
    _compassSub = null;
  }

  /// Restarts compass events after [pauseCompass] — only if [startCompass] ran
  /// (e.g. not before the location permission was granted).
  void resumeCompass() {
    if (_compassStarted) _compassSub ??= NativeCompass.events.listen(onCompass);
  }

  // ── 1 Hz tick ────────────────────────────────────────────────────────────────
  void ensureTimer() => _timer ??= Timer.periodic(_tick, (_) => onTick());
  void stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  // ── GPS position stream ──────────────────────────────────────────────────────
  /// Foreground stream (screen on).
  void startForegroundGps() {
    _gpsBackground = false;
    _restartGps(buildSettings());
  }

  /// Background stream (screen off) — carries the foreground-service notification.
  void startBackgroundGps() {
    _gpsBackground = true;
    _restartGps(buildSettings(fg: bgNotification));
  }

  void stopGps() {
    _posSub?.cancel();
    _posSub = null;
    _gpsBackground = false;
  }

  /// Applies [plan] while the app is paused; a part already in the wanted
  /// state is left alone (no needless GPS stream restart).
  void applyBackground(BackgroundSensorPlan plan) {
    if (plan.compass) {
      resumeCompass();
    } else {
      pauseCompass();
    }
    if (plan.tick) {
      ensureTimer();
    } else {
      stopTimer();
    }
    if (!plan.gps) {
      stopGps();
    } else if (!gpsRunning || !_gpsBackground) {
      startBackgroundGps();
    }
  }

  void _restartGps(AndroidSettings settings) {
    _posSub?.cancel();
    _posSub = Geolocator.getPositionStream(locationSettings: settings)
        .listen(onPosition, onError: (_) {});
  }

  void dispose() {
    _posSub?.cancel();
    _compassSub?.cancel();
    _timer?.cancel();
  }
}
