/// Program guides (phone and web planner): loads the bundled checklist file
/// once on first use and keeps the per-reference ticks.
///
///  * `assets/guides/program_guides.json` (~100 KB) is read and parsed the
///    first time a guide opens (UI thread; decode + parse measured in
///    `test/program_guides_test.dart`), then kept for the session.
///  * Ticks persist per reference (GetStorage: app storage on the phone,
///    localStorage on the web) under [ticksKey] as
///    `{"<program>:<ref>": {"s": firstTickMs, "t": [itemIds]}}`. They are kept
///    until the user resets them; the guide offers a reset once the reference
///    is logged as activated on/after the first tick
///    ([GuideTicks.activatedSinceStart]).
library;

import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;
import 'package:get_storage/get_storage.dart';

import '../models/pinned_zone.dart' show PinnedZoneRef;
import '../models/poi_category.dart';
import '../refdata/program_guides.dart';

/// Small key-value store for the ticks (tests: [MemoryGuideStore]).
abstract interface class GuideStore {
  Object? read(String key);
  void write(String key, Object? value);
}

class MemoryGuideStore implements GuideStore {
  final values = <String, Object?>{};
  @override
  Object? read(String key) => values[key];
  @override
  void write(String key, Object? value) => values[key] = value;
}

class _GetStorageGuideStore implements GuideStore {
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

class ProgramGuideService {
  ProgramGuideService({GuideStore? store, Future<String> Function()? loadText})
      : _store = store ?? _GetStorageGuideStore(),
        _loadText = loadText ?? _loadAsset;

  /// Bytes + utf8 on this thread: ~100 KB decodes in well under a
  /// millisecond (rootBundle.loadString would spawn an isolate above 50 KB).
  static Future<String> _loadAsset() async {
    final data = await rootBundle.load(assetPath);
    return utf8.decode(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
  }

  static final instance = ProgramGuideService();

  static const assetPath = 'assets/guides/program_guides.json';
  static const ticksKey = 'program_guide_ticks';

  final GuideStore _store;
  final Future<String> Function() _loadText;

  Future<ProgramGuides>? _loading;
  ProgramGuides? _guides;

  /// Times the file was read (tests: once per session).
  int get loads => _loads;
  int _loads = 0;

  /// Loaded guides, or null before [load] completes.
  ProgramGuides? get guides => _guides;

  /// Loads the guide file once; later calls return the same result. A failed
  /// load is retried on the next call.
  Future<ProgramGuides> load() {
    final g = _guides;
    if (g != null) return Future.value(g);
    return _loading ??= () async {
      try {
        _loads++;
        final parsed = ProgramGuides.parse(await _loadText());
        _guides = parsed;
        return parsed;
      } finally {
        _loading = null;
      }
    }();
  }

  // ── Ticks ──────────────────────────────────────────────────────────────────

  static String keyOf(PoiCategory c, String ref) => PinnedZoneRef.keyOf(c, ref);

  Map<String, Object?> _all() {
    final raw = _store.read(ticksKey);
    return raw is Map ? {for (final e in raw.entries) '${e.key}': e.value} : <String, Object?>{};
  }

  GuideTicks ticksFor(PoiCategory c, String ref) => GuideTicks.fromJson(_all()[keyOf(c, ref)]);

  /// Ticks or unticks [itemId] for [ref]; returns the new state.
  GuideTicks toggle(PoiCategory c, String ref, String itemId, {DateTime? now}) {
    final all = _all();
    final key = keyOf(c, ref);
    final next = GuideTicks.fromJson(all[key]).toggled(itemId, now ?? DateTime.now());
    if (next.isEmpty) {
      all.remove(key);
    } else {
      all[key] = next.toJson();
    }
    _store.write(ticksKey, all);
    return next;
  }

  /// Clears every tick of [ref].
  void reset(PoiCategory c, String ref) {
    final all = _all();
    if (all.remove(keyOf(c, ref)) != null) _store.write(ticksKey, all);
  }
}
