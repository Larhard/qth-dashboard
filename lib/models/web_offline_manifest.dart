/// Web planner offline mode (S22 part B): the contract of
/// `build/web/offline_manifest.json`.
///
/// Written after `flutter build web` by `tool/web_offline_manifest.dart`
/// (scripts/build_web.*, deploy/deploy.*); read by the service worker
/// (`web/qth_sw.js` + `web/qth_offline.js`) and by the planner's
/// "Make available offline…" dialog (`lib/planner/planner_offline.dart`).
///
///   {"format": 1, "version": "<16 hex>",
///    "groups": {"app": {"files": 31, "size": 22000000}, …},
///    "files": [{"path": "main.dart.js", "group": "app", "size": 3561915,
///               "sha256": "<64 hex>", "variant": "chromium"?}, …]}
///
/// `version` is a hash of every listed file's path + SHA-256 (and of the
/// service worker's own code), so it changes iff something the browser would
/// cache changed. `variant` marks the two CanvasKit builds: a browser needs
/// only the one Flutter's loader picks for it.
///
/// Pure Dart (no Flutter): the build tool imports it.
library;

import 'dart:convert';

/// Download groups shown in the dialog. [app] is always included.
enum OfflineGroup {
  app('App (the planner itself)', true),
  poi('POI lists (SOTA, POTA, WWFF, …)', true),
  playgrounds('Playgrounds (world)', false),
  cities('Cities and ports', false),
  zones('Activation zones (summits, parks)', false),
  basemap('Offline basemap (world outline)', true), // without it the map is empty offline
  other('Bandplan and program guides', true);

  final String label;

  /// Ticked when the dialog opens for the first time.
  final bool defaultOn;
  const OfflineGroup(this.label, this.defaultOn);

  static OfflineGroup? byName(String name) {
    for (final g in values) {
      if (g.name == name) return g;
    }
    return null;
  }
}

/// CanvasKit variant of a file (see [WebOfflineFile.variant]).
abstract final class CanvasKitVariant {
  static const chromium = 'chromium';
  static const full = 'full';
}

class WebOfflineFile {
  final String path;
  final OfflineGroup group;
  final int size;
  final String sha256;

  /// [CanvasKitVariant] for the renderer's own files, else null.
  final String? variant;

  const WebOfflineFile(
      {required this.path, required this.group, required this.size, required this.sha256, this.variant});

  Map<String, Object?> toJson() => {
        'path': path,
        'group': group.name,
        'size': size,
        'sha256': sha256,
        if (variant != null) 'variant': variant,
      };
}

class WebOfflineManifest {
  static const int formatVersion = 1;
  static const String fileName = 'offline_manifest.json';

  final String version;
  final List<WebOfflineFile> files;

  const WebOfflineManifest({required this.version, required this.files});

  /// Total bytes and file count of [g] (both CanvasKit variants counted
  /// unless [variant] picks one).
  int sizeOf(OfflineGroup g, {String? variant}) {
    var n = 0;
    for (final f in files) {
      if (f.group == g && (variant == null || f.variant == null || f.variant == variant)) n += f.size;
    }
    return n;
  }

  int countOf(OfflineGroup g) => files.where((f) => f.group == g).length;

  Map<String, Object?> toJson() => {
        'format': formatVersion,
        'version': version,
        'groups': {
          for (final g in OfflineGroup.values)
            if (countOf(g) > 0) g.name: {'files': countOf(g), 'size': sizeOf(g)},
        },
        'files': [for (final f in files) f.toJson()],
      };

  String encode() => '${const JsonEncoder.withIndent(' ').convert(toJson())}\n';

  /// Parses a manifest; null when it is not one (wrong format, missing
  /// fields, unknown group) — the caller treats that as "no offline data".
  static WebOfflineManifest? tryParse(String text) {
    try {
      final m = jsonDecode(text);
      if (m is! Map || m['format'] != formatVersion) return null;
      final v = m['version'];
      final fs = m['files'];
      if (v is! String || v.isEmpty || fs is! List) return null;
      final files = <WebOfflineFile>[];
      for (final f in fs) {
        if (f is! Map) return null;
        final g = OfflineGroup.byName('${f['group']}');
        final path = f['path'], size = f['size'], sha = f['sha256'], variant = f['variant'];
        if (g == null || path is! String || size is! int || sha is! String) return null;
        files.add(WebOfflineFile(
            path: path, group: g, size: size, sha256: sha, variant: variant is String ? variant : null));
      }
      return WebOfflineManifest(version: v, files: files);
    } catch (_) {
      return null;
    }
  }
}

