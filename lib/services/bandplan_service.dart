/// Band plans (phone and web planner): loads the bundled plans on first use
/// and keeps the user's bandplan settings.
///
///  * `assets/bandplan/index.json` (< 1 KB) and the plan files
///    (`iaru_r1.json` ~50 KB) are read the first time the bandplan opens
///    (UI thread: decode + parse measured in `test/bandplan_test.dart`, well
///    under a millisecond on a PC) and kept for the session, one copy per plan.
///  * Settings ([BandplanConfig]) persist as JSON under [configKey]
///    (GetStorage: app storage on the phone, localStorage on the web) and are
///    published on [config], so every open screen follows a change made
///    elsewhere (Settings, the bandplan's own gear, the planner).
library;

import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart' show rootBundle;

import '../refdata/bandplan.dart';
import 'program_guide_service.dart' show GuideStore, GetStorageGuideStore;

export 'program_guide_service.dart' show GuideStore, MemoryGuideStore;

/// The plan the settings pick, and why.
class ResolvedBandplan {
  final Bandplan plan;
  final BandplanView view;

  /// Region the settings ask for (may differ from [plan]'s: [fallback]).
  final int region;

  /// "Auto: Region 1 from your position" …
  final String reason;

  /// Set when the region has no plan yet and another one is shown.
  final String? fallback;
  const ResolvedBandplan(this.plan, this.view, this.region, this.reason, this.fallback);
}

class BandplanService {
  BandplanService({GuideStore? store, Future<String> Function(String path)? loadText})
      : _store = store ?? GetStorageGuideStore(),
        _loadText = loadText ?? _loadAsset;

  static final instance = BandplanService();

  static const dir = 'assets/bandplan/';
  static const indexPath = '${dir}index.json';
  static const configKey = 'bandplan_config';

  /// Bytes + utf8 on this thread (rootBundle.loadString would spawn an
  /// isolate above 50 KB for a ~50 KB file that decodes in well under 1 ms).
  static Future<String> _loadAsset(String path) async {
    final data = await rootBundle.load(path);
    return utf8.decode(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
  }

  final GuideStore _store;
  final Future<String> Function(String path) _loadText;

  // ── Settings ──────────────────────────────────────────────────────────────

  ValueNotifier<BandplanConfig>? _config;

  /// The settings (read from storage on first use); listen for changes.
  ValueNotifier<BandplanConfig> get config =>
      _config ??= ValueNotifier(BandplanConfig.fromJson(_store.read(configKey)));

  void setConfig(BandplanConfig c) {
    if (c == config.value) return;
    _store.write(configKey, c.toJson());
    config.value = c;
  }

  // ── Plans ─────────────────────────────────────────────────────────────────

  /// Files read so far (tests: each file once per session).
  int get loads => _loads;
  int _loads = 0;

  Future<BandplanIndex>? _index;
  final _plans = <String, Future<Bandplan>>{};

  /// A failed load is retried on the next call.
  Future<BandplanIndex> index() => _index ??= () async {
        try {
          _loads++;
          return BandplanIndex.parse(await _loadText(indexPath));
        } catch (_) {
          _index = null;
          rethrow;
        }
      }();

  Future<Bandplan> plan(BandplanIndexEntry e) => _plans[e.id] ??= () async {
        try {
          _loads++;
          return Bandplan.parse(await _loadText('$dir${e.file}'));
        } catch (_) {
          _plans.remove(e.id);
          rethrow;
        }
      }();

  /// The plan for the current settings and position ([from] names where
  /// the position comes from). An automatic choice made from a position is
  /// remembered as the region to use when there is none.
  /// [region] (1–3, e.g. from a planner address) is shown instead, without
  /// changing the settings.
  /// [region] shows that region instead (not saved); [regionReason] says
  /// why (default: it came from the planner's address).
  Future<ResolvedBandplan> resolve(
      {double? lat, double? lon, String from = 'your position', int? region, String? regionReason}) async {
    final idx = await index();
    var c = config.value;
    final r = region != null
        ? (region: region, reason: regionReason ?? 'Region $region (from the address)')
        : resolveRegion(c, lat: lat, lon: lon, from: from);
    if (region == null && c.region == 0 && lat != null && lon != null && c.lastRegion != r.region) {
      setConfig(c = c.copyWith(lastRegion: r.region));
    }
    var entry = idx.forRegion(r.region);
    String? fallback;
    if (entry == null) {
      entry = idx.forRegion(1) ?? idx.plans.first;
      fallback = 'No Region ${r.region} plan yet — showing ${entry.name}.';
    }
    final p = await plan(entry);
    return ResolvedBandplan(p, BandplanView(p, config.value), r.region, r.reason, fallback);
  }
}
