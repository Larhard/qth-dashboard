/// "You are in the activation zone" for the phone dashboard (S24): evaluates
/// the dashboard POI's zone and the pinned zones on each foreground GPS fix
/// and publishes a small summary ([summary]) for the dashboard badge, the
/// map highlight ([InZoneHighlight.notifier]) and the optional entry alert
/// ([onEntered], setting [alertEnabled], default off).
///
/// Offline only: zone shapes come from what is already on the device —
/// circles (computed), bundled summit zones, park boundaries saved earlier
/// (`parkCacheOnly`: never a request from here). A zone that is not
/// available is silently left out (no indicator).
///
/// Cost: no timers. [onFix] is called by the dashboard for foreground fixes
/// only (screen on); shapes are prepared once per shape (projection, bounding
/// box) and reloaded only when the pins or the dashboard POI change. Listeners
/// are notified only when a shown status changes, not per fix.
library;

import 'package:flutter/foundation.dart';
import 'package:get_storage/get_storage.dart';

import '../config/tuning.dart';
import '../map/activation_zone.dart';
import '../map/in_zone.dart';
import '../map/in_zone_layer.dart';
import '../models/pinned_zone.dart';
import '../models/poi_hit.dart';
import 'activation_zone_service.dart';
import 'pinned_zones_service.dart';

export '../map/in_zone.dart' show InZoneStatus;

/// One zone you are inside of / at the edge of.
@immutable
class InZoneEntry {
  final String key;

  /// Reference code ("SP/BZ-001").
  final String code;
  final InZoneStatus status;
  final bool pinned;

  /// The reference (distance / bearing from its own point; see [hitFrom]).
  final PoiHit hit;

  const InZoneEntry(this.key, this.code, this.status, this.pinned, this.hit);

  /// [hit] with distance / bearing from ([lat], [lon]) — for the detail sheet.
  PoiHit hitFrom(double lat, double lon) => PoiHit.ref(hit.category, hit.ref!, lat, lon);

  @override
  bool operator ==(Object other) =>
      other is InZoneEntry && other.key == key && other.status == status && other.pinned == pinned;

  @override
  int get hashCode => Object.hash(key, status, pinned);
}

/// What the dashboard shows.
@immutable
class InZoneSummary {
  /// The dashboard POI's zone: inside / edge; null when outside, or when the
  /// POI has no zone available on the device.
  final InZoneStatus? current;

  /// Pinned zones of OTHER references you are inside of / at the edge of
  /// (inside first, then edge; pin order within each).
  final List<InZoneEntry> pinned;

  const InZoneSummary({this.current, this.pinned = const []});

  static const none = InZoneSummary();

  bool get isEmpty => current == null && pinned.isEmpty;

  @override
  bool operator ==(Object other) =>
      other is InZoneSummary && other.current == current && listEquals(other.pinned, pinned);

  @override
  int get hashCode => Object.hash(current, Object.hashAll(pinned));

  @override
  String toString() => 'InZoneSummary($current, ${[for (final p in pinned) '${p.code}:${p.status.name}']})';
}

/// Persisted on/off switch (tests: [MemoryPinStore]).
typedef InZoneStore = PinStore;

class _GetStorageStore implements PinStore {
  @override
  Object? read(String key) {
    try {
      return GetStorage().read(key);
    } catch (_) {
      return null;
    }
  }

  @override
  void write(String key, Object? value) {
    try {
      GetStorage().write(key, value);
    } catch (_) {}
  }
}

class _Zone {
  final String key;
  final PoiHit hit;
  final ActivationZoneShape shape;
  final InZoneTarget target;
  final bool pinned;
  _Zone(this.key, this.hit, this.shape, this.target, this.pinned);
}

