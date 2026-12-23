import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get_storage/get_storage.dart';
import '../utils/anchor_math.dart';

export '../utils/anchor_math.dart' show AnchorAlarmLevel;

/// Foreground presenter for the anchor alarm.
///
/// The single source of truth for level computation and hardware is the native
/// [AnchorController] / [AnchorMonitorService].  This Dart class:
///   • holds the persisted anchor configuration (so the UI knows radius etc.),
///   • mirrors the live snapshot polled from native (for display only),
///   • starts/stops the background service and persists config across kills.
///
/// It does NOT drive the alarm hardware directly — that would create a second
/// authority and the dual-instance audio conflict that field testing exposed.
class AnchorService {
  AnchorService._();
  static final instance = AnchorService._();

  static const _ch    = MethodChannel('qth_helper/anchor_alarm');
  static final _store = GetStorage();

  // ── Persistence keys ────────────────────────────────────────────────────────
  static const _kActive   = 'anchor_active';
  static const _kLat      = 'anchor_lat';
  static const _kLon      = 'anchor_lon';
  static const _kRadius   = 'anchor_radius';
  static const _kWarnFrac = 'anchor_warn_frac';
  static const _kPrevGps  = 'anchor_prev_gps';

  // ── Configuration (persisted) ────────────────────────────────────────────────
  double? _lat, _lon;
  double  _radiusM         = 50.0;
  double  _warningFraction = 0.80;
  bool    _active          = false;
  bool    _prevGpsOnLock   = false;

  // ── Live snapshot (polled from native) ───────────────────────────────────────
  AnchorAlarmLevel _level = AnchorAlarmLevel.idle;
  double? _distanceM;
  double? _bearingDeg;
  int     _gpsLossSeconds = 0;
  bool    _muted          = false;
  bool    _hasFix         = false;
  int     _batteryPct     = 100;
  bool    _charging       = true;
  // Per-cause levels (0/1/2) and "muted while still active" flags.
  int     _dragLevel = 0, _gpsLevel = 0, _battLevel = 0;
  bool    _mutedDrag = false, _mutedGps = false, _mutedBatt = false;

  // Notification permission state (null = not checked yet / not Android).
  bool? _notificationsAllowed;
  bool? _fullScreenAllowed;

  /// Called by the dashboard whenever the polled snapshot changes.
  void Function()? onStateChanged;

  /// Bumped on every snapshot / state change. The app-wide alarm overlay
  /// ([AnchorAlarmHost]) listens here, so it shows above every route and state.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// A drop must use a fix at most this old (else a fresh one is requested).
  static const Duration freshFixMaxAge = Duration(seconds: 10);

  // ── Getters ─────────────────────────────────────────────────────────────────
  bool             get isActive        => _active;
  double?          get distanceM       => _distanceM;
  double?          get bearingDeg      => _bearingDeg;
  double           get radiusM         => _radiusM;
  double           get warningFraction => _warningFraction;
  double?          get anchorLat       => _lat;
  double?          get anchorLon       => _lon;
  AnchorAlarmLevel get level           => _level;
  bool             get gpsLost         => _gpsLossSeconds > 0;
  int              get gpsLossSeconds  => _gpsLossSeconds;
  bool             get isMuted         => _muted;
  bool             get hasFix          => _hasFix;
  int              get batteryPct      => _batteryPct;
  bool             get charging        => _charging;
  bool             get prevGpsOnLock   => _prevGpsOnLock;
  double           get warningRadiusM  => _radiusM * _warningFraction;
  int              get dragLevel       => _dragLevel;
  int              get gpsLevel        => _gpsLevel;
  int              get batteryLevel    => _battLevel;
  bool             get mutedDrag       => _mutedDrag;
  bool             get mutedGps        => _mutedGps;
  bool             get mutedBattery    => _mutedBatt;
  /// Alarm notifications are known to be off (permission denied / disabled).
  bool             get notificationsOff => _notificationsAllowed == false;
  /// Android 14+: full-screen alarm intents are known to be denied.
  bool             get fullScreenOff    => _fullScreenAllowed == false;

  /// Human-readable active causes: ringing ones by default, the muted ones with
  /// [muted]. E.g. "Dragging 63 m (radius 50 m)", "GPS lost 75 s", "Battery 18 %".
  List<String> reasons({bool muted = false}) => [
        if (_dragLevel > 0 && _mutedDrag == muted)
          _dragLevel >= 2
              ? 'Dragging ${(_distanceM ?? 0).round()} m (radius ${_radiusM.round()} m)'
              : 'Near the limit: ${(_distanceM ?? 0).round()} m of ${_radiusM.round()} m',
        if (_gpsLevel > 0 && _mutedGps == muted) 'GPS lost $_gpsLossSeconds s',
        if (_battLevel > 0 && _mutedBatt == muted) 'Battery low: $_batteryPct %',
      ];

