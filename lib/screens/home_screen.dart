import 'dart:async';
import '../utils/track_bearing.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart';
import 'package:get_storage/get_storage.dart';
import 'package:geolocator/geolocator.dart';
import '../config/tuning.dart';
import '../theme/material_theme.dart' show paletteActionStyle;
import '../controllers/build_memo.dart';
import '../controllers/driving_mode.dart';
import '../controllers/mob_fix.dart';
import '../controllers/native_compass.dart';
import '../controllers/sensor_lifecycle.dart';
import '../utils/heading_source.dart';
import '../services/declination_service.dart';
import '../services/in_zone_service.dart';
import '../services/live_position.dart';
import '../services/waypoint_service.dart';
import '../utils/coordinate_utils.dart';
import '../utils/geo_utils.dart';
import '../utils/mgrs_utils.dart';
import '../utils/units.dart';
import '../utils/gpx_utils.dart';
import '../services/anchor_service.dart';
import '../services/overlay_service.dart';
import '../widgets/arrow_widget.dart';
import '../widgets/anchor_card.dart';
import '../widgets/dashboard_layout.dart';
import '../widgets/dashboard_vm.dart';
import '../widgets/compass_painters.dart' show BearingMarker, MarkerKind, MarkerKindStyle;
import '../widgets/coords_section.dart';
import '../widgets/city_section.dart';
import '../widgets/heading_section.dart';
import '../widgets/waypoint_sections.dart';
import '../widgets/reference_section.dart';
import '../widgets/ref_detail_sheet.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../models/poi_user_data.dart' show PoiRatingFilter;
import '../services/activation_service.dart';
import '../services/poi_service.dart';
import '../services/pinned_zones_service.dart' show PinnedZones;
import '../services/reference_service.dart';
import '../widgets/city_detail_sheet.dart';
import '../widgets/pinned_zones_ui.dart' show ZonePinActions;
import '../widgets/covered_route_aware.dart';
import 'debug_screen.dart';
import 'waypoints_screen.dart';