class InZoneService extends ChangeNotifier {
  InZoneService({
    PinnedZones? pins,
    ActivationZoneService? zones,
    PinStore? store,
    InZoneEvaluator? evaluator,
    ValueNotifier<InZoneHighlight>? highlight,
  })  : _pinsOverride = pins,
        _zonesOverride = zones,
        _store = store ?? _GetStorageStore(),
        _eval = evaluator ??
            InZoneEvaluator(
              edgeMinM: InZoneTuning.edgeMinM,
              exitExtraM: InZoneTuning.exitExtraM,
              minAccuracyM: InZoneTuning.minAccuracyM,
              displayHysteresisM: InZoneTuning.displayHysteresisM,
            ),
        _highlight = highlight ?? InZoneHighlight.notifier;

  static final instance = InZoneService();

  static const alertKey = 'in_zone_alert';

  final PinnedZones? _pinsOverride;
  final ActivationZoneService? _zonesOverride;
  final PinStore _store;
  final InZoneEvaluator _eval;
  final ValueNotifier<InZoneHighlight> _highlight;

  PinnedZones get _pins => _pinsOverride ?? PinnedZones.instance;
  ActivationZoneService get _zones => _zonesOverride ?? ActivationZoneService.instance;

  /// Called, only while [alertEnabled], for each zone ENTERED on a fix
  /// (hysteresis; not for a zone you are already in when it is first
  /// evaluated). The dashboard shows the alert when it is in the foreground.
  void Function(InZoneEntry entry)? onEntered;

  InZoneSummary get summary => _summary;
  InZoneSummary _summary = InZoneSummary.none;

  /// Entry alert (haptic + SnackBar on the dashboard). Default off.
  bool get alertEnabled => _alert ??= _store.read(alertKey) == true;
  bool? _alert;
  set alertEnabled(bool v) {
    if (v == alertEnabled) return;
    _alert = v;
    _store.write(alertKey, v);
  }

  bool _attached = false;

  // Current POI.
  PoiHit? _currentHit;
  String _currentKey = '';
  ActivationZoneShape? _currentShape; // loaded (not pinned) shape
  int _currentGen = 0;
  bool _currentLoading = false;

  // Pins seen last time (to rebuild targets only when they change).
  List<ActivationZoneShape>? _pinShapesSeen;

  List<_Zone> _zonesList = const [];
  final _targetMemo = Expando<InZoneTarget>('inZoneTarget');

  ({double lat, double lon, double acc})? _lastFix;

  /// Fixes evaluated / zone sets rebuilt / current-zone loads (tests).
  int evaluations = 0, rebuilds = 0, currentLoads = 0;

  /// Starts following the pins (loads their zones from the device; no
  /// request). Idempotent.
  void attach() {
    if (_attached) return;
    _attached = true;
    _pins.addListener(_onPins);
    if (!_pins.isEmpty) _pins.ensureLoaded();
    _rebuild();
  }

  void detach() {
    if (!_attached) return;
    _attached = false;
    _pins.removeListener(_onPins);
  }

  void _onPins() {
    final shapes = _pins.shapes;
    if (identical(shapes, _pinShapesSeen)) return; // common area / visibility only
    // The current POI was pinned and got unpinned: load its own shape.
    if (_currentShape == null && !_currentLoading && _currentKey.isNotEmpty && !_pins.isPinnedKey(_currentKey)) {
      _loadCurrent();
    }
    _rebuild();
  }

  /// The dashboard's current POI (null: none / a city). Reloads its zone only
  /// when the reference changes (the nearest POI is re-queried every ~100 m).
  void setCurrent(PoiHit? hit) {
    final key = hit != null && hit.isRef ? PinnedZoneRef.keyOfHit(hit) : '';
    _currentHit = hit != null && hit.isRef ? hit : null;
    if (key == _currentKey) return;
    _currentKey = key;
    _currentShape = null;
    _currentLoading = false;
    _currentGen++;
    // A pinned current POI uses the pin's shape (same instance as the map's).
    if (_currentHit != null && !_pins.isPinnedKey(key)) _loadCurrent();
    _rebuild();
  }

