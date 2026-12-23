/// Pinned activation zones (phone map and web planner): zones the user keeps
/// on the map after the POI's details close, and their common area.
///
///  * Pins persist (GetStorage: app storage on the phone, localStorage on the
///    web) as category + code + name + position, so a zone reloads without a
///    table scan; at most [ZoneTuning.maxPinned].
///  * Zones load lazily ([ensureLoaded], when a map opens): circles at once,
///    summit zones from the bundled chunks, park boundaries from the saved
///    boundaries only on the phone (no request by itself — network only on a
///    tap: pinning, "Retry"); the web planner may look them up online.
///  * The common area of the shown zones is recomputed only when that set
///    changes (generation counter; large shapes in a background isolate on
///    the phone). No timers, no work while nothing changes.
library;

import 'package:flutter/foundation.dart';
import 'package:get_storage/get_storage.dart';

import '../config/tuning.dart';
import '../map/activation_zone.dart';
import '../map/zone_geometry.dart';
import '../models/pinned_zone.dart';
import '../models/poi_hit.dart';
import 'activation_zone_service.dart';

/// Small key-value store for the pin list (tests: [MemoryPinStore]).
abstract interface class PinStore {
  Object? read(String key);
  void write(String key, Object? value);
}

class MemoryPinStore implements PinStore {
  final values = <String, Object?>{};
  int writes = 0;
  @override
  Object? read(String key) => values[key];
  @override
  void write(String key, Object? value) {
    writes++;
    values[key] = value;
  }
}

class _GetStoragePinStore implements PinStore {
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

/// What [PinnedZones.pin] did.
enum PinResult { pinned, alreadyPinned, full, noZone }

enum CommonStatus {
  /// Fewer than two zones shown.
  none,
  computing,
  ready,
}

/// The common area of the shown pinned zones.
class CommonAreaState {
  final CommonStatus status;
  final CommonArea area;

  /// Zones it was computed over.
  final int zones;

  /// Any zone is an estimate (summit from elevation data, OSM park
  /// boundary); only circles are exact (as polygons).
  final bool estimated;

  /// [area]'s polygons for the map layer (built once per result).
  final List<ZonePolygon> polygons;

  const CommonAreaState(this.status, this.area,
      {this.zones = 0, this.estimated = false, this.polygons = const []});

  static const none = CommonAreaState(CommonStatus.none, CommonArea.empty);
}

/// Runs [commonArea] (tests inject a synchronous one).
typedef CommonAreaRunner = Future<CommonArea> Function(List<GeoRegion> zones, int points);

Future<CommonArea> _defaultRunner(List<GeoRegion> zones, int points) async {
  // compute() on the web runs on the same thread anyway; the phone moves
  // large shapes to an isolate.
  if (!kIsWeb && points > ZoneTuning.backgroundPoints) return compute(commonArea, zones);
  return commonArea(zones);
}

class PinnedZones extends ChangeNotifier {
  PinnedZones({
    PinStore? store,
    ActivationZoneService? service,
    bool? parkCacheOnly,
    CommonAreaRunner? runner,
  })  : _store = store ?? _GetStoragePinStore(),
        _serviceOverride = service,
        _parkCacheOnly = parkCacheOnly ?? !kIsWeb,
        _runner = runner ?? _defaultRunner;

  static final instance = PinnedZones();

  static const storageKey = 'pinned_zones';
  static const visibleKey = 'pinned_zones_visible';

  final PinStore _store;
  final ActivationZoneService? _serviceOverride;
  final bool _parkCacheOnly;
  final CommonAreaRunner _runner;

  ActivationZoneService get _service => _serviceOverride ?? ActivationZoneService.instance;

  List<PinnedZoneRef>? _pins;
  bool? _visible;
  final _states = <String, ZoneState>{};
  final _loadGen = <String, int>{};
  int _gen = 0;
  CommonAreaState _common = CommonAreaState.none;
  List<ActivationZoneShape>? _shapesMemo;

  /// Bumps on every change (pins, a zone loaded, visibility, common area).
  int get revision => _revision;
  int _revision = 0;

  /// Common-area computations started (tests).
  int get commonRuns => _commonRuns;
  int _commonRuns = 0;

  List<PinnedZoneRef> get pins => _pins ??= PinnedZoneRef.decodeList(_store.read(storageKey), ZoneTuning.maxPinned);

  bool get isEmpty => pins.isEmpty;
  bool get isFull => pins.length >= ZoneTuning.maxPinned;

  /// Pinned zones drawn (hide / show all).
  bool get visible => _visible ??= _store.read(visibleKey) != false;

  bool isPinned(PoiHit h) => h.isRef && _index(PinnedZoneRef.keyOfHit(h)) >= 0;
  bool isPinnedKey(String key) => _index(key) >= 0;

  int _index(String key) => pins.indexWhere((p) => p.key == key);

  /// The zone of [key] (loading / shown / unavailable); idle when unknown.
  ZoneState stateOf(String key) => _states[key] ?? ZoneState.idle;

  /// Shapes of the pins that are shown, in pin order (same list instance
  /// until something changes).
  List<ActivationZoneShape> get shapes => _shapesMemo ??= [
        for (final p in pins)
          if (_states[p.key]?.shape case final s?) s,
      ];