/// Files of the build that are never listed (the offline machinery itself,
/// Flutter's deprecated service-worker stub, build bookkeeping, debug
/// symbols, pre-compressed copies).
bool isOfflineExcluded(String path) {
  final name = path.substring(path.lastIndexOf('/') + 1);
  return path == WebOfflineManifest.fileName ||
      path == 'qth_sw.js' ||
      path == 'flutter_service_worker.js' ||
      name.startsWith('.') ||
      path.split('/').any((s) => s.startsWith('.')) ||
      name.endsWith('.symbols') ||
      name.endsWith('.gz') ||
      name.endsWith('.map');
}

/// The group of a build file (path relative to build/web, '/'-separated),
/// or null when the browser never needs it offline: [isOfflineExcluded], or
/// a renderer file Flutter's loader will not fetch for this build
/// ([renderers]: the `renderer`s of `_flutter.buildConfig`, e.g. {canvaskit}).
({OfflineGroup group, String? variant})? classifyOfflinePath(String path, {Set<String> renderers = const {'canvaskit'}}) {
  if (isOfflineExcluded(path)) return null;
  if (path.startsWith('canvaskit/')) {
    final rest = path.substring('canvaskit/'.length);
    if (rest == 'canvaskit.js' || rest == 'canvaskit.wasm') {
      return renderers.contains('canvaskit') ? (group: OfflineGroup.app, variant: CanvasKitVariant.full) : null;
    }
    if (rest == 'chromium/canvaskit.js' || rest == 'chromium/canvaskit.wasm') {
      return renderers.contains('canvaskit') ? (group: OfflineGroup.app, variant: CanvasKitVariant.chromium) : null;
    }
    // skwasm*.{js,wasm} and other renderers: only when the build uses them.
    // Sub-directories (experimental_webparagraph/) are opt-in loader variants.
    if (rest.contains('/')) return null;
    final stem = rest.split('.').first; // skwasm, skwasm_heavy, wimp
    final base = stem.split('_').first;
    return renderers.contains(base) ? (group: OfflineGroup.app, variant: null) : null;
  }
  const a = 'assets/assets/';
  if (path.startsWith(a)) {
    final rest = path.substring(a.length);
    if (rest == 'refs/manifest.json') return (group: OfflineGroup.app, variant: null); // read at startup
    if (rest == 'refs/playground.tsv') return (group: OfflineGroup.playgrounds, variant: null);
    if (rest.startsWith('refs/')) return (group: OfflineGroup.poi, variant: null);
    if (rest.startsWith('zones/')) return (group: OfflineGroup.zones, variant: null);
    if (rest.startsWith('basemap/')) return (group: OfflineGroup.basemap, variant: null);
    if (!rest.contains('/') && (rest.startsWith('cities') || rest.startsWith('ports'))) {
      return (group: OfflineGroup.cities, variant: null);
    }
    return (group: OfflineGroup.other, variant: null);
  }
  return (group: OfflineGroup.app, variant: null);
}

/// The renderers named in a built `flutter_bootstrap.js`'s
/// `_flutter.buildConfig` (empty when none is found: the caller falls back
/// to CanvasKit).
Set<String> renderersOfBootstrap(String bootstrapJs) =>
    {for (final m in RegExp(r'"renderer"\s*:\s*"(\w+)"').allMatches(bootstrapJs)) m.group(1)!};

/// Line of `web/qth_sw.js` that carries the version; the tool stamps it.
final RegExp swVersionLine = RegExp(r"const QTH_OFFLINE_VERSION = '[^']*';");
const String swVersionPlaceholder = "const QTH_OFFLINE_VERSION = '__QTH_OFFLINE_VERSION__';";
