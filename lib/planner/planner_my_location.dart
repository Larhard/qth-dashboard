/// "Use my location" in the web planner: an optional, off-by-default feature
/// over the browser's geolocation ([GeoSource], planner_geo.dart).
///
/// - Off by default: no geolocation call and no permission prompt until the
///   user turns it on (menu / palette / the map's location button).
/// - The choice is remembered. On a later visit it resumes without a prompt
///   only when the Permissions API says "granted"; "prompt" (or no API) waits
///   for a user action ([MyLocationState.paused]); "denied" shows it off with a
///   hint.
/// - On: ONE `watchPosition`; off stops it at once. Fixes moving less than
///   [PlannerTuning.locationMinMoveM] with an unchanged accuracy are dropped,
///   and a fix only updates [MyLocationController.fix] — the position layer
///   ([MyLocationLayer]) listens to that, nothing else rebuilds.
/// - Privacy: the position stays in this page — never stored, sent, logged or
///   put in an address.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:latlong2/latlong.dart' show LatLng;

import '../config/tuning.dart';
import '../map/nav_layers.dart';
import '../models/poi_hit.dart';
import '../utils/geo_utils.dart' show haversineKm;
import 'planner_geo.dart';

enum MyLocationState {
  /// No location here at all (not a browser): the feature is not offered.
  unsupported,

  /// Offered but unusable ([MyLocationController.unavailableReason]).
  unavailable,

  off,

  /// Was on last time, but the browser would prompt: waits for a user action.
  paused,

  /// The site's permission is blocked (shown as off, with a hint).
  denied,

  /// Watching, no fix yet.
  starting,

  /// Watching, with a fix.
  on,
}

class MyLocationController extends ChangeNotifier {
  MyLocationController({required GeoSource? source, required bool Function() readOn, required this.writeOn})
      : _source = source,
        _readOn = readOn {
    _state = source == null
        ? MyLocationState.unsupported
        : (source.unavailableReason != null ? MyLocationState.unavailable : MyLocationState.off);
  }

  /// Storage key of the saved choice (GetStorage / localStorage).
  static const storageKey = 'planner_my_location';

  static const GeoOptions options = (
    highAccuracy: true,
    maxAgeMs: PlannerTuning.locationMaxAgeMs,
    timeoutMs: PlannerTuning.locationTimeoutMs,
  );

  final GeoSource? _source;
  final bool Function() _readOn;
  final void Function(bool on) writeOn;

  /// One-line messages for the user (errors); set by the screen.
  void Function(String message)? onMessage;

  /// Centre the map on [GeoFix] (the first fix after "Go to my location").
  void Function(GeoFix fix)? onCentre;

  /// The latest fix (null while off / waiting). Only the position layer and
  /// the details sheet read it.
  final ValueNotifier<GeoFix?> fix = ValueNotifier(null);

  late MyLocationState _state;
  GeoWatch? _watch;
  GeoErrorKind? _lastError;
  bool _centrePending = false;
  int _gen = 0;
  bool _disposed = false;

  MyLocationState get state => _state;

  /// Offered (in the menu / palette, with the map button).
  bool get offered => _state != MyLocationState.unsupported;

  /// Can be turned on.
  bool get available => offered && _state != MyLocationState.unavailable;

  /// Watching (with or without a fix).
  bool get isOn => _state == MyLocationState.starting || _state == MyLocationState.on;

  bool get watching => _watch != null;

  String? get unavailableReason => _source?.unavailableReason;

  /// The menu's subtitle.
  String get subtitle => switch (_state) {
        MyLocationState.unavailable => 'Unavailable: ${unavailableReason ?? 'not supported'}',
        MyLocationState.denied => 'Blocked in this browser\'s site settings',
        MyLocationState.paused => 'Was on — select to resume (the browser may ask)',
        _ => 'Your position stays in this browser',
      };

  /// The saved choice on start: resume only without a prompt (see library doc).
  Future<void> init() async {
    final s = _source;
    if (!available || s == null || !_readOn()) return;
    final gen = ++_gen;
    final p = await s.permission();
    if (_disposed || gen != _gen || _state != MyLocationState.off) return; // the user acted meanwhile
    switch (p) {
      case GeoPermission.granted:
        _start();
      case GeoPermission.denied:
        writeOn(false);
        _set(MyLocationState.denied);
      case GeoPermission.prompt || GeoPermission.unknown:
        _set(MyLocationState.paused);
    }
  }