  CommonAreaState get common => _common;

  /// Pins whose zone could not be loaded (listed as unavailable, not drawn).
  int get unavailableCount => pins.where((p) => _states[p.key]?.status == ZoneStatus.unavailable).length;

  /// Loads the zones of the pins not loaded yet (no-op otherwise).
  void ensureLoaded() {
    var started = false;
    for (final p in pins) {
      if (_states.containsKey(p.key)) continue;
      _load(p, allowNetwork: !_parkCacheOnly, notify: false);
      started = true;
    }
    if (started) _shapesChanged(); // once, after every pin has its state
  }

  /// Pins [hit]'s zone. [current] (the open sheet's zone, when it is this
  /// POI's and already shown) is reused — no second load. Otherwise the zone
  /// is loaded; a park may be looked up online (the user tapped "Pin").
  PinResult pin(PoiHit hit, {ZoneState? current}) {
    if (!hit.isRef) return PinResult.noZone;
    final plan = zonePlanFor(hit.category, hit.ref!.ref);
    if (plan == null) return PinResult.noZone;
    final p = PinnedZoneRef.ofHit(hit);
    if (_index(p.key) >= 0) return PinResult.alreadyPinned;
    if (isFull) return PinResult.full;
    pins.add(p);
    _save();
    final same = current != null &&
        current.hit != null &&
        current.hit!.isRef &&
        PinnedZoneRef.keyOfHit(current.hit!) == p.key &&
        current.status == ZoneStatus.shown;
    if (same) {
      _states[p.key] = ZoneState(p.toHit(), current.plan, ZoneStatus.shown,
          shape: current.shape, fromCache: current.fromCache);
      _shapesChanged();
    } else {
      _load(p, allowNetwork: true);
    }
    return PinResult.pinned;
  }

  void unpin(String key) {
    final i = _index(key);
    if (i < 0) return;
    pins.removeAt(i);
    _states.remove(key);
    _loadGen.remove(key);
    _save();
    _shapesChanged();
  }

  void clear() {
    if (pins.isEmpty) return;
    pins.clear();
    _states.clear();
    _loadGen.clear();
    _save();
    _shapesChanged();
  }

  /// Loads an unavailable zone again (a tap: parks may be looked up online).
  void retry(String key) {
    final i = _index(key);
    if (i < 0) return;
    _load(pins[i], allowNetwork: true, force: true);
  }

  void setVisible(bool v) {
    if (v == visible) return;
    _visible = v;
    _store.write(visibleKey, v);
    _changed();
  }

  void _save() => _store.write(storageKey, [for (final p in pins) p.toJson()]);

  void _load(PinnedZoneRef p, {required bool allowNetwork, bool notify = true, bool force = false}) {
    final key = p.key;
    final gen = (_loadGen[key] ?? 0) + 1;
    _loadGen[key] = gen;
    final hit = p.toHit();
    final plan = zonePlanFor(p.category, p.ref);
    final now = ActivationZoneService.immediate(hit, plan);
    if (now != null) {
      _states[key] = now;
      if (notify) _shapesChanged();
      return;
    }
    _states[key] = ZoneState(hit, plan, ZoneStatus.loading);
    if (notify) _shapesChanged();
    _service.load(hit, plan!, parkCacheOnly: !allowNetwork, parkForce: force).then((s) {
      if (_loadGen[key] != gen) return; // unpinned / reloaded meanwhile
      _states[key] = s;
      _shapesChanged();
    }, onError: (_) {
      if (_loadGen[key] != gen) return;
      _states[key] = ZoneState(hit, plan, ZoneStatus.unavailable, reason: ZoneUnavailable.busy);
      _shapesChanged();
    });
  }

  void _changed() {
    _revision++;
    notifyListeners();
  }

  /// The set of shown shapes changed: recompute the common area.
  void _shapesChanged() {
    _shapesMemo = null;
    final list = shapes;
    final gen = ++_gen;
    final loading = pins.any((p) => _states[p.key]?.status == ZoneStatus.loading);
    if (list.length < 2 && !loading) {
      _common = CommonAreaState.none;
      _changed();
      return;
    }
    _common = CommonAreaState(CommonStatus.computing, CommonArea.empty, zones: list.length);
    // Reloading several pins: one computation once the last zone has arrived.
    if (loading || list.length < 2) {
      _changed();
      return;
    }
    _changed();
    _commonRuns++;
    final regions = [for (final s in list) regionOfShape(s)];
    final points = list.fold<int>(0, (n, s) => n + s.pointCount);
    final estimated = list.any((s) => s.source != ZoneSource.circle);
    _runner(regions, points).then((a) {
      if (gen != _gen) return;
      _common = CommonAreaState(CommonStatus.ready, a,
          zones: list.length, estimated: estimated, polygons: zonePolygonsOfRegion(a.polygons));
      _changed();
    }, onError: (_) {
      if (gen != _gen) return;
      _common = CommonAreaState.none;
      _changed();
    });
  }

  @override
  void dispose() {
    _gen++;
    _loadGen.clear();
    super.dispose();
  }
}
