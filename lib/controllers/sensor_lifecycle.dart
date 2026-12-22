import 'dart:async';
import 'package:flutter_compass/flutter_compass.dart';
import 'package:geolocator/geolocator.dart';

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
  final void Function(CompassEvent) onCompass;
  final void Function() onTick;
  final AndroidSettings Function({ForegroundNotificationConfig? fg}) buildSettings;

  SensorLifecycle({
    required this.onPosition,
    required this.onCompass,
    required this.onTick,
    required this.buildSettings,
  });

  StreamSubscription<Position>? _posSub;
  StreamSubscription<CompassEvent>? _compassSub;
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
  static const _bgNotif = ForegroundNotificationConfig(
    notificationTitle: 'QTH Helper',
    notificationText: 'GPS tracking active',
    enableWakeLock: true,
  );

  // ── Compass ────────────────────────────────────────────────────────────────
  bool _compassStarted = false;

  void startCompass() {
    _compassStarted = true;
    _compassSub ??= FlutterCompass.events?.listen(onCompass);
  }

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
    if (_compassStarted) _compassSub ??= FlutterCompass.events?.listen(onCompass);
  }

  // ── 1 Hz tick ────────────────────────────────────────────────────────────────
  void ensureTimer() => _timer ??= Timer.periodic(_tick, (_) => onTick());
  void stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  // ── GPS position stream ──────────────────────────────────────────────────────
  /// Foreground stream (screen on).
  void startForegroundGps() => _restartGps(buildSettings());

  /// Background stream (screen off) — carries the foreground-service notification.
  void startBackgroundGps() => _restartGps(buildSettings(fg: _bgNotif));

  void stopGps() {
    _posSub?.cancel();
    _posSub = null;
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
