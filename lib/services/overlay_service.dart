import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart' show MethodChannel, Color;
import 'package:get_storage/get_storage.dart';

import '../config/tuning.dart' show DisplayTuning;

/// Controls the native floating compass overlay (`OverlayService`/`OverlayView`).
///
/// The overlay is rendered natively (no second Flutter engine) for low battery
/// and memory cost.  Colours are pushed as ARGB ints so the app's single colour
/// palette remains the source of truth.
///
/// UX: the overlay is shown only while the app is in the BACKGROUND (the home
/// screen calls [show]/[hide] from its lifecycle handler) — there's no point
/// drawing a compass on top of the full dashboard.  [enabled] is the persisted
/// user intent; [isShown] is whether the window is currently up.
class OverlayController {
  OverlayController._();
  static final instance = OverlayController._();

  static const _ch = MethodChannel('qth_helper/overlay');
  static final _store = GetStorage();
  static const _kEnabled = 'overlay_enabled';

  bool _shown = false;
  bool get isShown => _shown;

  bool get enabled => _store.read<bool>(_kEnabled) ?? false;
  set enabled(bool v) => _store.write(_kEnabled, v);

  Future<bool> hasPermission() async =>
      await _ch.invokeMethod<bool>('hasPermission') ?? false;

  Future<void> requestPermission() async {
    try { await _ch.invokeMethod('requestPermission'); } catch (_) {}
  }

  Future<bool> show() async {
    _last = null; // a new window needs a full frame
    try {
      _shown = await _ch.invokeMethod<bool>('show') ?? false;
    } catch (_) { _shown = false; }
    return _shown;
  }

  /// Called when the native side reports no window (permission revoked, the
  /// watchdog closed it): stop feeding it; [onGone] re-plans the sensors.
  void Function()? onGone;

  void _check(Object? running) {
    if (running == false && _shown) {
      _shown = false;
      onGone?.call();
    }
  }

  Future<void> hide() async {
    try { await _ch.invokeMethod('hide'); } catch (_) {}
    _shown = false;
  }

  // The last frame sent to the native view (null: none since [show]).
  OverlayFrame? _last;

  /// Frames actually sent / heartbeats sent instead (tests, benchmarks).
  int framesSent = 0;
  int pingsSent = 0;

  /// Push a frame to the overlay (no-op if not shown). Only a frame that
  /// differs from the last one sent ([OverlayFrame.differsFrom]: a heading
  /// moved ≥ 0.5°, or any other value changed) crosses the channel; an
  /// unchanged one is dropped, or with [heartbeat] (the 1 Hz tick) replaced by
  /// a cheap `ping` that keeps the native watchdog from closing the overlay.
  void update(OverlayFrame frame, {bool heartbeat = false}) {
    if (!_shown) return;
    if (!frame.differsFrom(_last)) {
      if (heartbeat) {
        pingsSent++;
        _ch.invokeMethod<bool>('ping').then(_check).catchError((_) {});
      }
      return;
    }
    _last = frame;
    framesSent++;
    _ch.invokeMethod<bool>('update', frame.toMap()).then(_check).catchError((_) {});
  }

  /// Test hook: pretend the overlay window is up / down.
  void debugSetShown(bool v) {
    _shown = v;
    _last = null;
  }
}

/// One frame of the floating overlay. Colours are ARGB ints (the palette stays
/// the single source of truth, §9).
class OverlayFrame {
  final double heading;
  final bool headingValid;
  final bool windRose;

  /// No GPS fix for [DisplayTuning.overlayStaleFixS]: the distances are old.
  final bool gpsStale;
  final double? secondaryBearing;
  final int primaryColor, secondaryColor, northColor, ringColor, bgColor, textColor;
  final List<String> lineLabels;
  final List<String> lineValues;
  final List<int> lineColors;

  /// Marker shape drawn before each line ([MarkerShape.index]; -1: none).
  final List<int> lineShapes;
  final List<double> markerBearings;
  final List<int> markerColors;
  final List<double> markerScales;

  /// [MarkerShape.index] per ring marker (circle / square / diamond / triangle).
  final List<int> markerShapes;

  /// Heading changes below this are not worth a redraw (same gate as the
  /// dashboard, DisplayTuning.compassRedrawMinDeltaDeg).
  static const double minHeadingDeltaDeg = DisplayTuning.compassRedrawMinDeltaDeg;

  OverlayFrame({
    required this.heading,
    required this.headingValid,
    required this.windRose,
    this.gpsStale = false,
    this.secondaryBearing,
    required Color primaryColor,
    required Color secondaryColor,
    required Color northColor,
    required Color ringColor,
    required Color bgColor,
    required Color textColor,
    this.lineLabels = const [],
    this.lineValues = const [],
    this.lineColors = const [],
    this.lineShapes = const [],
    this.markerBearings = const [],
    this.markerColors = const [],
    this.markerScales = const [],
    this.markerShapes = const [],
  })  : primaryColor = primaryColor.toARGB32(),
        secondaryColor = secondaryColor.toARGB32(),
        northColor = northColor.toARGB32(),
        ringColor = ringColor.toARGB32(),
        bgColor = bgColor.toARGB32(),
        textColor = textColor.toARGB32();

  static double _delta(double a, double b) {
    final d = (a - b).abs() % 360;
    return d > 180 ? 360 - d : d;
  }

  /// True when [prev] is null or anything visible differs.
  bool differsFrom(OverlayFrame? prev) {
    if (prev == null) return true;
    if (_delta(heading, prev.heading) >= minHeadingDeltaDeg) return true;
    final s = secondaryBearing, ps = prev.secondaryBearing;
    if ((s == null) != (ps == null)) return true;
    if (s != null && ps != null && _delta(s, ps) >= minHeadingDeltaDeg) return true;
    return headingValid != prev.headingValid ||
        gpsStale != prev.gpsStale ||
        windRose != prev.windRose ||
        primaryColor != prev.primaryColor ||
        secondaryColor != prev.secondaryColor ||
        northColor != prev.northColor ||
        ringColor != prev.ringColor ||
        bgColor != prev.bgColor ||
        textColor != prev.textColor ||
        !listEquals(lineLabels, prev.lineLabels) ||
        !listEquals(lineValues, prev.lineValues) ||
        !listEquals(lineColors, prev.lineColors) ||
        !listEquals(lineShapes, prev.lineShapes) ||
        !listEquals(markerShapes, prev.markerShapes) ||
        !listEquals(markerBearings, prev.markerBearings) ||
        !listEquals(markerColors, prev.markerColors) ||
        !listEquals(markerScales, prev.markerScales);
  }

  Map<String, Object?> toMap() => {
        'heading': heading,
        'headingValid': headingValid,
        'windRose': windRose,
        'gpsStale': gpsStale,
        'secondaryBearing': secondaryBearing,
        'primaryColor': primaryColor,
        'secondaryColor': secondaryColor,
        'northColor': northColor,
        'ringColor': ringColor,
        'bgColor': bgColor,
        'textColor': textColor,
        'lineLabels': lineLabels,
        'lineValues': lineValues,
        'lineColors': lineColors,
        'lineShapes': lineShapes,
        'markerBearings': markerBearings,
        'markerColors': markerColors,
        'markerScales': markerScales,
        'markerShapes': markerShapes,
      };
}