  /// A user action: on (starts the watch — the browser may prompt) / off
  /// (stops it at once). [centre]: centre the map on the first fix.
  void setOn(bool on, {bool centre = false}) {
    if (!available) return;
    _gen++; // an init still waiting for the permission state gives up
    if (on) {
      writeOn(true);
      if (centre) _centrePending = true;
      if (!isOn) _start();
    } else {
      writeOn(false);
      _stop(MyLocationState.off);
    }
  }

  void toggle() => setOn(!isOn);

  /// "Go to my location" while on: centres now, or on the next fix.
  /// Returns false when there is no fix yet.
  bool goTo() {
    final f = fix.value;
    if (f != null) {
      onCentre?.call(f);
      return true;
    }
    if (isOn) _centrePending = true;
    return false;
  }

  /// The position as the shared detail sheets take it (no altitude: the
  /// browser's is ellipsoidal or missing, so the summit-zone estimate stays off).
  Position? get position {
    final f = fix.value;
    if (f == null) return null;
    return Position(
        latitude: f.lat,
        longitude: f.lon,
        timestamp: DateTime.now(),
        accuracy: f.accuracyM,
        altitude: 0,
        altitudeAccuracy: 0,
        heading: 0,
        headingAccuracy: 0,
        speed: 0,
        speedAccuracy: 0,
        hasAccuracy: true);
  }

  /// [hit] with its distance / bearing from the current fix (unchanged
  /// without one).
  PoiHit fromHere(PoiHit hit) {
    final f = fix.value;
    if (f == null) return hit;
    return hit.isRef
        ? PoiHit.ref(hit.category, hit.ref!, f.lat, f.lon)
        : PoiHit.city(hit.category, hit.city!, f.lat, f.lon);
  }

  void _start() {
    _watch?.cancel();
    _lastError = null;
    _set(MyLocationState.starting);
    _watch = _source!.watch(options, onFix: _onFix, onError: _onError);
  }

  void _stop(MyLocationState to) {
    _watch?.cancel();
    _watch = null;
    _centrePending = false;
    _lastError = null;
    fix.value = null;
    _set(to);
  }

  void _onFix(GeoFix f) {
    if (_disposed || _watch == null) return;
    _lastError = null;
    final prev = fix.value;
    final moved = prev == null ||
        haversineKm(prev.lat, prev.lon, f.lat, f.lon) * 1000 >= PlannerTuning.locationMinMoveM ||
        (prev.accuracyM - f.accuracyM).abs() >= PlannerTuning.locationMinAccuracyChangeM;
    if (moved) fix.value = f;
    if (_state != MyLocationState.on) _set(MyLocationState.on);
    if (_centrePending) {
      _centrePending = false;
      onCentre?.call(fix.value!);
    }
  }

  void _onError(GeoErrorKind k) {
    if (_disposed || _watch == null) return;
    if (k == GeoErrorKind.denied) {
      writeOn(false);
      _stop(MyLocationState.denied);
      onMessage?.call('Location permission denied — allow it for this site in the browser settings');
      return;
    }
    if (k == _lastError) return; // the watch keeps trying: say it once
    _lastError = k;
    onMessage?.call(k == GeoErrorKind.timeout
        ? 'No position yet (timed out) — still trying'
        : 'Your position is not available right now — still trying');
  }

  void _set(MyLocationState s) {
    if (s == _state || _disposed) return;
    _state = s;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _watch?.cancel();
    _watch = null;
    fix.dispose();
    super.dispose();
  }
}

/// The own-position marker + accuracy disc, drawn with the shared map's nav
/// layer styles ([NavLayer]: Palette.mapPosition / mapAccuracy, pure red at
/// night). A child of QthMap; only this rebuilds on a new fix.
class MyLocationLayer extends StatelessWidget {
  final ValueListenable<GeoFix?> fix;
  final bool dayMode;
  const MyLocationLayer({super.key, required this.fix, required this.dayMode});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<GeoFix?>(
        valueListenable: fix,
        builder: (_, f, __) => f == null
            ? const SizedBox.shrink()
            : NavLayer(
                key: const ValueKey('planner_my_location_layer'),
                nav: NavOverlay(position: LatLng(f.lat, f.lon), accuracyM: f.accuracyM),
                dayMode: dayMode),
      );
}
