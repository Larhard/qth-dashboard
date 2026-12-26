import 'dart:async';
import 'dart:math' as math;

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
  static const _kUseNet   = 'anchor_use_network';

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
  String  _gpsHint = '';
  bool    _muted          = false;
  bool    _hasFix         = false;
  int     _batteryPct     = 100;
  bool    _charging       = true;
  // Per-cause levels (0/1/2) and "muted while still active" flags.
  int     _dragLevel = 0, _gpsLevel = 0, _battLevel = 0;
  bool    _mutedDrag = false, _mutedGps = false, _mutedBatt = false;
  // POSITION cause (warning only): fixes arrive but none passes the distance
  // gate — drift cannot be measured. [_posAccuracyM] = the rejected accuracy.
  int     _posLevel = 0;
  bool    _mutedPos = false;
  double  _posAccuracyM = 0;
  // The native quiet test tone is playing (from the snapshot; see [testing]).
  bool    _testing = false;
  Timer?  _testSync;
  // Display only: seconds since the last usable fix, and whether that is too
  // old to show a confident distance (threshold: native Tuning.Anchor).
  int     _positionAgeS   = 0;
  bool    _positionStale  = false;
  // The siren audio really plays (false: AudioTrack failed; native retries).
  bool    _soundOk        = true;
  // The native foreground service could not be started: the watch is NOT
  // running (no GPS feed, no survival). From the snapshot or the start call.
  bool    _watchFailedNative = false;
  bool    _startFailed       = false;

  /// Bumped on every drop / re-drop / lift. A drop that awaited a fresh fix is
  /// discarded when this changed meanwhile (e.g. the anchor was lifted).
  int _generation = 0;

  // Notification permission state (null = not checked yet / not Android).
  bool? _notificationsAllowed;
  bool? _fullScreenAllowed;

  /// Called by the dashboard whenever the polled snapshot changes.
  void Function()? onStateChanged;

  /// Bumped on every snapshot / state change. The app-wide alarm overlay
  /// ([AnchorAlarmHost]) listens here, so it shows above every route and state.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// The native test tone stops itself after this long (Tuning.Audio.
  /// TEST_AUTOSTOP_MS, guarded by tuning_sync_test).
  static const Duration testAutoStop = Duration(milliseconds: 60000);

  /// A drop must use a fix at most this old (else a fresh one is requested).
  static const Duration freshFixMaxAge = Duration(seconds: 10);

  /// A fix timestamp this far in the FUTURE is clock skew, still "fresh"; more
  /// is not trusted.
  static const Duration freshFixMaxFuture = Duration(seconds: 2);

  /// A drop with a fix less accurate than min(radius × this, [dropMaxAccuracyM])
  /// asks for confirmation first.
  static const double dropMaxAccuracyRadiusFrac = 0.5;
  static const double dropMaxAccuracyM = 25.0;

  /// The accuracy (m) above which a drop at [radiusM] asks for confirmation.
  static double dropAccuracyLimitM(double radiusM) =>
      math.min(radiusM * dropMaxAccuracyRadiusFrac, dropMaxAccuracyM);

  /// A fix taken at [timestamp] is fresh enough to drop at, at [now]: at most
  /// [freshFixMaxAge] old, and at most [freshFixMaxFuture] in the future (clock
  /// skew) — never `.abs()`, which would accept a timestamp far in the future.
  static bool isFreshFix(DateTime timestamp, DateTime now) {
    final age = now.difference(timestamp);
    return age <= freshFixMaxAge && age >= -freshFixMaxFuture;
  }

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
  /// Why the GPS receiver is silent (native diagnosis), '' when unknown / fine.
  String           get gpsHint         => _gpsHint;

  /// Wi-Fi / cell positions count as "the watch still has a position" (default
  /// on): only a total loss of position raises the GPS-loss cause. Coarse fixes
  /// still cannot move the distance, so they end in the "can't measure drift"
  /// warning. Off = only the GPS receiver counts.
  bool get useNetworkPositions => _store.read<bool>(_kUseNet) ?? true;

  /// Persists the setting and, while anchored, hands it to the native watch.
  Future<void> setUseNetworkPositions(bool on) async {
    await _store.write(_kUseNet, on);
    _changed();
    if (_active) await startWatch();
  }

  /// Native GPS health for the anchor sheet: 'warnings' (settings that would
  /// silence GPS), 'status' (live receiver lines while anchored), 'log' (recent
  /// GPS events) and 'device'. Null without a native side.
  Future<Map<String, Object?>?> gpsHealth() async {
    try {
      final m = await _ch.invokeMapMethod<String, Object?>('getGpsHealth');
      return m;
    } catch (_) {
      return null;
    }
  }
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
  int              get positionLevel   => _posLevel;
  bool             get mutedPosition   => _mutedPos;
  /// Accuracy (m) of the rejected fixes behind the POSITION cause.
  double           get positionAccuracyM => _posAccuracyM;
  /// The native quiet test tone is playing — from the native snapshot, so a
  /// warning that replaced the test is reflected ("Stop test" goes away).
  bool             get testing         => _testing;
  /// Alarm notifications are known to be off (permission denied / disabled).
  bool             get notificationsOff => _notificationsAllowed == false;
  /// Android 14+: full-screen alarm intents are known to be denied.
  bool             get fullScreenOff    => _fullScreenAllowed == false;
  int              get positionAgeS     => _positionAgeS;
  bool             get positionStale    => _positionStale;
  bool             get soundOk          => _soundOk;
  /// The anchor watch (native foreground service) is known NOT to be running.
  bool             get watchFailed      => _active && (_watchFailedNative || _startFailed);
  int              get generation       => _generation;

  /// What the alarm UI shows right now: the overall level and the level of each
  /// RINGING (un-muted) cause, in native Cause order (DRAG, GPS, BATTERY,
  /// POSITION). Sent
  /// with the mute, so only what the user saw is muted; also the hold-to-mute
  /// reset key (a change while holding restarts the hold).
  List<int> get shownLevels => [
        _mutedDrag ? 0 : _dragLevel,
        _mutedGps ? 0 : _gpsLevel,
        _mutedBatt ? 0 : _battLevel,
        _mutedPos ? 0 : _posLevel,
      ];
  String get shownKey => '${_level.index}|${shownLevels.join(',')}';

  /// Human-readable active causes: ringing ones by default, the muted ones with
  /// [muted]. E.g. "Dragging 63 m (radius 50 m)", "GPS lost 75 s", "Battery 18 %".
  List<String> reasons({bool muted = false}) => [
        if (_dragLevel > 0 && _mutedDrag == muted)
          _dragLevel >= 2
              ? 'Dragging ${(_distanceM ?? 0).round()} m (radius ${_radiusM.round()} m)'
              : 'Near the limit: ${(_distanceM ?? 0).round()} m of ${_radiusM.round()} m',
        if (_gpsLevel > 0 && _mutedGps == muted)
          'GPS lost $_gpsLossSeconds s${_gpsHint.isEmpty ? '' : ' — $_gpsHint'}',
        if (_battLevel > 0 && _mutedBatt == muted) 'Battery low: $_batteryPct %',
        if (_posLevel > 0 && _mutedPos == muted)
          "Can't measure drift — position too inaccurate (±${_posAccuracyM.round()} m)",
      ];

  /// Short cause names for compact labels ("DRAG", "GPS", "BATTERY", "POSITION").
  List<String> causeNames({bool muted = false}) => [
        if (_dragLevel > 0 && _mutedDrag == muted) 'DRAG',
        if (_gpsLevel > 0 && _mutedGps == muted) 'GPS',
        if (_battLevel > 0 && _mutedBatt == muted) 'BATTERY',
        if (_posLevel > 0 && _mutedPos == muted) 'POSITION',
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
    _generation++;
    _lat = lat; _lon = lon;
    _radiusM = radiusM; _warningFraction = warningFraction;
    _active = true;
    if (moved) {
      // A new position: the native side resets to SAFE (a radius change keeps
      // the live state, which the next refresh brings back).
      _level = AnchorAlarmLevel.idle;
      _muted = false; _hasFix = false;
      _gpsLossSeconds = 0; _gpsHint = ''; _distanceM = 0.0; _bearingDeg = 0.0;
      _clearCauses();
    }
    _persist();
    _changed();
  }

  void liftAnchor() {
    _generation++;
    _active = false;
    _startFailed = false; _watchFailedNative = false;
    _level = AnchorAlarmLevel.idle;
    _muted = false; _hasFix = false;
    _distanceM = null; _bearingDeg = null; _gpsLossSeconds = 0; _gpsHint = '';
    _clearCauses();
    _clearPersisted();
    _changed();
  }

  void _clearCauses() {
    _dragLevel = _gpsLevel = _battLevel = _posLevel = 0;
    _mutedDrag = _mutedGps = _mutedBatt = _mutedPos = false;
    _posAccuracyM = 0;
    _positionAgeS = 0; _positionStale = false; _soundOk = true;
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
    _gpsLossSeconds = 0; _gpsHint = ''; _distanceM = null; _bearingDeg = null;
    return true;
  }

  // ── Native bridge ─────────────────────────────────────────────────────────────

  /// Start (or re-deliver the config to) the native watch: arms the controller
  /// in-process and starts the foreground service. A refusal is remembered and
  /// shown ("Anchor watch NOT running"), never hidden.
  Future<bool> startWatch() async {
    final lat = _lat, lon = _lon;
    if (!_active || lat == null || lon == null) return false;
    bool ok;
    try {
      ok = await _ch.invokeMethod<bool>('startAnchorService', {
            'lat': lat, 'lon': lon,
            'radius': _radiusM, 'warnFrac': _warningFraction,
            'useNetwork': useNetworkPositions,
          }) ??
          true; // older native side answered null: assume started
    } on MissingPluginException {
      ok = true; // no native side (tests / desktop)
    } catch (_) {
      ok = false;
    }
    if (_startFailed != !ok) {
      _startFailed = !ok;
      _changed();
    }
    return ok;
  }

  /// Lifts the anchor the way the app's Lift does (registered by the home
  /// screen: it also restores the GPS settings). Null: only the service side.
  VoidCallback? liftHandler;

  /// A full ALARM acknowledged (3-second hold on the splash) = the anchor is
  /// lifted (user decision 2026-12-26): the watch stops and nothing rings
  /// again until the anchor is dropped again.
  void liftFromAlarm() {
    final h = liftHandler;
    if (h != null) {
      h();
    } else {
      liftAnchor();
      stopWatch();
    }
  }

  /// Stop the native watch (disarms in-process, stops the service).
  Future<void> stopWatch() async {
    try {
      await _ch.invokeMethod('stopAnchorService');
    } catch (_) {}
  }

  /// Poll the native authority for the current alarm snapshot.
  /// Called once per second by the app-wide [AnchorAlarmHost] while an anchor is
  /// active and the app is in the foreground, and on resume.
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
    final testing = (s['testing'] as bool?) ?? false;
    if (!testing) {
      _testSync?.cancel(); // the native side says it stopped: no re-read needed
      _testSync = null;
    }
    if (s['active'] == false) {
      // Native not armed (yet): keep the config view; only the test tone state.
      if (testing != _testing) {
        _testing = testing;
        _changed();
      }
      return;
    }
    _testing        = testing;
    final lvl = (s['level'] as int? ?? 0).clamp(0, 2);
    _level          = AnchorAlarmLevel.values[lvl];
    _distanceM      = (s['distanceM'] as num?)?.toDouble();
    _bearingDeg     = (s['bearingDeg'] as num?)?.toDouble();
    _gpsLossSeconds = (s['gpsLossSeconds'] as int?) ?? 0;
    _gpsHint        = (s['gpsHint'] as String?) ?? '';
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
    _posLevel       = (s['posLevel'] as int?) ?? 0;
    _mutedPos       = (s['mutedPos'] as bool?) ?? false;
    _posAccuracyM   = (s['posAccuracyM'] as num?)?.toDouble() ?? 0;
    _positionAgeS   = (s['positionAgeS'] as int?) ?? 0;
    _positionStale  = (s['positionStale'] as bool?) ?? false;
    _soundOk        = (s['soundOk'] as bool?) ?? true;
    _watchFailedNative = (s['watchFailed'] as bool?) ?? false;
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
    _distanceM = null; _bearingDeg = null; _gpsLossSeconds = 0; _gpsHint = '';
    _batteryPct = 100; _charging = true;
    _notificationsAllowed = null; _fullScreenAllowed = null;
    _startFailed = false; _watchFailedNative = false;
    _testing = false; _testSync?.cancel(); _testSync = null;
    _clearCauses();
    revision.value++;
  }

  // ── Test tone ─────────────────────────────────────────────────────────────────

  /// Start the quiet test tone. False when refused: the native authority never
  /// plays it while a real WARNING / ALARM is active.
  ///
  /// [testing] then follows the native snapshot: the 1 Hz host poll while an
  /// anchor is active (a warning that replaces the test clears it), else ONE
  /// re-read just after the native auto-stop (no polling).
  Future<bool> startTest() async {
    bool ok;
    try {
      ok = await _ch.invokeMethod<bool>('startTestAlarm') ?? false;
    } catch (_) {
      ok = false;
    }
    if (ok) {
      _setTesting(true);
      _testSync?.cancel();
      _testSync = Timer(testAutoStop + const Duration(seconds: 1), _syncTesting);
    }
    return ok;
  }

  /// Stop the test tone. Never stops a real alarm (native checks the mode).
  Future<void> stopTest() async {
    _testSync?.cancel();
    _testSync = null;
    try {
      await _ch.invokeMethod('stopTestAlarm');
    } catch (_) {}
    _setTesting(false);
  }

  void _setTesting(bool v) {
    if (v == _testing) return;
    _testing = v;
    _changed();
  }

  /// One native re-read of the test-tone state (after its auto-stop).
  Future<void> _syncTesting() async {
    _testSync = null;
    try {
      final s = await _ch.invokeMethod<Map>('getAnchorSnapshot');
      if (s != null) _setTesting((s['testing'] as bool?) ?? false);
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

  /// Forward a foreground (fused) fix to the native authority. Its provider is
  /// unknown (geolocator does not say — it may be wifi / cell), so natively it
  /// is treated as a Wi-Fi / cell fix: it updates the DISTANCE — gated by
  /// [accuracyM] and only while fresh (`ageMs`, from [timestamp]) — and counts
  /// for the GPS-loss liveness only with [useNetworkPositions] on.
  void forwardPosition(double lat, double lon, double accuracyM, {required DateTime timestamp}) {
    if (!_active) return;
    _ch.invokeMethod('forwardPosition', {
      'lat': lat, 'lon': lon, 'acc': accuracyM,
      'ageMs': DateTime.now().difference(timestamp).inMilliseconds,
    }).catchError((_) {});
  }

  /// Acknowledge the alarm (3-second hold). Mutes only what the UI showed —
  /// [shownLevels] per cause at [shownState] (see [shownLevels] / [shownKey]) —
  /// at ≤ the shown level; a cause raised meanwhile keeps ringing. The UI
  /// updates from the snapshot fetched right after the native mute.
  Future<void> mute({required List<int> shownLevels, required int shownState}) async {
    try {
      await _ch.invokeMethod('muteAnchor', {'levels': shownLevels, 'state': shownState});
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