  /// Short cause names for compact labels ("DRAG", "GPS", "BATTERY").
  List<String> causeNames({bool muted = false}) => [
        if (_dragLevel > 0 && _mutedDrag == muted) 'DRAG',
        if (_gpsLevel > 0 && _mutedGps == muted) 'GPS',
        if (_battLevel > 0 && _mutedBatt == muted) 'BATTERY',
      ];

  // ── Lifecycle ────────────────────────────────────────────────────────────────

  void dropAnchor({
    required double lat,
    required double lon,
    required double radiusM,
    required double warningFraction,
    required bool   prevGpsOnLock,
  }) {
    final moved = !_active || lat != _lat || lon != _lon;
    // GPS-on-lock as it was BEFORE the first drop: a "Change radius" / "Re-drop"
    // while anchored must not overwrite it with the forced-on value.
    if (!_active) _prevGpsOnLock = prevGpsOnLock;
    _lat = lat; _lon = lon;
    _radiusM = radiusM; _warningFraction = warningFraction;
    _active = true;
    if (moved) {
      // A new position: the native side resets to SAFE (a radius change keeps
      // the live state, which the next refresh brings back).
      _level = AnchorAlarmLevel.idle;
      _muted = false; _hasFix = false;
      _gpsLossSeconds = 0; _distanceM = 0.0; _bearingDeg = 0.0;
      _clearCauses();
    }
    _persist();
    _changed();
  }

  void liftAnchor() {
    _active = false;
    _level = AnchorAlarmLevel.idle;
    _muted = false; _hasFix = false;
    _distanceM = null; _bearingDeg = null; _gpsLossSeconds = 0;
    _clearCauses();
    _clearPersisted();
    _changed();
  }

  void _clearCauses() {
    _dragLevel = _gpsLevel = _battLevel = 0;
    _mutedDrag = _mutedGps = _mutedBatt = false;
  }

  void _changed() {
    onStateChanged?.call();
    revision.value++;
  }

  /// Restore configuration after the app was killed.  Returns true if an
  /// anchor was active.  The live snapshot is then re-synced via [refresh].
  bool loadFromStorage() {
    if (!(_store.read<bool>(_kActive) ?? false)) return false;
    _lat = _store.read<double>(_kLat);
    _lon = _store.read<double>(_kLon);
    _radiusM = _store.read<double>(_kRadius) ?? 50.0;
    _warningFraction = _store.read<double>(_kWarnFrac) ?? 0.80;
    _prevGpsOnLock = _store.read<bool>(_kPrevGps) ?? true;
    _active = true;
    _level = AnchorAlarmLevel.idle;
    _muted = false; _hasFix = false;
    _gpsLossSeconds = 0; _distanceM = null; _bearingDeg = null;
    return true;
  }

  // ── Native bridge ─────────────────────────────────────────────────────────────

  /// Poll the native authority for the current alarm snapshot.
  /// Called once per second by the home screen while anchoring, and on resume.
  Future<void> refresh() async {
    if (!_active) return;
    final Map? s;
    try {
      s = await _ch.invokeMethod<Map>('getAnchorSnapshot');
    } catch (_) { return; }
    if (s == null) return;
    applySnapshot(s);
  }

  /// Apply a native snapshot (see AnchorController.snapshot()).
  @visibleForTesting
  void applySnapshot(Map s) {
    if (s['active'] == false) return; // native not armed (yet): keep the config view
    final lvl = (s['level'] as int? ?? 0).clamp(0, 2);
    _level          = AnchorAlarmLevel.values[lvl];
    _distanceM      = (s['distanceM'] as num?)?.toDouble();
    _bearingDeg     = (s['bearingDeg'] as num?)?.toDouble();
    _gpsLossSeconds = (s['gpsLossSeconds'] as int?) ?? 0;
    _muted          = (s['muted'] as bool?) ?? false;
    _hasFix         = (s['hasFix'] as bool?) ?? false;
    _batteryPct     = (s['batteryPct'] as int?) ?? 100;
    _charging       = (s['charging'] as bool?) ?? true;
    _dragLevel      = (s['dragLevel'] as int?) ?? 0;
    _gpsLevel       = (s['gpsLevel'] as int?) ?? 0;
    _battLevel      = (s['battLevel'] as int?) ?? 0;
    _mutedDrag      = (s['mutedDrag'] as bool?) ?? false;
    _mutedGps       = (s['mutedGps'] as bool?) ?? false;
    _mutedBatt      = (s['mutedBatt'] as bool?) ?? false;
    _changed();
  }