  void _loadCurrent() {
    final h = _currentHit;
    if (h == null) return;
    final plan = zonePlanFor(h.category, h.ref!.ref);
    if (plan == null) return;
    final now = ActivationZoneService.immediate(h, plan);
    if (now != null) {
      _currentShape = now.shape;
      return;
    }
    final gen = _currentGen;
    currentLoads++;
    _currentLoading = true;
    _zones.load(h, plan, parkCacheOnly: true).then((s) {
      if (gen != _currentGen) return;
      _currentLoading = false;
      _currentShape = s.shape; // null when not available: silently nothing
      _rebuild();
    }, onError: (_) {
      if (gen == _currentGen) _currentLoading = false;
    });
  }

  /// A foreground GPS fix.
  void onFix(double lat, double lon, double accuracyM) {
    _lastFix = (lat: lat, lon: lon, acc: accuracyM);
    _evaluate();
  }

  void _rebuild() {
    rebuilds++;
    final pins = _pins;
    _pinShapesSeen = pins.shapes;
    final list = <_Zone>[];
    var currentPinned = false;
    for (final p in pins.pins) {
      final st = pins.stateOf(p.key);
      final shape = st.shape;
      if (shape == null || st.status != ZoneStatus.shown) continue;
      final isCurrent = p.key == _currentKey;
      if (isCurrent) currentPinned = true;
      final hit = isCurrent && _currentHit != null ? _currentHit! : p.toHit();
      list.add(_Zone(p.key, hit, shape, _targetFor(p.key, shape, st.plan, p.lat, p.lon), true));
    }
    final cs = _currentShape;
    final ch = _currentHit;
    if (!currentPinned && cs != null && ch != null) {
      list.add(_Zone(_currentKey, ch, cs,
          _targetFor(_currentKey, cs, zonePlanFor(ch.category, ch.ref!.ref), ch.ref!.lat, ch.ref!.lon), false));
    }
    _zonesList = list;
    _eval.setTargets([for (final z in list) z.target]);
    _evaluate(silent: true);
  }

  InZoneTarget _targetFor(String key, ActivationZoneShape shape, ZonePlan? plan, double lat, double lon) =>
      _targetMemo[shape] ??= shape.source == ZoneSource.circle && plan != null
          ? InZoneTarget.circle(key, lat, lon, plan.radiusM)
          : InZoneTarget.region(key, regionOfShape(shape));

  /// [silent]: after a zone-set change — no entry alerts (a zone just added
  /// is not "entered").
  void _evaluate({bool silent = false}) {
    final f = _lastFix;
    if (f == null) return;
    evaluations++;
    final u = _eval.evaluate(f.lat, f.lon, f.acc);
    final pinnedIn = <InZoneEntry>[];
    final pinnedEdge = <InZoneEntry>[];
    final highlightPinned = <ActivationZoneShape>[];
    ActivationZoneShape? highlightCurrent;
    InZoneStatus? current;
    final byKey = <String, InZoneEntry>{};
    for (final z in _zonesList) {
      final r = u.readings[z.key];
      if (r == null) continue;
      final e = InZoneEntry(z.key, z.hit.ref!.ref, r.status, z.pinned, z.hit);
      byKey[z.key] = e;
      if (r.status == InZoneStatus.outside) continue;
      if (z.key == _currentKey) {
        current = r.status;
        highlightCurrent = z.shape;
      } else {
        (r.status == InZoneStatus.inside ? pinnedIn : pinnedEdge).add(e);
      }
      if (z.pinned) highlightPinned.add(z.shape);
    }
    final s = InZoneSummary(current: current, pinned: [...pinnedIn, ...pinnedEdge]);
    if (s != _summary) {
      _summary = s;
      _highlight.value = s.isEmpty
          ? InZoneHighlight.none
          : InZoneHighlight(
              pinned: highlightPinned,
              // A pinned current zone is drawn with the pins (when shown).
              current: _zonesList.any((z) => z.key == _currentKey && !z.pinned) ? highlightCurrent : null);
      notifyListeners();
    }
    if (!silent && onEntered != null && u.entered.isNotEmpty && alertEnabled) {
      for (final k in u.entered) {
        final e = byKey[k];
        if (e != null) onEntered!(e);
      }
    }
  }
}