/// Why the dashboard has no position, when it is not just acquiring.
enum _GpsBlock { none, permission, permissionForever, servicesOff }

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with WidgetsBindingObserver, TickerProviderStateMixin, CoveredRouteAware<HomeScreen> {
  // ── Constants ───────────────────────────────────────────────────────────
  // Tunable values live in lib/config/tuning.dart; these are local aliases so
  // call sites stay terse.  Adjust the value in tuning.dart, not here.
  static const _cityRecalcThresholdM = DisplayTuning.cityRecalcThresholdM;

  // ── GPS / compass / tick lifecycle ────────────────────────────────────────
  // Subscription + timer plumbing lives in the controller; this widget keeps the
  // event handlers and orchestration. Built in initState.
  late final SensorLifecycle _sensors;

  // ── GPS state ─────────────────────────────────────────────────────────────
  Position? _position;
  double? _lastValidGpsHeading;
  // Nearest POI of the current category (city / port / ham reference).
  PoiHit? _nearestPoi;
  // The optional second dashboard POI row (Settings → Dashboard).
  PoiHit? _secondPoi;
  // Last seen "Private playgrounds" setting, rating filter and ratings
  // revision: a change re-queries the nearest POI (other ActivationService
  // changes — activation dates, notes, the "Show" filter — don't).
  bool _showRestricted = ActivationService.instance.showRestricted;
  PoiRatingFilter _ratingFilter = ActivationService.instance.ratingFilter;
  int _ratingsRev = ActivationService.instance.favouritesRevision;
  Position? _lastCityCalcPos;
  // Why there is no position yet, when it is not just "acquiring" (first run
  // without permission, location services off): the screen says so and offers
  // the way out instead of waiting forever.
  _GpsBlock _block = _GpsBlock.none;

  // Cached display strings — updated in GPS listener, read in build.
  // Avoids re-running formatLat/formatLon/maidenhead on every widget rebuild.
  String _cachedLatStr = '';
  String _cachedLonStr = '';
  String _cachedLocStr = '';
  double _cachedAlt = 0;
  double _cachedAccuracy = 0;

  // ── Compass state ─────────────────────────────────────────────────────────
  double _compassHeading = 0;
  bool _compassReceived = false;
  // ValueNotifier drives the secondary arrow directly, bypassing setState batching.
  final _compassNotifier = ValueNotifier<double>(0.0);
  // The primary heading: the dial, the degree readout and every bearing arrow
  // (POI / nav / MOB / anchor) listen to it, so a compass event rebuilds those
  // few widgets and never the dashboard (setState only when the heading
  // SOURCE, colour or label changes — on fixes / toggles, not compass ticks).
  final _headingNotifier = ValueNotifier<double>(0.0);
  // The 1 Hz tick for the clock / stale counter / MOB elapsed rows (they listen;
  // the dashboard does not rebuild every second). Bumped only while visible.
  final _tick = ValueNotifier<DashTick>((seq: 0, staleSec: 0));
  // The MOB point's fix and its refresh when the fix was stale (§5.4).
  final _mobFix = MobFixTracker();
  // One one-shot fix request at a time (with GPS lost they would pile up).
  bool _fixInFlight = false;
  final _poiMemo = MemoWidget();
  final _poi2Memo = MemoWidget();
  // Driving ("glance-and-go") layout: auto switch fed by the fixes and the
  // existing 1 Hz tick (no timer of its own); Settings can force it on/off.
  final _drivingDetector = DrivingDetector();
  // Category shown while there is no nearest POI (PoiService.current scans the
  // enabled categories): computed once, invalidated in [_recomputePoi].
  final _fallbackCategory = LazyValue<PoiCategory>();

  // ── Track azimuth ─────────────────────────────────────────────────────────
  // ── Track azimuth ─────────────────────────────────────────────────────────
  final _track = TrackBearingEstimator();

  // ── GPS staleness ─────────────────────────────────────────────────────────
  DateTime _lastGpsFix = DateTime.now();
  int _gpsStaleSeconds = 0; // 0 = fresh; > 0 = seconds since last fix

  // Charger state, used ONLY to pick the navigation GPS profile (power priority
  // off-charger).  Defaults to true (responsive) until the first native query.
  // The anchor GPS is unaffected — it always runs at full robustness.
  bool _charging = true;
  int _powerTick = 0; // counts stale-ticks for the periodic charging re-check

  // True while the screen is on (resumed lifecycle). Used to skip wasted
  // display work and city lookups when the GPS fires in LIVE mode background.
  bool _screenOn = true;
  // True while the display is on (PowerManager.isInteractive, kept current by
  // the native SCREEN_ON/OFF broadcast). Paused + interactive = another app in
  // front (the floating overlay is visible); paused + not interactive = screen
  // off (nothing is visible: the overlay alone keeps nothing running).
  bool _interactive = true;

  // ── Pocket-lock feature ───────────────────────────────────────────────────
  // When enabled: proximity sensor detects pocket → screen locks after 5 s.
  // Uses DevicePolicyManager.lockNow() if Device Admin is active; falls back to
  // screenBrightness=0 otherwise.
  // Default off — enabled by the user via long-press on the SCR toggle.
  static const _screenChannel = MethodChannel('qth_helper/screen');
  bool _pocketLockEnabled = GetStorage().read<bool>('pocket_lock') ?? false;

  // ── Heading arrow / source modes ─────────────────────────────────────────
  HeadingArrowMode  _headingArrowMode  = loadHeadingArrowMode();
  HeadingSourceMode _headingSourceMode = loadHeadingSourceMode();

  // ── Speed unit ────────────────────────────────────────────────────────────
  SpeedUnit _speedUnit = loadSpeedUnit();

  // ── Time display ──────────────────────────────────────────────────────────
  bool _timeUtc = loadTimeUtc();
  // Offset from system clock to GPS time, updated on every GPS fix.
  // DateTime.now() + _gpsClockOffset gives a GPS-calibrated current time
  // that ticks in real time between fixes.
  Duration _gpsClockOffset = Duration.zero;

  // ── Coordinate / locator format ────────────────────────────────────────────
  CoordFormat _coordFormat = loadCoordFormat();
  LocatorType _locatorType = loadLocatorType();

  // ── MOB hold-to-clear ─────────────────────────────────────────────────────
  // Driven by a real Stopwatch — immune to ticker mute/unmute jumps.
  static const _holdToClearMs = DisplayTuning.holdToClearMs;
  static const _rewindPerFrame = 0.05;
  late final Ticker _holdTicker;
  final Stopwatch _holdWatch = Stopwatch();
  bool _holding = false;
  double _clearProgress = 0.0;

  // ── GPS-on-lock mode ───────────────────────────────────────────────────────
  bool _gpsOnLock = false;

  // ── Anchor alarm ──────────────────────────────────────────────────────────
  // The alarm splash / warning banner + hold-to-mute live app-wide in
  // AnchorAlarmHost (MaterialApp.builder) so they show above every route and
  // above the waiting screen; the host also owns the 1 Hz snapshot poll (so it
  // works with the dashboard covered or disposed). The dashboard draws the card.

  // ── Anchor restore after kill ─────────────────────────────────────────────
  // Called post-frame when loadFromStorage() found a persisted anchor.
  // Restarts GPS lock, background service, and GPS stream — all idempotent.
  Future<void> _restoreAnchor() async {
    if (!mounted || !AnchorService.instance.isActive) return;
    final svc = AnchorService.instance;
    if (!_gpsOnLock) {
      setState(() => _gpsOnLock = true);
      GetStorage().write('gps_on_lock', true);
      _enableLiveModeWithPermission();
    }
    final started = await svc.startWatch();
    if (_gpsOnLock) _sensors.startBackgroundGps(); else _sensors.startForegroundGps();
    // Sync the live snapshot so an in-progress alarm shows its overlay at once.
    await svc.refresh();
    svc.checkNotifications(); // keeps the card's "notifications off" warning honest
    if (!mounted) return;
    setState(() {});
    _showSettingSnack(started
        ? 'Anchor alarm restored (radius ${svc.radiusM.round()} m). Background service active.'
        : 'Anchor watch NOT running — Android refused to start it. Reopen the app.');
  }

  // ── Day / Night mode ──────────────────────────────────────────────────────
  // Day  : full-contrast palette — readable in direct sunlight.
  // Night: red-only palette — preserves rhodopsin (night-vision accommodation)
  //        by emitting only long-wavelength light.  No greens, blues, or ambers.
  bool _dayMode = GetStorage().read<bool>('day_mode') ?? true;
  /// Semantic colour resolver for the current mode (see lib/theme/palette.dart).
  Palette get _pal => Palette.of(_dayMode);

  // Stable bundle of section action callbacks (built once in initState).
  late final DashboardActions _actions;

  // Immutable per-frame snapshot of the display state passed to section widgets.
  DashboardVm _buildVm(Position pos) => DashboardVm(
        dayMode: _dayMode,
        timeUtc: _timeUtc,
        speedUnit: _speedUnit,
        locatorType: _locatorType,
        coordFormat: _coordFormat,
        gpsOnLock: _gpsOnLock,
        pocketLockEnabled: _pocketLockEnabled,
        holdTarget: _holdTarget,
        clearProgress: _clearProgress,
        position: pos,
        heading: _heading,
        headingColor: _headingColor,
        secondaryHeadingColor: _secondaryHeadingColor,
        sourceLabel: _sourceLabel,
        headingValid: _intendedSourceHasData,
        windRose: _headingArrowMode == HeadingArrowMode.windRose,
        sourceAuto: _headingSourceMode == HeadingSourceMode.auto,
        trackBearing: _track.bearing,
        lastValidGpsHeading: _lastValidGpsHeading,
        compassNotifier: _compassNotifier,
        markers: _bearingMarkers(pos),
        nearestPoi: _nearestPoi,
        poiColor: _poiColor,
        poiSubColor: _poiSubColor,
        secondPoi: _secondPoi,
        poi2Color: _poi2Color,
        poi2SubColor: _poi2SubColor,
        latStr: _cachedLatStr,
        lonStr: _cachedLonStr,
        locStr: _cachedLocStr,
        altMeters: _cachedAlt,
        accuracyMeters: _cachedAccuracy,
        gpsClockOffset: _gpsClockOffset,
        gpsStaleSeconds: _gpsStaleSeconds,
        headingListenable: _headingNotifier,
        tick: _tick,
        mobStaleSince: _mobStaleSince,
      );

  DateTime? get _mobStaleSince => _mobFix.staleSince(WaypointService.instance.emergency?.id);

  void _toggleDayMode() {
    HapticFeedback.mediumImpact();
    setState(() => _dayMode = !_dayMode);
    GetStorage().write('day_mode', _dayMode);
    _showSettingSnack(_dayMode
        ? 'Day mode — full brightness'
        : 'Night mode — red only, preserves night vision');
  }

  // ── Derived ───────────────────────────────────────────────────────────────
  // ── Primary heading source ────────────────────────────────────────────────
  // magOnly mode: compass always primary.
  // auto mode:    GPS when fast (≥1.5 m/s), TRK when medium (≥0.5 m/s), MAG otherwise.
  // Secondary is always the complementary source (MAG in auto, TRK/GPS in magOnly).

  bool _gpsSpeedValid() {
    final p = _position;
    return p != null && gpsHeadingUsable(p.speed, p.heading);
  }

  // Heading-source selection is pure logic (see utils/heading_source.dart, tested
  // in heading_source_test.dart). This widget only supplies the live inputs.
  HeadingChoice get _hc => chooseHeadingSource(
        mode: _headingSourceMode,
        gpsUsable: _gpsSpeedValid(),
        trkAvailable: _track.bearing != null,
      );

  // True when GPS/TRK data is actually available — drives live degrees vs "---".
  bool get _intendedSourceHasData => _hc.hasData;


  double get _heading {
    // In auto mode before GPS/TRK data arrives: freeze the ring/primary arrow at
    // North rather than silently following MAG. The secondary MAG arrow/dash still
    // updates via ValueListenableBuilder.
    if (!_hc.hasData && _headingSourceMode == HeadingSourceMode.auto) {
      return 0.0;
    }
    return switch (_hc.computed) {
      HeadingSource.gps => _position?.heading ?? _compassHeading,
      HeadingSource.trk => _track.bearing ?? _compassHeading,
      HeadingSource.mag => _compassHeading,
    };
  }

  // Colour and label use the DISPLAY source.
  // GPS=green (kDGps), TRK=yellow (kDTrk), MAG=white (kDFg0); night shifts to reds.
  Color get _headingColor => switch (_hc.display) {
    HeadingSource.gps => _pal.gps,
    HeadingSource.trk => _pal.trk,
    HeadingSource.mag => _pal.pick(kDFg0, kN2),
  };

  String get _sourceLabel => _hc.display.label;

  Color get _secondaryHeadingColor {
    if (_headingSourceMode == HeadingSourceMode.auto) {
      return _pal.pick(kDFg0, kN3); // MAG secondary — dimmer than primary
    }
    // magOnly: secondary is TRK or GPS
    if (_track.bearing != null) {
      return _pal.pick(kDTrk, kN3); // TRK secondary
    }
    return _pal.pick(kDGps, kN3);   // GPS secondary
  }

  // POI accent colours — one hue per category (palette.dart); night → red ramp.
  PoiCategory get _poiCategory =>
      _nearestPoi?.category ?? _fallbackCategory.get(() => PoiService.instance.current);
  Color get _poiColor => _pal.poi(_poiCategory);
  Color get _poiSubColor => _pal.poiSub(_poiCategory);
  // The second row: its category's colours, as the first row's (at night the
  // same reds — the rows differ by shape: circle / square, on the ring too).
  Color get _poi2Color => _pal.poi(_secondPoi?.category ?? _poiCategory);
  Color get _poi2SubColor => _pal.poiSub(_secondPoi?.category ?? _poiCategory);

  // ── Lifecycle ─────────────────────────────────────────────────────────────
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _holdTicker = createTicker(_onHoldTick);
    // The alarm splash's hold lifts the anchor through the same path as Lift.
    AnchorService.instance.liftHandler = _liftFromAlarm;
    _syncPocketLock();
    _gpsOnLock = GetStorage().read<bool>('gps_on_lock') ?? false;
    AnchorService.instance.onStateChanged = _onAnchorStateChanged;
    ReferenceService.instance.revision.addListener(_recomputePoi);
    ActivationService.instance.revision.addListener(_onActivationChange);
    // In-zone badge / map highlight / entry alert (S24): evaluated on fixes only.
    InZoneService.instance
      ..onEntered = _onZoneEntered
      ..addListener(_onInZoneChanged)
      ..attach();
    DrivingLayoutSetting.pref.addListener(_onDrivingPrefChanged);
    DrivingSecondarySetting.pref.addListener(_onDrivingPrefChanged);
    _actions = DashboardActions(
      toggleHeadingArrowMode: _toggleHeadingArrowMode,
      toggleHeadingSource: _toggleHeadingSourceMode,
      toggleCoordFormat: _toggleCoordFormat,
      toggleLocatorType: _toggleLocatorType,
      toggleTimeZone: _toggleTimeZone,
      cycleSpeedUnit: _cycleSpeedUnit,
      cyclePoi: _cyclePoi,
      cycleSecondPoi: _cycleSecondPoi,
      toggleGpsLock: _toggleGpsLock,
      togglePocketLock: _togglePocketLock,
      openWaypoints: _openWaypoints,
      addMob: _addWaypoint,
      copy: _copyToClipboard,
      showPoiDetails: _showPoiDetails,
      startClear: _startClear,
      cancelClear: _cancelClear,
    );
    _sensors = SensorLifecycle(
      onPosition: _onPositionUpdate,
      onCompass: _onCompassEvent,
      onTick: _onStaleTick,
      buildSettings: _locationSettings,
    );
    // Restore anchor if it was active before the app was killed.
    if (AnchorService.instance.loadFromStorage()) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _restoreAnchor());
    }
    _sensors.ensureTimer();
    _screenChannel.setMethodCallHandler(_onScreenCall);
    _init(request: true);
    // Check for a GPX file that was opened to launch the app (cold start).
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkPendingGpx());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _holdTicker.dispose();
    AnchorService.instance.onStateChanged = null;
    if (AnchorService.instance.liftHandler == _liftFromAlarm) AnchorService.instance.liftHandler = null;
    ReferenceService.instance.revision.removeListener(_recomputePoi);
    ActivationService.instance.revision.removeListener(_onActivationChange);
    InZoneService.instance
      ..removeListener(_onInZoneChanged)
      ..onEntered = null
      ..detach();
    DrivingLayoutSetting.pref.removeListener(_onDrivingPrefChanged);
    DrivingSecondarySetting.pref.removeListener(_onDrivingPrefChanged);
    _screenChannel.setMethodCallHandler(null);
    _compassNotifier.dispose();
    _headingNotifier.dispose();
    _tick.dispose();
    _sensors.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _screenOn = false;
      _cancelClear();


      // Keep sensors alive only for a background consumer that needs them
      // (backgroundSensorPlan: GPS-on-lock, an active anchor, or the overlay
      // while it is visible). The screen-off broadcast may come before or
      // after this pause, so ask the system whether the screen is on first
      // (last known state if that fails); the broadcast re-applies the plan.
      // The floating overlay shows while the user is in another app — not
      // when the pause is the screen going off / locking (nobody sees it; the
      // next unlock shows it, [_onScreenChanged]).
      _screenChannel.invokeMethod<bool>('isInteractive').then((on) {
        if (on != null) _interactive = on;
      }).catchError((_) {}).whenComplete(() {
        if (!mounted || _screenOn) return;
        if (OverlayController.instance.enabled && _interactive) {
          _showOverlay(); // re-plans the sensors once it is up
        } else {
          _applyBackgroundPlan();
        }
      });
    } else if (state == AppLifecycleState.resumed) {
      _screenOn = true;
      _interactive = true;
      // Hide the overlay while the dashboard itself is in front (idempotent —
      // call whenever the feature is enabled, regardless of locally-tracked state).
      if (OverlayController.instance.enabled) OverlayController.instance.hide();
      // Compass only while the dashboard is visible (a page on top stops it).
      covered ? _sensors.pauseCompass() : _sensors.resumeCompass();
      _checkPocketLockOnResume();
      _sensors.ensureTimer();
      _sensors.startForegroundGps();
      _refreshChargingProfile(); // adapt nav GPS to charger state on each resume
      _requestImmediateGpsFix();
      _checkPendingGpx(); // handle files opened from other apps
      // Back from the system settings (permission / location switched on)?
      // Re-check without asking again (asking here would loop on a denial).
      if (_position == null) _init(request: false);
      _bumpTick();
      // Immediately sync the anchor snapshot so the alarm overlay / silence
      // button appears at once when the service raised the alarm in the
      // background (e.g. the service launched us, or the user tapped the
      // notification).  Without this the overlay would wait for the next tick.
      if (AnchorService.instance.isActive) {
        AnchorService.instance.refresh();
        // The user may have changed notification permissions in Settings.
        AnchorService.instance.checkNotifications();
      }
    }
  }

  // ── Covered by another page (map, waypoints, settings…) ───────────────────
  // The dashboard stays mounted underneath. Its display refreshes (compass,
  // stale tick, fixes) would schedule frames — with the map on top that means
  // re-rasterising the map up to 10×/s for nothing. While covered: the compass
  // is stopped and display refreshes skip setState ([refresh]); the GPS stream,
  // anchor forwarding / keep-alive, display caches and LivePosition.publish
  // (which the map follows) are untouched. Uncovering restarts the compass
  // and rebuilds once.
  @override
  void onCovered() {
    if (_screenOn) _sensors.pauseCompass();
  }

  @override
  void onUncovered() {
    if (_screenOn) _sensors.resumeCompass();
    _gpsStaleSeconds = DateTime.now().difference(_lastGpsFix).inSeconds;
    _bumpTick();
  }

  // ── Screen on / off while the app is in the background ────────────────────
  Future<Object?> _onScreenCall(MethodCall call) async {
    if (call.method == 'screen') {
      final on = (call.arguments as Map?)?['on'];
      if (on is bool) _onScreenChanged(on);
    }
    return null;
  }

  void _onScreenChanged(bool on) {
    _interactive = on;
    // Unlocked over another app: the overlay (if it was not shown on pause).
    if (on && !_screenOn && OverlayController.instance.enabled && !OverlayController.instance.isShown) {
      _showOverlay();
    }
    // In front, the resumed lifecycle owns the sensors (and the screen-off
    // pause arrives as a lifecycle change anyway).
    if (!_screenOn) _applyBackgroundPlan();
  }

  // Shows the overlay window and re-plans the sensors for whether it really
  // came up (no permission: nothing to feed, so no compass / GPS for it).
  void _showOverlay() {
    OverlayController.instance.onGone = () {
      if (mounted && !_screenOn) _applyBackgroundPlan();
    };
    OverlayController.instance.show().then((_) {
      if (mounted && !_screenOn) _applyBackgroundPlan();
    });
  }

  /// The sensors to keep while paused ([backgroundSensorPlan], §5.5 / §9).
  void _applyBackgroundPlan() {
    final plan = backgroundSensorPlan(
      gpsOnLock: _gpsOnLock,
      anchorActive: AnchorService.instance.isActive,
      // The window actually up (or being shown), not just the setting.
      overlayEnabled: OverlayController.instance.enabled && OverlayController.instance.isShown,
      interactive: _interactive,
    );
    _sensors.applyBackground(plan);
    if (plan.compass && _interactive) _pushOverlay(heartbeat: true);
  }

  // setState only while something is on screen (§5.5: no rebuilds from
  // background paths); covered pages update state without a rebuild ([refresh]).
  void _refreshVisible([VoidCallback? fn]) {
    if (!_screenOn) {
      fn?.call();
      return;
    }
    refresh(fn);
  }

  // The 1 Hz rows (clock, GPS stale counter, MOB elapsed) — visible only.
  void _bumpTick() {
    if (!_screenOn || covered || !mounted) return;
    _tick.value = (seq: _tick.value.seq + 1, staleSec: _gpsStaleSeconds);
  }

  void _requestImmediateGpsFix() {
    if (_fixInFlight) return; // one at a time: never pile up while GPS is lost
    _fixInFlight = true;
    Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high, timeLimit: GpsTuning.immediateFixTimeLimit),
    ).then((pos) {
      _fixInFlight = false;
      if (!mounted) return;
      _lastGpsFix = DateTime.now();
      _refineMob(pos, _lastGpsFix);
      _cachedLatStr = formatLatF(pos.latitude, _coordFormat);
      _cachedLonStr = formatLonF(pos.longitude, _coordFormat);
      _cachedLocStr = _locStr(pos.latitude, pos.longitude);
      _cachedAlt = pos.altitude;
      _cachedAccuracy = pos.accuracy;
      _gpsClockOffset = pos.timestamp.difference(DateTime.now());
      AnchorService.instance.forwardPosition(pos.latitude, pos.longitude, pos.accuracy,
          timestamp: pos.timestamp);
      if (_screenOn) LivePosition.publish(pos); // screens on top (map) follow the dashboard's fixes
      _refreshVisible(() {
        _position = pos;
        _gpsStaleSeconds = 0;
      });
      _bumpTick();
      if (_screenOn) InZoneService.instance.onFix(pos.latitude, pos.longitude, pos.accuracy);
    }).catchError((_) {
      _fixInFlight = false;
    });
  }

  // ── GPS staleness timer (driven by SensorLifecycle's 1 Hz tick) ────────────
  void _onStaleTick() {
    if (!mounted) return;
    final sec = DateTime.now().difference(_lastGpsFix).inSeconds;
    _gpsStaleSeconds = sec;
    // The clock / stale counter / MOB rows listen to the tick themselves: no
    // dashboard rebuild per second.
    _bumpTick();
    // Driving layout: completes a hold between sparse fixes / treats a long
    // silence as stopped; rebuilds only when the shown layout flips.
    if (_drivingDetector.onTick(DateTime.now()) &&
        DrivingLayoutSetting.pref.value == DrivingLayoutPref.auto) {
      _refreshVisible();
    }

    // Keep the floating overlay fresh; an unchanged frame is only a heartbeat.
    _pushOverlay(heartbeat: true);

    // Re-check the charger state every ~30 s so the nav power profile adapts even
    // during a long screen-on session (e.g. the user plugs in mid-drive).
    if (++_powerTick % GpsTuning.chargerRecheckTicks == 0) _refreshChargingProfile();

    // Anchor-only work (zero overhead when not anchoring).
    // (The 1 Hz anchor snapshot poll lives in the app-wide AnchorAlarmHost.)
    if (AnchorService.instance.isActive) {
      // GPS keep-alive — request a fresh single-fix if updates have stalled.
      // (Battery and GPS-loss are monitored natively in AnchorMonitorService so
      // they work even when the app is closed.) At most one in flight, each
      // given up after GpsTuning.immediateFixTimeLimit.
      if (sec > 0 && sec % GpsTuning.keepAliveFixAfterStaleSec == 0) {
        _requestImmediateGpsFix();
      }
    }
  }

  // ── Stream init ───────────────────────────────────────────────────────────
  // [request]: ask for the permission when it is not granted (first run, the
  // Retry button); on resume only re-check (asking there would loop: the
  // dialog itself pauses and resumes the app).
  bool _initRunning = false;
  Future<void> _init({required bool request}) async {
    if (_initRunning) return;
    _initRunning = true;
    try {
      await _initOnce(request: request);
    } finally {
      _initRunning = false;
    }
  }

  Future<void> _initOnce({required bool request}) async {
    LocationPermission perm;
    try {
      perm = await Geolocator.checkPermission();
      if (request && perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
    } catch (_) {
      perm = LocationPermission.denied;
    }
    if (!mounted) return;
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      final block = perm == LocationPermission.deniedForever
          ? _GpsBlock.permissionForever
          : _GpsBlock.permission;
      if (block != _block) setState(() => _block = block);
      return;
    }
    // The compass needs no location: it runs (waiting screen) even while
    // location services are off.
    _sensors.startCompass();
    bool services;
    try {
      services = await Geolocator.isLocationServiceEnabled();
    } catch (_) {
      services = true; // unknown: try the stream
    }
    if (!mounted) return;
    if (!services) {
      if (_block != _GpsBlock.servicesOff) setState(() => _block = _GpsBlock.servicesOff);
      return;
    }
    if (_block != _GpsBlock.none) setState(() => _block = _GpsBlock.none);
    if (!_sensors.gpsRunning) _sensors.startForegroundGps();
    _refreshChargingProfile(); // pick the right nav power profile at startup
  }

  // Compass event handler (declination correction + 0.5° gate). The ~10 Hz
  // throttle (DisplayTuning.compassMinIntervalMs) is applied natively, before
  // the channel (Tuning.Compass, kept equal by tuning_sync_test).
  // Never rebuilds the dashboard: the secondary MAG arrow listens to
  // [_compassNotifier], the primary heading to [_headingNotifier] (updated only
  // when the primary actually follows the compass: MAG source).
  void _onCompassEvent(CompassReading e) {
    final corrected =
        (e.heading + DeclinationService.instance.declination + 360) % 360;
    _compassHeading = corrected;
    final first = !_compassReceived;
    _compassReceived = true;
    if (!mounted) return;
    if (_screenOn && !covered) {
      const gate = DisplayTuning.compassRedrawMinDeltaDeg;
      if (first || headingDelta(corrected, _compassNotifier.value) >= gate) {
        _compassNotifier.value = corrected;
      }
      final hc = _hc;
      if (hc.computed == HeadingSource.mag && hc.hasData &&
          headingDelta(corrected, _headingNotifier.value) >= gate) {
        _headingNotifier.value = corrected;
      }
      if (first && _position == null) setState(() {}); // waiting screen: show the compass
    }
    // Feed the floating overlay (visible only with the screen on); an
    // unchanged frame is not sent.
    if (OverlayController.instance.isShown && _interactive) _pushOverlay();
  }

  // The position stream is cancelled when the screen turns off (see lifecycle
  // handler) and recreated here on resume, so the GNSS receiver isn't draining
  // power during long screen-off stretches on a hike.
  // Shared handler — called from both the normal (foreground) and background
  // (foreground-service) GPS streams.
  void _onPositionUpdate(Position pos) {
    _lastGpsFix = DateTime.now();
    // Driving-layout detector (cheap; the foreground path below rebuilds anyway).
    _drivingDetector.onFix(pos.speed, _lastGpsFix);
    _refineMob(pos, _lastGpsFix);
    if (_gpsStaleSeconds > 0) {
      _gpsStaleSeconds = 0;
      _bumpTick();
    }
    // Forward the foreground (fused) fix to the native anchor authority: it
    // updates the distance (gated, fresh); it counts for the GPS-loss liveness
    // only with "Use Wi-Fi / cell positions" on (a fused fix may be wifi / cell).
    AnchorService.instance.forwardPosition(pos.latitude, pos.longitude, pos.accuracy,
        timestamp: pos.timestamp);

    // GPS course is usable above the TRK threshold; cache it so the secondary
    // arrow appears even at walking pace.
    if (pos.speed >= GpsTuning.trkHeadingMinSpeed &&
        !pos.heading.isNaN && pos.heading >= 0) {
      _lastValidGpsHeading = pos.heading;
    }

    // Track bearing and declination run in both foreground and background —
    // they are the primary benefit of LIVE mode (fresh TRK on unlock).
    _updateTrackBearing(pos);
    DeclinationService.instance.update(pos.latitude, pos.longitude, pos.altitude);

    if (!_screenOn || !mounted) {
      // Screen is off / app backgrounded: skip the display caches + setState that
      // would be wasted with nothing on screen. Cache the raw position for resume.
      // NOTE: !mounted also guards against rare widget-disposal races.
      _position = pos;
      // EXCEPTION: the floating overlay is shown only in the background, and it
      // needs a fresh nearest-city + POI markers while driving. Recompute the city
      // (throttled) and push a frame so the overlay isn't frozen at the position
      // where the app was backgrounded.
      if (mounted && OverlayController.instance.isShown && _interactive) {
        final needsCity = _lastCityCalcPos == null ||
            Geolocator.distanceBetween(
                  _lastCityCalcPos!.latitude, _lastCityCalcPos!.longitude,
                  pos.latitude, pos.longitude,
                ) >= _cityRecalcThresholdM;
        if (needsCity) {
          _lastCityCalcPos = pos;
          _nearestPoi = PoiService.instance.nearest(pos.latitude, pos.longitude);
          _secondPoi = PoiService.instance.nearestSecond(pos.latitude, pos.longitude);
        }
        _pushOverlay();
      }
      return;
    }

    // Foreground: update display caches and rebuild.
    // Screens pushed on top (the map) take fixes from here — no second stream.
    LivePosition.publish(pos);
    _cachedLatStr = formatLatF(pos.latitude, _coordFormat);
    _cachedLonStr = formatLonF(pos.longitude, _coordFormat);
    _cachedLocStr = _locStr(pos.latitude, pos.longitude);
    _cachedAlt = pos.altitude;
    _cachedAccuracy = pos.accuracy;
    _gpsClockOffset = pos.timestamp.difference(DateTime.now());

    final needsCity = _lastCityCalcPos == null ||
        Geolocator.distanceBetween(
              _lastCityCalcPos!.latitude, _lastCityCalcPos!.longitude,
              pos.latitude, pos.longitude,
            ) >= _cityRecalcThresholdM;

    if (needsCity) {
      _lastCityCalcPos = pos;
      final poi = PoiService.instance.nearest(pos.latitude, pos.longitude);
      final poi2 = PoiService.instance.nearestSecond(pos.latitude, pos.longitude);
      refresh(() { _position = pos; _nearestPoi = poi; _secondPoi = poi2; });
    } else {
      refresh(() => _position = pos);
    }
    // In-zone: the dashboard POI's zone + pinned zones (no-op without zones;
    // listeners are notified only when a shown status changes).
    InZoneService.instance
      ..setCurrent(_nearestPoi)
      ..onFix(pos.latitude, pos.longitude, pos.accuracy);
  }

  // Builds the Geolocator settings for the current mode.
  //   • Anchoring → always full robustness: distanceFilter=0 + 3 s interval so a
  //     stationary boat keeps delivering fixes (never charging-dependent).
  //   • Navigating → power-aware: economical off-charger, responsive when charging.
  //     (It is fine for navigation to look "stale"/lost when stationary — the user
  //      is aware the vehicle isn't moving; power is the priority here.)
  AndroidSettings _locationSettings({ForegroundNotificationConfig? fg}) {
    final p = GpsTuning.profile(
      anchoring: AnchorService.instance.isActive,
      charging: _charging,
    );
    return AndroidSettings(
      accuracy: LocationAccuracy.high,
      // MSL (not ellipsoid) altitude: comparable with map / summit heights, which
      // the SOTA activation-zone estimate depends on (the geoid offset is 30-50 m
      // in Central Europe, more than the 25 m zone).
      // Only for the screen-on stream (see [SensorLifecycle.useMslAltitude]).
      useMSLAltitude: SensorLifecycle.useMslAltitude(background: fg != null),
      distanceFilter: p.distanceFilterM,
      intervalDuration: p.interval,
      foregroundNotificationConfig: fg,
    );
  }

  /// Query the charger state and, if it changed while navigating, restart the
  /// foreground stream so the new power profile takes effect.  Cheap; the anchor
  /// stream is intentionally unaffected.
  Future<void> _refreshChargingProfile() async {
    bool charging;
    try {
      charging = await _anchorAlarmChannel.invokeMethod<bool>('isCharging') ?? _charging;
    } catch (_) { return; }
    if (!mounted || charging == _charging) return;
    _charging = charging;
    // Only the navigating foreground stream depends on charger state.
    if (_screenOn && !AnchorService.instance.isActive) _sensors.startForegroundGps();
  }

  // ── Track azimuth ─────────────────────────────────────────────────────────
  void _updateTrackBearing(Position pos) {
    _track.update(pos.latitude, pos.longitude);
  }

  // ── Actions ───────────────────────────────────────────────────────────────
  // MOB is instant: dropped at once from the last fix, never waiting for GPS.
  // If that fix is stale (> DisplayTuning.mobStaleFixS) a fresh fix is
  // requested and moves the point when it arrives ([_refineMob]); the card
  // shows the position's age until then (§5.4).
  void _addWaypoint() {
    final pos = _position;
    if (pos == null) return;
    HapticFeedback.heavyImpact();
    final w = WaypointService.instance.addEmergency(pos.latitude, pos.longitude);
    final stale = _mobFix.onDrop(w.id, pos.latitude, pos.longitude, _lastGpsFix, DateTime.now());
    setState(() {});
    if (stale) _requestImmediateGpsFix();
  }

  // A fix received at [at]: moves a MOB dropped from a stale fix to it (unless
  // the user moved / cleared the MOB meanwhile).
  void _refineMob(Position pos, DateTime at) {
    if (!_mobFix.refining) return;
    final mob = WaypointService.instance.emergency;
    final moved = _mobFix.onFix(pos.latitude, pos.longitude, at,
        mob == null ? null : (id: mob.id, lat: mob.lat, lon: mob.lon));
    if (moved != null && mob != null) {
      WaypointService.instance.updateCoords(mob.id, moved.lat, moved.lon);
    }
    _refreshVisible();
  }

  void _clearEmergency() {
    WaypointService.instance.clearEmergency();
    _mobFix.clear();
    if (mounted) setState(() {});
  }

  void _toggleHeadingArrowMode() {
    final next = _headingArrowMode == HeadingArrowMode.arrow
        ? HeadingArrowMode.windRose
        : HeadingArrowMode.arrow;
    setState(() => _headingArrowMode = next);
    saveHeadingArrowMode(next);
    HapticFeedback.lightImpact();
    _showSnack(next == HeadingArrowMode.windRose
        ? 'Wind rose — rotating compass, dots show POI directions'
        : 'Arrow mode — bearing arrows with direction dots');
  }

  void _toggleHeadingSourceMode() {
    final next = _headingSourceMode == HeadingSourceMode.magOnly
        ? HeadingSourceMode.auto
        : HeadingSourceMode.magOnly;
    setState(() => _headingSourceMode = next);
    saveHeadingSourceMode(next);
    HapticFeedback.lightImpact();
    _showSnack(next == HeadingSourceMode.auto
        ? 'AUTO — GPS when fast · TRK when moving · MAG fallback'
        : 'MAG primary — TRK / GPS secondary');
  }

  // Which waypoint card the hold gesture is currently targeting.
  WptHoldTarget? _holdTarget;

  void _startClear([WptHoldTarget target = WptHoldTarget.emergency]) {
    final hasItem = target == WptHoldTarget.emergency
        ? WaypointService.instance.emergency != null
        : WaypointService.instance.active != null;
    if (!hasItem) return;
    _holdTarget = target;
    _holding = true;
    _holdWatch..reset()..start();
    if (!_holdTicker.isActive) _holdTicker.start();
  }

  void _cancelClear() {
    _holding = false;
    _holdWatch..stop()..reset();
    if (_clearProgress > 0 && !_holdTicker.isActive) _holdTicker.start();
  }

  void _onHoldTick(Duration _) {
    if (_holding) {
      final elapsed = _holdWatch.elapsedMilliseconds;
      final p = (elapsed / _holdToClearMs).clamp(0.0, 1.0);
      if (p != _clearProgress) setState(() => _clearProgress = p);
      if (elapsed >= _holdToClearMs) _finishClear();
    } else {
      final next = (_clearProgress - _rewindPerFrame).clamp(0.0, 1.0);
      setState(() => _clearProgress = next);
      if (next <= 0.0) _holdTicker.stop();
    }
  }

  void _finishClear() {
    _holding = false;
    _holdWatch..stop()..reset();
    _holdTicker.stop();
    setState(() => _clearProgress = 0.0);
    HapticFeedback.heavyImpact();
    if (_holdTarget == WptHoldTarget.nav) {
      WaypointService.instance.deactivate();
      if (mounted) setState(() {});
    } else {
      _clearEmergency();
    }
    _holdTarget = null;
  }

  // ── GPS-on-lock toggle ────────────────────────────────────────────────────
  void _toggleGpsLock() {
    HapticFeedback.lightImpact();
    if (!_gpsOnLock) {
      _enableLiveModeWithPermission();
    } else {
      setState(() => _gpsOnLock = false);
      GetStorage().write('gps_on_lock', false);
      _showSettingSnack('GPS on screen lock: OFF\nGPS pauses when screen is off — saves battery');
    }
  }

  Future<void> _enableLiveModeWithPermission() async {
    var perm = await Geolocator.checkPermission();
    if (perm != LocationPermission.always) {
      perm = await Geolocator.requestPermission();
    }
    if (!mounted) return;
    if (perm == LocationPermission.always) {
      setState(() => _gpsOnLock = true);
      GetStorage().write('gps_on_lock', true);
      _showSettingSnack('GPS on screen lock: ON\nGPS keeps tracking when screen is off');
    } else {
      // Permission denied: stay off and tell the user what to do.
      _showSettingSnack(
        'Background location required.\nGrant "Allow all the time" in app Settings to enable GPS on lock screen.',
      );
    }
  }

  void _showSettingSnack(String message) {
    final bg = _pal.snackBg;
    final fg = _pal.textSecondary;
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message, style: TextStyle(color: fg, fontSize: 13, height: 1.5)),
      backgroundColor: bg,
      duration: const Duration(milliseconds: 2500),
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ));
  }

  String _locStr(double lat, double lon) =>
      _locatorType == LocatorType.maidenhead ? maidenhead(lat, lon) : mgrs(lat, lon);

  void _toggleCoordFormat() {
    final next = CoordFormat.values[(_coordFormat.index + 1) % CoordFormat.values.length];
    final pos = _position;
    setState(() {
      _coordFormat = next;
      if (pos != null) {
        _cachedLatStr = formatLatF(pos.latitude, next);
        _cachedLonStr = formatLonF(pos.longitude, next);
      }
    });
    saveCoordFormat(next);
    HapticFeedback.lightImpact();
  }

  void _toggleLocatorType() {
    final next = _locatorType == LocatorType.maidenhead
        ? LocatorType.mgrs
        : LocatorType.maidenhead;
    final pos = _position;
    setState(() {
      _locatorType = next;
      if (pos != null) _cachedLocStr = _locStr(pos.latitude, pos.longitude);
    });
    saveLocatorType(next);
    HapticFeedback.lightImpact();
  }

  void _toggleTimeZone() {
    setState(() => _timeUtc = !_timeUtc);
    saveTimeUtc(_timeUtc);
    HapticFeedback.lightImpact();
  }

  void _syncPocketLock() {
    _screenChannel
        .invokeMethod('setPocketLock', {'enabled': _pocketLockEnabled})
        .catchError((_) {});
  }

  void _togglePocketLock() {
    final next = !_pocketLockEnabled;
    setState(() => _pocketLockEnabled = next);
    GetStorage().write('pocket_lock', next);
    _syncPocketLock();
    HapticFeedback.lightImpact();
    _showSnack(next
        ? 'Pocket lock ON — screen dims after 5 s in pocket'
        : 'Pocket lock OFF');
  }

  Future<void> _checkPocketLockOnResume() async {
    // Sync persisted state back to Android in case it was reset by a crash.
    _syncPocketLock();
  }

  void _showSnack(String msg, {Duration duration = const Duration(milliseconds: 2000)}) {
    final bg = _pal.snackBg;
    final fg = _pal.textSecondary;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg, style: TextStyle(color: fg, fontSize: 13), maxLines: 2),
      backgroundColor: bg,
      duration: duration,
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    ));
  }

  void _cycleSpeedUnit() {
    final next =
        SpeedUnit.values[(_speedUnit.index + 1) % SpeedUnit.values.length];
    setState(() => _speedUnit = next);
    saveSpeedUnit(next);
    HapticFeedback.lightImpact();
    _showSnack(speedUnitLabel(next), duration: const Duration(milliseconds: 900));
  }

  // Long-press on the POI section: next enabled category with data.
  void _cyclePoi() {
    final next = PoiService.instance.cycle();
    HapticFeedback.selectionClick();
    if (next == null) {
      _showSnack('No other POI categories enabled (Waypoints > menu > Settings)');
      return;
    }
    _showSnack(next.label, duration: const Duration(milliseconds: 900));
    _recomputePoi();
  }

  // Long-press on the second POI row: its next category (rows independent).
  void _cycleSecondPoi() {
    final next = PoiService.instance.cycleSecond();
    HapticFeedback.selectionClick();
    if (next == null) {
      _showSnack('No other POI categories enabled (Waypoints > menu > Settings)');
      return;
    }
    _showSnack('2nd row: ${next.label}', duration: const Duration(milliseconds: 900));
    _recomputePoi();
  }

  // The "Private playgrounds" toggle (Settings, map, Nearby), the rating
  // filter (All / Default / Favourites) or a rating changed: the dashboard's
  // nearest POI may change with it.
  void _onActivationChange() {
    final act = ActivationService.instance;
    final show = act.showRestricted, mode = act.ratingFilter, rev = act.favouritesRevision;
    final restrictedChanged = show != _showRestricted;
    final ratingChanged = mode != _ratingFilter || (rev != _ratingsRev && mode != PoiRatingFilter.all);
    _showRestricted = show;
    _ratingFilter = mode;
    _ratingsRev = rev;
    if (ratingChanged ||
        (restrictedChanged && PoiService.instance.dashboardCategories.contains(PoiCategory.playground))) {
      _recomputePoi();
    }
  }

  // Re-query the nearest POI (category changed, or a reference table finished
  // loading / was updated).
  void _recomputePoi() {
    _lastCityCalcPos = null;
    _fallbackCategory.invalidate(); // enabled categories / data may have changed
    final pos = _position;
    if (pos == null || !mounted) return;
    final poi = PoiService.instance.nearest(pos.latitude, pos.longitude);
    final poi2 = PoiService.instance.nearestSecond(pos.latitude, pos.longitude);
    refresh(() { _nearestPoi = poi; _secondPoi = poi2; }); // tables load / unload under the map too
    InZoneService.instance.setCurrent(poi);
  }

  // ── In activation zone (S24) ──────────────────────────────────────────────
  // A shown status changed (not per fix): rebuild once.
  void _onInZoneChanged() => refresh();

  void _onDrivingPrefChanged() => refresh();

  bool get _drivingLayout => _drivingDetector.shown(DrivingLayoutSetting.pref.value);
  bool _quietCoords(bool driving) =>
      driving && DrivingSecondarySetting.pref.value == DrivingSecondary.subdued;

  // Entry alert (setting "Activation-zone alert", default off — the service
  // calls this only when it is on): dashboard in front only, no notification.
  void _onZoneEntered(InZoneEntry e) {
    if (!mounted || !_screenOn || covered) return;
    HapticFeedback.lightImpact();
    final edge = e.status == InZoneStatus.edge ? ' (near the edge)' : '';
    _showSnack('In activation zone: ${e.code}$edge', duration: InZoneTuning.alertDuration);
  }

  void _showPinnedZone(InZoneEntry e) {
    final pos = _position;
    _showPoiDetails(pos == null ? e.hit : e.hitFrom(pos.latitude, pos.longitude));
  }

  void _copyToClipboard(String text) {
    Clipboard.setData(ClipboardData(text: text));
    HapticFeedback.lightImpact();
    _showSnack(text, duration: const Duration(milliseconds: 1200));
  }

  // ── Pending GPX from ACTION_VIEW intent ──────────────────────────────────
  // Called on cold start (initState) and on resume so files opened from
  // file managers or email attachments are imported automatically.
  static const _gpxChannel = MethodChannel('qth_helper/file_picker');

  Future<void> _checkPendingGpx() async {
    if (!mounted) return;
    final String? content;
    try {
      content = await _gpxChannel.invokeMethod<String>('getPendingGpx');
    } catch (_) { return; }
    if (content == null || !mounted) return;

    List<GpxWaypoint> parsed;
    try {
      parsed = GpxUtils.parse(content);
    } catch (_) {
      _showSnack('Received file is not valid GPX.');
      return;
    }
    if (parsed.isEmpty) {
      _showSnack('GPX file contained no waypoints (track points are not imported).');
      return;
    }
    final r = WaypointService.instance.importWaypoints(parsed);
    if (mounted) setState(() {});
    // Show undo action so the user can reverse an accidental open-with import.
    if (r.added > 0 && mounted) {
      final bg  = _pal.snackBg;
      final fg  = _pal.textSecondary;
      final act = _pal.pick(kDFg0, kN0);
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(
          content: Text(_gpxImportSummary(r, parsed.length),
              style: TextStyle(color: fg, fontSize: 13), maxLines: 3),
          backgroundColor: bg,
          duration: const Duration(seconds: 8),
          action: SnackBarAction(
            label: 'UNDO',
            textColor: act,
            onPressed: () {
              if (!mounted) return;
              WaypointService.instance.undoLastImport();
              setState(() {});
            },
          ),
          behavior: SnackBarBehavior.floating,
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        ));
    } else {
      _showSnack(_gpxImportSummary(r, parsed.length));
    }
  }

  static const _anchorAlarmChannel = MethodChannel('qth_helper/anchor_alarm');

  // ── Floating overlay data push ────────────────────────────────────────────
  // Builds one frame for the native compass overlay (compass + all POI dots +
  // one coloured text line per active item).  No-op unless the overlay is shown
  // and the screen is on; only a changed frame crosses the channel ([heartbeat]:
  // the 1 Hz tick, which pings the native watchdog when nothing changed).
  /// Line glyph code the native overlay draws as an anchor (OverlayView.ANCHOR;
  /// clear of the [MarkerShape] codes).
  static const _overlayAnchorGlyph = 10;

  void _pushOverlay({bool heartbeat = false}) {
    if (!OverlayController.instance.isShown || !_interactive) return;
    final windRose  = _headingArrowMode == HeadingArrowMode.windRose;
    final secondary = _headingSourceMode == HeadingSourceMode.auto
        ? _compassHeading
        : (_track.bearing ?? _lastValidGpsHeading);

    // POI dots — exactly the main bearing ring (city / nav waypoint / MOB).
    final pos = _position;
    final markers = pos != null ? _bearingMarkers(pos) : const [];
    final mB = <double>[]; final mC = <int>[]; final mS = <double>[]; final mShape = <int>[];
    for (final m in markers) {
      // To 0.5° (the redraw gate): GPS jitter of a still boat must not send
      // a new frame and redraw on every fix for a sub-pixel move.
      mB.add((m.bearingDeg * 2).round() / 2);
      mC.add(m.color.toARGB32());
      mS.add(m.sizeScale);
      mShape.add(m.shape.index);
    }

    // One coloured text line per active item, each in its dashboard palette colour.
    // The label (name) is croppable; the value (heading + distance) is drawn
    // flush-right by the native view so it is never pushed off when names are long.
    final lineLabels = <String>[];
    final lineValues = <String>[];
    final lineColors = <int>[];
    final lineShapes = <int>[];
    // [glyph]: what leads the line — its ring marker's shape
    // ([MarkerShape.index]) or [_overlayAnchorGlyph]; -1: nothing.
    void addLine(String label, String value, Color c, [int glyph = -1]) {
      lineLabels.add(label);
      lineValues.add(value);
      lineColors.add(c.toARGB32());
      lineShapes.add(glyph);
    }
    int g(MarkerKind k) => k.shape.index;
    String bd(double b, double distKm) =>
        '${b.round()}°  ${formatDistanceUnit(distKm, _speedUnit)}';

    if (pos != null) {
      final poi = _nearestPoi;
      if (poi != null) addLine(poi.label, bd(poi.bearingDeg, poi.distKm), _poiColor, g(MarkerKind.poi));
      final poi2 = _secondPoi;
      if (poi2 != null) addLine(poi2.label, bd(poi2.bearingDeg, poi2.distKm), _poi2Color, g(MarkerKind.poi2));

      final nav = WaypointService.instance.active;
      if (nav != null) {
        final b = bearing(pos.latitude, pos.longitude, nav.lat, nav.lon);
        final dk = haversineKm(pos.latitude, pos.longitude, nav.lat, nav.lon);
        addLine(nav.name, bd(b, dk), _pal.nav, g(MarkerKind.nav));
      }
      final mob = WaypointService.instance.emergency;
      if (mob != null) {
        final b = bearing(pos.latitude, pos.longitude, mob.lat, mob.lon);
        final dk = haversineKm(pos.latitude, pos.longitude, mob.lat, mob.lon);
        addLine('MOB', bd(b, dk), _pal.emergency, g(MarkerKind.mob));
      }
    }

    if (AnchorService.instance.isActive) {
      final a = AnchorService.instance;
      // No "⚓" character: Android draws it as a colour emoji, ignoring the
      // (night-red) text colour — the overlay draws an anchor glyph instead.
      final status = a.isMuted && a.level == AnchorAlarmLevel.idle
          ? 'Anchor MUTED'
          : switch (a.level) {
              AnchorAlarmLevel.alarm   => 'Anchor ALARM',
              AnchorAlarmLevel.warning => 'Anchor WARN',
              AnchorAlarmLevel.idle    => 'Anchor OK',
            };
      final detail = a.gpsLost
          ? 'GPS lost ${a.gpsLossSeconds}s'
          : '${(a.distanceM ?? 0).round()}/${a.radiusM.round()} m';
      // Muted with a cause still active must not look safe.
      addLine(status, detail, a.isMuted ? _pal.emergency : _anchorLevelColor(a.level), _overlayAnchorGlyph);
    }

    OverlayController.instance.update(OverlayFrame(
      heading: _heading,
      headingValid: _intendedSourceHasData,
      windRose: windRose,
      gpsStale: pos != null && _gpsStaleSeconds > DisplayTuning.overlayStaleFixS,
      secondaryBearing: secondary,
      primaryColor: _headingColor,          // GPS/TRK/MAG colour, as on the dashboard
      secondaryColor: _secondaryHeadingColor,
      northColor: _pal.dialNorth,            // the dashboard dial's colours
      ringColor: _pal.dialRing,
      // Translucent (user request 2026-12-26); at night nearly opaque so the
      // app behind barely tints the pure-red colours. The ring's letter gaps
      // are real gaps (OverlayView), so they match the pill at any opacity.
      bgColor: _pal.tileBg.withValues(alpha: _pal.day ? DisplayTuning.overlayBgAlphaDay : DisplayTuning.overlayBgAlphaNight),
      textColor: _pal.textPrimary,
      lineLabels: lineLabels,
      lineValues: lineValues,
      lineColors: lineColors,
      lineShapes: lineShapes,
      markerBearings: mB,
      markerColors: mC,
      markerScales: mS,
      markerShapes: mShape,
    ), heartbeat: heartbeat);
  }

  // The alarm overlay itself is app-wide (AnchorAlarmHost); the dashboard only
  // redraws its anchor card.
  void _onAnchorStateChanged() {
    if (!mounted) return;
    setState(() {});
  }

  /// Drop, re-drop or change the radius. [lat]/[lon] are the anchor position
  /// (the live fix for a drop / re-drop; the existing anchor for a radius change).
  void _dropAnchor(double lat, double lon, double radiusM, double warnFrac) {
    final svc = AnchorService.instance;
    final wasActive = svc.isActive;
    final samePlace = wasActive && svc.anchorLat == lat && svc.anchorLon == lon;
    // AnchorService keeps the pre-anchor GPS-on-lock from the FIRST drop only.
    final prevGpsOnLock = _gpsOnLock;
    if (!_gpsOnLock) {
      // Background location ("Allow all the time") is asked for, with an
      // explanation, by _ensureAnchorPermissions below — one request at a time.
      _gpsOnLock = true;
      GetStorage().write('gps_on_lock', true);
    }
    AnchorService.instance.dropAnchor(
      lat: lat, lon: lon, radiusM: radiusM, warningFraction: warnFrac,
      prevGpsOnLock: prevGpsOnLock,
    );
    // Start background service — survives app kill. A refusal shows on the card.
    AnchorService.instance.startWatch().then((ok) {
      if (!ok && mounted) {
        _showSettingSnack('Anchor watch NOT running — Android refused to start it.');
      }
    });
    // Restart GPS stream with distanceFilter = 0 + intervalDuration = 3 s.
    if (_gpsOnLock) _sensors.startBackgroundGps(); else _sensors.startForegroundGps();
    setState(() {});
    final limits = 'radius ${radiusM.round()} m · warning at ${(radiusM * warnFrac).round()} m.';
    _showSettingSnack(samePlace
        ? 'Anchor radius changed · $limits'
        : wasActive
            ? 'Anchor re-dropped here · $limits'
            : 'Anchor dropped · $limits\n'
                'GPS-on-lock ${prevGpsOnLock ? 'was already' : 'has been'} enabled.');
    if (!wasActive) _ensureAnchorPermissions();
  }

  /// First drop: notifications, then background location — one prompt at a time.
  Future<void> _ensureAnchorPermissions() async {
    await _ensureAnchorNotifications();
    if (!mounted) return;
    await _ensureAnchorBackgroundLocation();
  }

  /// Android 14+ refuses to (re)start a location foreground service from the
  /// background — after a reboot (BOOT_COMPLETED is NOT an exemption for
  /// while-in-use location) or a sticky restart — unless the app has
  /// ACCESS_BACKGROUND_LOCATION. Explain, ask, and degrade gracefully: the watch
  /// keeps running now either way; without it a restart may fail, and the user
  /// then gets an "Anchor watch NOT running" notification.
  Future<void> _ensureAnchorBackgroundLocation() async {
    LocationPermission perm;
    try {
      perm = await Geolocator.checkPermission();
    } catch (_) {
      return;
    }
    if (perm == LocationPermission.always || !mounted) return;
    final ok = await _anchorPermissionDialog(
      title: 'Allow location "all the time"',
      body: 'The anchor watch runs in the background. If Android has to restart it — '
          'after a reboot, or after stopping it to save memory — it only allows '
          'that with location access set to "Allow all the time".\n\n'
          'Without it the watch keeps running now, but may not come back by itself; '
          'you would then get an "Anchor watch NOT running" notification.',
      action: 'Allow',
    );
    if (!ok || !mounted) {
      if (mounted) {
        _showSettingSnack('Location "all the time" not allowed — the anchor watch may '
            'not restart by itself after a reboot.');
      }
      return;
    }
    try {
      perm = await Geolocator.requestPermission();
    } catch (_) {}
    if (!mounted) return;
    if (perm != LocationPermission.always) {
      _showSettingSnack('Location "all the time" not allowed — the anchor watch may '
          'not restart by itself after a reboot.');
    }
  }

  /// At the first drop: the alarm must be able to reach the user from the
  /// background — notifications (Android 13+ runtime permission) and, on
  /// Android 14+, full-screen intents. Explains why before asking; the anchor
  /// keeps working either way (the card then warns that notifications are off).
  Future<void> _ensureAnchorNotifications() async {
    final svc = AnchorService.instance;
    var st = await svc.checkNotifications();
    if (st == null || !mounted) return;
    if (st['notifications'] != true) {
      final canRequest = st['canRequest'] == true;
      final ok = await _anchorPermissionDialog(
        title: 'Allow alarm notifications',
        body: 'When the app is in the background or the screen is locked, the anchor '
            'alarm reaches you through a notification that opens the alarm screen.\n\n'
            'Without it the siren still sounds, but nothing appears on the screen: '
            'an alarm can then only be silenced by opening QTH Dashboard.',
        action: canRequest ? 'Allow' : 'Open settings',
      );
      if (!mounted) return;
      if (ok) {
        if (canRequest) {
          st = await svc.requestNotifications() ?? st;
        } else {
          await svc.openNotificationSettings();
        }
      }
      if (!mounted) return;
      // Still off (declined / settings): Android does not let the background
      // watch bring the app up by itself without notifications, so say plainly
      // what that means — the card keeps saying it too.
      if (st['notifications'] != true && !(ok && !canRequest)) { // not while in Settings
        _showSettingSnack('Alarm notifications are off — an anchor alarm can only be '
            'silenced by opening QTH Dashboard.');
      }
    }
    if (st['fullScreen'] == false) {
      final ok = await _anchorPermissionDialog(
        title: 'Allow the full-screen alarm',
        body: 'Android has full-screen alerts turned off for this app, so a locked '
            'phone will show only a notification instead of the alarm screen.\n\n'
            'In the next screen, switch on "Allow full screen intents" '
            '(Settings › Apps › QTH Dashboard › Full screen intents).',
        action: 'Open settings',
      );
      if (ok) await svc.openFullScreenSettings();
    }
  }

  Future<bool> _anchorPermissionDialog(
      {required String title, required String body, required String action}) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        scrollable: true,
        backgroundColor: _pal.sheetBg,
        title: Text(title, style: TextStyle(color: _pal.textPrimary)),
        content: Text(body, style: TextStyle(color: _pal.textSecondary, height: 1.4)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Not now')),
          TextButton(onPressed: () => Navigator.pop(c, true), child: Text(action)),
        ],
      ),
    );
    return r ?? false;
  }

  void _liftFromAlarm() {
    if (mounted) _liftAnchor(fromAlarm: true);
  }

  void _liftAnchor({bool fromAlarm = false}) {
    final prev = AnchorService.instance.prevGpsOnLock;
    AnchorService.instance.liftAnchor();
    // Disarm in-process + stop the background service.
    AnchorService.instance.stopWatch();
    if (!prev && _gpsOnLock) {
      setState(() => _gpsOnLock = false);
      GetStorage().write('gps_on_lock', false);
    }
    // Restore normal (foreground) stream settings — see GpsTuning.profile.
    _sensors.startForegroundGps();
    setState(() {});
    _showSettingSnack(fromAlarm
        ? 'Alarm acknowledged — anchor lifted. Drop it again to re-arm.'
        : 'Anchor lifted. GPS-on-lock ${prev ? 'stays on' : 'turned off'}.');
  }

  // ── Anchor card colours ───────────────────────────────────────────────────
  // Status colour lives on AnchorCard (also used by the floating-overlay line).
  Color _anchorLevelColor(AnchorAlarmLevel lvl) => AnchorCard.levelColor(_pal, lvl);

  static String _gpxImportSummary(
      ({int added, int skipped, int renamed}) r, int total) {
    final parts = <String>[];
    if (r.added   > 0) parts.add('${r.added} added');
    if (r.renamed > 0) parts.add('${r.renamed} renamed');
    if (r.skipped > 0) parts.add('${r.skipped} already existed');
    if (parts.isEmpty) return 'GPX: all waypoints already existed.';
    return 'GPX import: ${parts.join(', ')}.';
  }

  Future<void> _openWaypoints() async {
    _cancelClear(); // reset any in-progress hold
    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => WaypointsScreen(
          currentPosition: _position,
          speedUnit: _speedUnit,
          coordFormat: _coordFormat,
          locatorType: _locatorType,
          timeUtc: _timeUtc,
          dayMode: _dayMode,
          onAnchorDrop: (lat, lon, r, wf) => _dropAnchor(lat, lon, r, wf),
          onAnchorLift: _liftAnchor,
        ),
      ),
    );
    if (changed == true && mounted) setState(() {});
  }

  // ── Build ─────────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    if (_block != _GpsBlock.none && _position == null) return _buildBlocked(_block);
    if (_position == null) return _buildWaiting();
    return _buildMain();
  }

  // Waiting / blocked states keep the top icons (waypoints → map, settings…;
  // day / night; diagnostics): the app is usable without a fix.
  Widget _statusScaffold(Widget body) => Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Stack(children: [
            Positioned.fill(child: body),
            ..._topIcons(),
          ]),
        ),
      );

  Widget _buildWaiting() => _statusScaffold(Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          // Show compass heading while GPS is still acquiring.
          if (_compassReceived) ...[
            ValueListenableBuilder<double>(
              valueListenable: _compassNotifier,
              builder: (_, h, __) => Column(mainAxisSize: MainAxisSize.min, children: [
                SizedBox(
                  width: 80,
                  height: 80,
                  child: ArrowWidget(bearingDeg: h, color: _pal.pick(kDFg0, kN2), size: 80),
                ),
                const SizedBox(height: 6),
                Text('${h.round()}°',
                    style: TextStyle(
                        fontSize: 52,
                        fontWeight: FontWeight.w900,
                        color: _pal.pick(kDFg0, kN2),
                        height: 1.0)),
              ]),
            ),
            Text('MAG',
                style: TextStyle(
                    color: _pal.textDim,
                    fontSize: 12, letterSpacing: 2.5)),
            const SizedBox(height: 32),
          ],
          CircularProgressIndicator(color: _pal.textFaint),
          const SizedBox(height: 20),
          Text('Acquiring GPS…',
              style: TextStyle(color: _pal.textDim, fontSize: 18)),
        ]),
      ));

  // No permission / location off: say why and offer the way out.
  Widget _buildBlocked(_GpsBlock block) {
    final (title, detail) = switch (block) {
      _GpsBlock.servicesOff => ('Location is off', 'Turn on location to see your position.'),
      _GpsBlock.permissionForever =>
        ('Location permission is off', 'Allow location for this app in the app settings.'),
      _ => ('Location permission required', 'The dashboard needs your position.'),
    };
    final btnStyle = OutlinedButton.styleFrom(
      foregroundColor: _pal.textPrimary,
      side: BorderSide(color: _pal.textDim),
      minimumSize: const Size(0, 48),
    );
    final primary = switch (block) {
      _GpsBlock.servicesOff => OutlinedButton.icon(
          key: const ValueKey('gpsTurnOn'),
          style: btnStyle,
          onPressed: () => Geolocator.openLocationSettings().catchError((_) => false),
          icon: const Icon(Icons.location_on_outlined),
          label: const Text('Turn on'),
        ),
      _ => OutlinedButton.icon(
          key: const ValueKey('gpsOpenSettings'),
          style: btnStyle,
          onPressed: () => Geolocator.openAppSettings().catchError((_) => false),
          icon: const Icon(Icons.settings_outlined),
          label: const Text('Open app settings'),
        ),
    };
    return _statusScaffold(Center(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(32, 56, 32, 32),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(block == _GpsBlock.servicesOff ? Icons.location_off_outlined : Icons.lock_outline,
              size: 48, color: _pal.textDim),
          const SizedBox(height: 16),
          Text(title,
              key: const ValueKey('gpsBlockTitle'),
              textAlign: TextAlign.center,
              style: TextStyle(color: _pal.textPrimary, fontSize: 20, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Text(detail,
              textAlign: TextAlign.center,
              style: TextStyle(color: _pal.textTertiary, fontSize: 16)),
          const SizedBox(height: 24),
          Wrap(alignment: WrapAlignment.center, spacing: 12, runSpacing: 12, children: [
            primary,
            OutlinedButton.icon(
              key: const ValueKey('gpsRetry'),
              style: btnStyle,
              onPressed: () => _init(request: true),
              icon: const Icon(Icons.refresh),
              label: const Text('Retry'),
            ),
          ]),
        ]),
      ),
    ));
  }

  // Top-row icons: diagnostics (hold), day / night (hold) and the Menu (tap:
  // waypoints, Map / Nearby / Bandplan). A tap on a hold-only icon says so
  // instead of doing nothing.
  List<Widget> _topIcons() => [
        // Menu — 48 × 48 hit area, icon visually at the top-right corner; the
        // brightest of the three (the one meant to be tapped), pure red at night.
        Positioned(
          top: 0,
          right: 0,
          child: Semantics(
            button: true,
            label: 'Menu',
            child: GestureDetector(
              key: const ValueKey('topWaypoints'),
              onTap: _openWaypoints,
              behavior: HitTestBehavior.opaque,
              child: SizedBox(
                width: 48,
                height: 48,
                child: Align(
                  alignment: Alignment.topRight,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 5, right: 5),
                    child: Icon(Icons.menu, size: 26, color: _pal.pick(kDFg1, kN1)),
                  ),
                ),
              ),
            ),
          ),
        ),
        // Debug screen — hold to open; deliberate action required.
        // GestureDetector instead of IconButton: IconButton's Tooltip
        // widget intercepts long-press to show tooltip text, so the
        // onLongPress callback never fires when a tooltip is set.
        // HitTestBehavior.opaque: transparent padding area responds to touches.
        // 48 px minimum touch target matches Material spec and IconButton default.
        Positioned(
          top: 0,
          left: 0,
          child: GestureDetector(
            key: const ValueKey('topDebug'),
            onTap: () => _showSnack('Hold to open diagnostics', duration: const Duration(milliseconds: 1500)),
            onLongPress: _openDebug,
            behavior: HitTestBehavior.opaque,
            child: SizedBox(
              width: 48,
              height: 48,
              child: Align(
                alignment: Alignment.topLeft,
                child: Padding(
                  padding: const EdgeInsets.only(top: 6, left: 6),
                  child: Icon(Icons.bug_report_outlined, size: 22, color: _pal.focus),
                ),
              ),
            ),
          ),
        ),
        // Day / Night toggle — hold required (accidental switch during night
        // sailing would be dangerous).  Placed immediately left of waypoints.
        Positioned(
          top: 0,
          right: 48,
          child: GestureDetector(
            key: const ValueKey('topDayNight'),
            onTap: () => _showSnack(_dayMode ? 'Hold to switch to night mode' : 'Hold to switch to day mode',
                duration: const Duration(milliseconds: 1500)),
            onLongPress: _toggleDayMode,
            behavior: HitTestBehavior.opaque,
            child: SizedBox(
              width: 48,
              height: 48,
              child: Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: const EdgeInsets.only(top: 6, right: 6),
                  child: Icon(
                    _dayMode ? Icons.nightlight_round : Icons.wb_sunny_outlined,
                    size: 22,
                    color: _pal.pick(kDFg3, kN2),
                  ),
                ),
              ),
            ),
          ),
        ),
      ];

  Widget _buildMain() {
    final pos = _position!;
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          children: [
            isLandscape ? _buildLandscape(pos) : DesignHeightFit(child: _buildPortrait(pos)),
            ..._topIcons(),
          ],
        ),
      ),
    );
  }

  // ── Adaptive middle ────────────────────────────────────────────────────────
  // The city / nav / anchor block between the fixed heading+coords and MOB:
  // [AdaptiveMiddle] (Expanded → LayoutBuilder → FittedBox(scaleDown)) always
  // fits the leftover height — shrinking uniformly, never scrolling. Any
  // widget placed there participates in shrink-to-fit.

  Widget _buildPortrait(Position pos) {
    final anchoring = AnchorService.instance.isActive;
    final nav = WaypointService.instance.active;
    final vm = _buildVm(pos);
    final driving = _drivingLayout;
    _headingNotifier.value = vm.heading; // a descendant listener: allowed during build
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
      // ── Layout contract (see CONSTITUTION §3) ───────────────────────────
      //   FIXED top    : heading + coordinates — always full size, always visible.
      //   ADAPTIVE mid : city + nav + anchor — shrinks uniformly to the leftover
      //                  space (FittedBox scaleDown). Never scrolls, never overlaps.
      //   FIXED bottom : MOB — always full size, always reachable.
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          HeadingSection(vm: vm, actions: _actions, landscape: false, driving: driving),
          _divider(),
          CoordsSection(vm: vm, actions: _actions, landscape: false, quiet: _quietCoords(driving)),
          _divider(),
          AdaptiveMiddle(
            plain: () => [
              if (_nearestPoi != null)
                _poiSection(vm, anchoring ? CityVariant.compact : CityVariant.portrait, emphasis: driving),
              if (_secondPoi != null) ...[
                if (!anchoring) const SizedBox(height: 6),
                _secondPoiSection(vm, anchoring ? CityVariant.compact : CityVariant.second, driving ? 1.15 : 1),
              ],
              if (anchoring) ...[
                NavWaypointCompact(vm: vm, actions: _actions),
                const SizedBox(height: 4),
                _anchorCard(portrait: true),
              ] else if (nav != null) ...[
                const SizedBox(height: 8),
                NavWaypointCard(vm: vm, actions: _actions, landscape: false, emphasis: driving),
              ],
            ],
          ),
          const SizedBox(height: 8),
          MobSection(vm: vm, actions: _actions, portrait: true),
        ],
      ),
    );
  }




  // ── Landscape layout ─────────────────────────────────────────────────────
  //
  // Left column  (fixed 252 dp): heading (arrow + degrees + speed + source)
  //                              + compact divider
  //                              + coordinates (lat / lon / locator / alt / time)
  //
  // Right column (Expanded):     city section
  //                              + compact divider
  //                              + active waypoint card / MOB button
  //
  // This split gives each section enough vertical room without stacking
  // everything into a single column that overflows on short landscape screens.
  // Font sizes are stepped down ~15 % from portrait — legible without
  // constantly shrinking with each new feature.
  Widget _buildLandscape(Position pos) {
    final vm = _buildVm(pos);
    final driving = _drivingLayout;
    _headingNotifier.value = vm.heading; // a descendant listener: allowed during build
    final anchoring = AnchorService.instance.isActive;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      // CrossAxisAlignment.stretch gives the right column the same height as the
      // Scaffold body so Spacer can pin the MOB section to the bottom.
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // ── Left: navigation data (40 % of available width) ──────────
          // Flexible flex values scale proportionally on any screen size.
          Flexible(
            flex: 4,
            fit: FlexFit.tight,
            // Full size whenever it fits (every supported landscape screen);
            // shrinks uniformly instead of overflowing when the height is cut
            // — e.g. by the anchor WARNING banner, which insets the app.
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AdaptiveMiddle(
                  plain: () => [
                    HeadingSection(vm: vm, actions: _actions, landscape: true, driving: driving),
                    _dividerCompact(),
                    CoordsSection(vm: vm, actions: _actions, landscape: true, quiet: _quietCoords(driving)),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          // ── Right: city + nav (scrollable) / MOB pinned at bottom ────
          Flexible(
            flex: 6,
            fit: FlexFit.tight,
            child: Container(
              decoration: BoxDecoration(
                border: Border(left: BorderSide(color: _cDivider, width: 1)),
              ),
              padding: const EdgeInsets.only(left: 14),
              // Adaptive middle (shrinks to fit) + fixed-bottom MOB — same
              // no-scroll contract as portrait.
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AdaptiveMiddle(
                    plain: () => [
                      if (_nearestPoi != null) ...[
                        _poiSection(vm, anchoring
                            ? CityVariant.compact : CityVariant.landscape, emphasis: driving),
                        if (_secondPoi == null) _dividerCompact(),
                      ],
                      if (_secondPoi != null) ...[
                        if (!anchoring) const SizedBox(height: 4),
                        _secondPoiSection(vm, anchoring ? CityVariant.compact : CityVariant.second,
                            anchoring ? 1 : (driving ? 0.95 : 0.85)),
                        _dividerCompact(),
                      ],
                      if (!anchoring)
                        NavWaypointCard(vm: vm, actions: _actions, landscape: true, emphasis: driving),
                      if (anchoring) ...[
                        NavWaypointCompact(vm: vm, actions: _actions),
                        const SizedBox(height: 4),
                        _anchorCard(portrait: false),
                        const SizedBox(height: 4),
                      ],
                    ],
                  ),
                  MobSection(vm: vm, actions: _actions, portrait: false),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  // The anchor card's bearing arrow follows the live heading on its own.
  Widget _anchorCard({required bool portrait}) => ValueListenableBuilder<double>(
        valueListenable: _headingNotifier,
        builder: (_, h, __) => AnchorCard(dayMode: _dayMode, portrait: portrait, heading: h),
      );

  Color get _cDivider => _pal.divider;

  Widget _divider() => Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Divider(color: _cDivider, height: 1),
      );

  Widget _dividerCompact() => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Divider(color: _cDivider, height: 1),
      );

  // ── Bearing-ring markers ──────────────────────────────────────────────────
  // Returns the city and/or active-waypoint bearing as coloured dots that will
  // be drawn on the ring around the heading arrow, showing relative direction
  // ("is the POI ahead? to my right? behind me?") at a glance while driving.
  // City dot, navigation waypoint dot (amber, medium), MOB dot (red, largest).
  // sizeScale multiplies the base dot radius so urgency is also expressed by size.
  List<BearingMarker> _bearingMarkers(Position pos) {
    final result = <BearingMarker>[];

    // Nearest POI (city / port / ham reference)
    if (_nearestPoi != null) {
      result.add((bearingDeg: _nearestPoi!.bearingDeg, color: _poiColor, sizeScale: MarkerKind.poi.sizeScale, shape: MarkerKind.poi.shape));
    }
    // The second POI row: a square.
    if (_secondPoi case final p2?) {
      result.add((bearingDeg: p2.bearingDeg, color: _poi2Color, sizeScale: MarkerKind.poi2.sizeScale, shape: MarkerKind.poi2.shape));
    }

    // Navigation waypoint (non-emergency, selected from list)
    final navWp = WaypointService.instance.active;
    if (navWp != null) {
      // Day: deep orange-red — clearly distinct from city oranges/amber/lime.
    // Night: medium red (consistent with palette).
    final navColor = _pal.nav;
      result.add((
        bearingDeg: bearing(pos.latitude, pos.longitude, navWp.lat, navWp.lon),
        color: navColor,
        sizeScale: MarkerKind.nav.sizeScale,
        shape: MarkerKind.nav.shape,
      ));
    }

    // Emergency MOB
    final mob = WaypointService.instance.emergency;
    if (mob != null) {
      result.add((
        bearingDeg: bearing(pos.latitude, pos.longitude, mob.lat, mob.lon),
        color: _pal.emergency,
        sizeScale: MarkerKind.mob.sizeScale,
        shape: MarkerKind.mob.shape,
      ));
    }

    return result;
  }

  void _openDebug() {
    HapticFeedback.mediumImpact();
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => DebugScreen(
        position: _position,
        compassHeading: _compassHeading,
        track: _track,
        coordFormat: _coordFormat,
        locatorType: _locatorType,
        speedUnit: _speedUnit,
        timeUtc: _timeUtc,
        dayMode: _dayMode,
      ),
    ));
  }

  // ── POI section + details ───────────────────────────────────────────────────
  // Memoised on everything the section shows except the heading, which reaches
  // its bearing arrow through [_headingNotifier]: a compass tick rebuilds the
  // arrow, not the section (repaint containment, S24-D).
  Widget _poiSection(DashboardVm vm, CityVariant variant, {bool emphasis = false}) {
    final hit = _nearestPoi!;
    final inZone = InZoneService.instance.summary;
    return _poiMemo.get(
      [hit, variant, emphasis, vm.dayMode, vm.speedUnit, vm.poiColor, vm.poiSubColor, vm.position, inZone],
      () => RepaintBoundary(
        child: hit.isRef
            ? ReferenceSection(
                hit: hit, vm: vm, actions: _actions, variant: variant, emphasis: emphasis,
                inZone: inZone, onTapPinnedZone: _showPinnedZone, headingListenable: _headingNotifier)
            : CitySection(
                hit: hit, vm: vm, actions: _actions, variant: variant, emphasis: emphasis,
                inZone: inZone, onTapPinnedZone: _showPinnedZone, headingListenable: _headingNotifier),
      ),
    );
  }

  // The second POI row: [CityVariant.second] (two lines) sized by [scale], or
  // the one-line [CityVariant.compact] row while anchoring. Memoised on what
  // it shows — not the position (no rule chips here): it rebuilds when the
  // throttled nearest lookup gives a new hit; the arrow follows
  // [_headingNotifier] on its own.
  Widget _secondPoiSection(DashboardVm vm, CityVariant variant, double scale) {
    final hit = _secondPoi!;
    return _poi2Memo.get(
      [hit, variant, scale, vm.dayMode, vm.speedUnit, vm.poi2Color, vm.poi2SubColor],
      () => RepaintBoundary(
        key: const ValueKey('dashSecondPoi'),
        child: hit.isRef
            ? ReferenceSection(
                hit: hit, vm: vm, actions: _actions, variant: variant,
                secondary: true, compactScale: scale, headingListenable: _headingNotifier)
            : CitySection(
                hit: hit, vm: vm, actions: _actions, variant: variant,
                secondary: true, compactScale: scale, headingListenable: _headingNotifier),
      ),
    );
  }

  // The POI details sheet, with "Navigate here" (like the map's) and, for a
  // reference, the zone pin actions.
  Future<void> _showPoiDetails(PoiHit hit) async {
    HapticFeedback.lightImpact();
    final pins = PinnedZones.instance..ensureLoaded();
    final go = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetCtx) => Stack(
        alignment: Alignment.bottomCenter,
        children: [
          // The sheet ends with room for the floating button (bottomInset).
          hit.isRef
              ? RefDetailSheet(
                  hit: hit,
                  dayMode: _dayMode,
                  position: _position,
                  speedUnit: _speedUnit,
                  coordFormat: _coordFormat,
                  locatorType: _locatorType,
                  bottomInset: RefDetailSheet.floatingActionInset,
                  zoneActions: ZonePinActions(hit: hit, dayMode: _dayMode, pins: pins),
                )
              : CityDetailSheet(
                  nc: (city: hit.city!, distKm: hit.distKm, bearingDeg: hit.bearingDeg),
                  dayMode: _dayMode,
                  position: _position,
                  speedUnit: _speedUnit,
                  coordFormat: _coordFormat,
                  locatorType: _locatorType,
                  bottomInset: RefDetailSheet.floatingActionInset,
                ),
          Positioned(
            right: 16 + MediaQuery.paddingOf(sheetCtx).right,
            bottom: 16 + MediaQuery.paddingOf(sheetCtx).bottom, // above the system nav bar
            child: FilledButton.icon(
              key: const ValueKey('dashNavigateHere'),
              style: paletteActionStyle(_pal),
              onPressed: () => Navigator.pop(sheetCtx, true),
              icon: const Icon(Icons.navigation_outlined),
              label: const Text('Navigate here'),
            ),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;
    HapticFeedback.mediumImpact();
    WaypointService.instance.navigateTo(hit.label, hit.lat, hit.lon);
    setState(() {});
    _showSnack('Navigating to ${hit.label}', duration: const Duration(milliseconds: 1500));
  }
}