  /// Test-only: mark an anchor active without touching storage or native.
  @visibleForTesting
  void debugSetActive({double radiusM = 50, double warningFraction = 0.8,
      double lat = 0, double lon = 0, bool prevGpsOnLock = false}) {
    _active = true;
    _lat = lat; _lon = lon;
    _radiusM = radiusM; _warningFraction = warningFraction;
    _prevGpsOnLock = prevGpsOnLock;
    _changed();
  }

  /// Test-only: forget everything (singleton) without storage / native calls.
  @visibleForTesting
  void debugReset() {
    _active = false; _lat = null; _lon = null;
    _radiusM = 50; _warningFraction = 0.8; _prevGpsOnLock = false;
    _level = AnchorAlarmLevel.idle; _muted = false; _hasFix = false;
    _distanceM = null; _bearingDeg = null; _gpsLossSeconds = 0;
    _batteryPct = 100; _charging = true;
    _notificationsAllowed = null; _fullScreenAllowed = null;
    _clearCauses();
    revision.value++;
  }

  // ── Test tone ─────────────────────────────────────────────────────────────────

  /// Start the quiet test tone. False when refused: the native authority never
  /// plays it while a real WARNING / ALARM is active.
  Future<bool> startTest() async {
    try {
      return await _ch.invokeMethod<bool>('startTestAlarm') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Stop the test tone. Never stops a real alarm (native checks the mode).
  Future<void> stopTest() async {
    try {
      await _ch.invokeMethod('stopTestAlarm');
    } catch (_) {}
  }

  // ── Alarm notifications (Android 13+ permission, 14+ full-screen intent) ─────

  void _applyNotificationStatus(Map? m) {
    if (m == null) return;
    final n = m['notifications'] as bool?;
    final f = m['fullScreen'] as bool?;
    if (n == _notificationsAllowed && f == _fullScreenAllowed) return;
    _notificationsAllowed = n;
    _fullScreenAllowed = f;
    _changed();
  }

  /// Re-read what the user allows. Returns {notifications, fullScreen,
  /// canRequest} or null off Android.
  Future<Map?> checkNotifications() async {
    try {
      final m = await _ch.invokeMethod<Map>('notificationStatus');
      _applyNotificationStatus(m);
      return m;
    } catch (_) {
      return null;
    }
  }

  /// Android 13+ runtime prompt for notifications; answers the new status.
  Future<Map?> requestNotifications() async {
    try {
      final m = await _ch.invokeMethod<Map>('requestNotificationPermission');
      _applyNotificationStatus(m);
      return m;
    } catch (_) {
      return null;
    }
  }

  Future<void> openNotificationSettings() =>
      _ch.invokeMethod('openNotificationSettings').catchError((_) {});

  Future<void> openFullScreenSettings() =>
      _ch.invokeMethod('openFullScreenIntentSettings').catchError((_) {});

  /// Forward a (reliable, fused) foreground GPS fix to the native authority so
  /// the GPS-loss timer is reset by the most reliable source available.
  /// [accuracyM] lets the native side reject coarse fixes for distance.
  void forwardPosition(double lat, double lon, double accuracyM) {
    if (!_active) return;
    _ch.invokeMethod('forwardPosition',
        {'lat': lat, 'lon': lon, 'acc': accuracyM}).catchError((_) {});
  }

  /// Acknowledge the alarm (3-second hold).  Mutes the causes active right now
  /// (each re-rings if it gets worse; other causes still ring).  The UI updates
  /// from the snapshot fetched right after the native mute.
  Future<void> mute() async {
    try {
      await _ch.invokeMethod('muteAnchor');
    } catch (_) {}
    await refresh();
  }

  // ── Persistence helpers ───────────────────────────────────────────────────────

  void _persist() {
    _store.write(_kActive, true);
    _store.write(_kLat, _lat);
    _store.write(_kLon, _lon);
    _store.write(_kRadius, _radiusM);
    _store.write(_kWarnFrac, _warningFraction);
    _store.write(_kPrevGps, _prevGpsOnLock);
  }

  void _clearPersisted() {
    for (final k in [_kActive, _kLat, _kLon, _kRadius, _kWarnFrac, _kPrevGps]) {
      _store.remove(k);
    }
  }
}
