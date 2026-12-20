import 'package:flutter/foundation.dart';
import 'package:get_storage/get_storage.dart';

import '../models/activation_log.dart';
import '../models/poi_category.dart';

/// Which POIs the user activated and when, and which of them lists / maps show.
///
/// Web-safe (GetStorage only: app storage on the phone, localStorage per
/// browser on the web planner — no database). Refs are matched exactly as
/// stored in the reference tables (`HamRef.ref`). The date logic lives in the
/// pure [ActivationLog] / [ActivationFilter]; this class only persists it.
/// Lookups are O(1); every change is one write, no timers. [revision] bumps on
/// any change (dates or filter) so maps and lists redo work only then.
class ActivationService {
  ActivationService._();
  static final instance = ActivationService._();

  static final _store = GetStorage();

  /// Map "<categoryId>|<ref>" → list of "yyyy-mm-dd".
  static const activationsKey = 'activations';
  static const filterKey = 'activation_filter';

  ActivationLog _log = ActivationLog();
  ActivationFilter _filter = ActivationFilter.all;

  /// Bumps on any change (activation dates or [filter]).
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// Reads the persisted state. Call once at startup after `GetStorage.init()`.
  void init() {
    _log = ActivationLog.fromStorage(_store.read<Map>(activationsKey));
    _filter = ActivationFilter.byId(_store.read<String>(filterKey));
    revision.value++;
  }

  /// The live log (read-only use: maps / lists pass it on; mutate via this service).
  ActivationLog get log => _log;

  bool isActivated(PoiCategory c, String ref) => _log.isActivated(c, ref);
  List<DateTime> datesFor(PoiCategory c, String ref) => _log.datesFor(c, ref);
  DateTime? lastActivation(PoiCategory c, String ref) => _log.lastActivation(c, ref);
  Set<String> refsFor(PoiCategory c) => _log.refsFor(c);

  /// Style for a list row / map dot (recent / old / none) as of [today] (default now).
  ActivationMark markFor(PoiCategory c, String ref, {DateTime? today}) =>
      ActivationMark.of(_log.lastActivation(c, ref), today ?? DateTime.now());

  /// Refs of [c] the current [filter] hides as of [today] (default now).
  Set<String> hiddenRefs(PoiCategory c, {DateTime? today}) =>
      _log.hiddenRefs(c, _filter, today ?? DateTime.now());

  Future<void> addActivation(PoiCategory c, String ref, DateTime date) async {
    if (_log.add(c, ref, date)) await _changed();
  }

  Future<void> removeActivation(PoiCategory c, String ref, DateTime date) async {
    if (_log.remove(c, ref, date)) await _changed();
  }

  Future<void> clearActivations(PoiCategory c, String ref) async {
    if (_log.clear(c, ref)) await _changed();
  }

  /// Adds every activation of [other] (import); returns how many days were new.
  Future<int> merge(ActivationLog other) async {
    final n = _log.merge(other);
    if (n > 0) await _changed();
    return n;
  }

  /// Forgets every activation of every reference (Settings → Clear all).
  Future<void> clearAll() async {
    if (_log.clearAll()) await _changed();
  }

  Future<void> _changed() async {
    revision.value++;
    await _store.write(activationsKey, _log.toStorage());
  }

  /// Which POIs lists and maps show.
  ActivationFilter get filter => _filter;

  Future<void> setFilter(ActivationFilter f) async {
    if (f == _filter) return;
    _filter = f;
    revision.value++;
    await _store.write(filterKey, f.id);
  }
}
