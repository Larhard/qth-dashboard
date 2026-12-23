/// Draws the bundled Natural Earth basemap (`assets/basemap/`) as vectors in
/// Palette colours, so night mode is pure red and the phone needs no tiles.
///
/// Performance design (one CustomPainter, no widget per feature):
/// * [BasemapStore] loads each level-of-detail file only when the zoom first
///   enters its range (world_10m.bin — 4 MB — only on the first zoom ≥ 7) and
///   decodes it off the UI thread ([compute]); on the web, which has no
///   isolates, in time slices on the event loop ([Basemap.decodeAsync]) while
///   the coarser file already loaded fills in.
/// * [BasemapScene] culls features to the viewport grown by
///   [MapTuning.queryPadFraction] and merges them into ONE `Path` per kind, in
///   unit (Web-Mercator 0..1) coordinates relative to the scene origin. It is
///   rebuilt only when the view leaves that padded box, zooms in a lot, or a
///   level-of-detail / feature-min-zoom threshold changes — never per frame.
/// * Each frame paints ≤ 5 paths with a translate + scale transform, so pans
///   and pinch-zooms never re-project coordinates.
///
/// Land / lake polygons are filled without outline (50m/10m polygons are cut
/// into grid cells; outlines would show the cuts); shores come from the
/// coastline layer.
library;

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show AssetBundle, rootBundle;
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart' show MapCamera, MobileLayerTransformer;

import '../config/tuning.dart';
import '../refdata/basemap.dart';
import '../theme/palette.dart';
import 'map_projection.dart';

/// Loads the bundled basemap files lazily, by zoom. One shared [instance] per
/// app; tests build their own with a fake [AssetBundle].
class BasemapStore extends ChangeNotifier {
  BasemapStore(
      {AssetBundle? bundle, this.assetDir = 'assets/basemap/', bool? decodeInBackground, bool? decodeSliced})
      : _bundle = bundle,
        _background = decodeInBackground ?? !kIsWeb,
        _sliced = decodeSliced ?? kIsWeb;

  static final instance = BasemapStore();

  final AssetBundle? _bundle;
  final String assetDir;
  final bool _background;

  /// Without a background isolate: decode in time slices
  /// ([Basemap.decodeAsync]) instead of one go (web: yes).
  final bool _sliced;

  List<BasemapFileInfo>? _files;
  Future<void>? _manifest;
  final _requested = <String>{};
  final _loaded = <String, Basemap>{};
  Basemap? _merged;

  AssetBundle get _assets => _bundle ?? rootBundle;

  /// Decode time per file (µs; on the web the wall time of the time-sliced
  /// decode) — benchmarks.
  static final debugDecodeMicros = <String, int>{};

  /// Everything loaded so far, merged (null until the first file is ready).
  Basemap? get basemap => _merged;

  /// Files whose zoom range has been requested (for tests / diagnostics).
  Set<String> get requestedFiles => Set.unmodifiable(_requested);

  /// Starts loading whatever file covers [zoom] and isn't loaded yet. Cheap to
  /// call on every camera change; listeners are notified when a file arrives
  /// (never synchronously).
  void ensureZoom(double zoom) {
    final files = _files;
    if (files == null) {
      _manifest ??= _loadManifest().then((_) => ensureZoom(zoom));
      return;
    }
    for (final f in basemapFilesToLoad(files, zoom, _requested)) {
      _requested.add(f.file);
      _loadFile(f.file);
    }
  }

  Future<void> _loadManifest() async {
    try {
      _files = parseBasemapManifest(await _assets.loadString('${assetDir}manifest.json'));
    } catch (e) {
      debugPrint('basemap: manifest unavailable ($e)');
      _files = const [];
    }
  }

  /// Frees the detailed level-of-detail files (e.g. 50m / 10m) when the map
  /// screen closes; only the files that cover zoom 0 stay. Dropped files load
  /// again on demand ([ensureZoom]). The per-feature projected-y cache is
  /// keyed weakly by feature, so it goes with them.
  void trim() {
    final files = _files;
    if (files == null) return;
    final keep = {for (final f in files) if (f.minZoom <= 0) f.file};
    final drop = [for (final f in _requested) if (!keep.contains(f)) f];
    if (drop.isEmpty) return;
    _requested.removeAll(drop);
    var changed = false;
    for (final f in drop) {
      changed |= _loaded.remove(f) != null;
    }
    if (!changed) return;
    _merged = _loaded.isEmpty ? null : Basemap.merge(_loaded.values);
    notifyListeners();
  }

  Future<void> _loadFile(String file) async {
    try {
      final data = await _assets.load('$assetDir$file');
      final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final sw = Stopwatch()..start();
      final map = _background
          ? await compute(Basemap.decode, bytes)
          : (_sliced ? await Basemap.decodeAsync(bytes) : Basemap.decode(bytes));
      debugDecodeMicros[file] = sw.elapsedMicroseconds;
      // Trimmed while loading: drop the result (it reloads when needed).
      if (!_requested.contains(file)) return;
      _loaded[file] = map;
      _merged = Basemap.merge(_loaded.values);
      notifyListeners();
    } catch (e) {
      debugPrint('basemap: $file failed to load ($e)');
    }
  }
}

/// Manifest files that cover [zoom] and are not in [requested]. A file covers
/// `[minZoom, maxZoom)`; maxZoom 255 means unbounded.
List<BasemapFileInfo> basemapFilesToLoad(
        List<BasemapFileInfo> files, double zoom, Set<String> requested) =>
    [
      for (final f in files)
        if (!requested.contains(f.file) &&
            zoom >= f.minZoom &&
            (f.maxZoom >= BasemapLayer.unbounded || zoom < f.maxZoom))
          f,
    ];

/// The layers to draw at [zoom], bottom to top. A kind whose level of detail
/// for [zoom] isn't loaded yet falls back to the most detailed loaded layer
/// below it (so the map never goes blank while world_10m.bin decodes).
List<BasemapLayer> basemapLayersFor(Basemap map, double zoom) {
  final out = <BasemapLayer>[];
  for (final kind in Basemap.drawOrder) {
    final ofKind = [for (final l in map.layers) if (l.kind == kind) l];
    final covering = [for (final l in ofKind) if (l.coversZoom(zoom)) l];
    if (covering.isNotEmpty) {
      out.addAll(covering);
      continue;
    }
    BasemapLayer? best;
    for (final l in ofKind) {
      if (l.minZoom <= zoom && (best == null || l.minZoom > best.minZoom)) best = l;
    }
    if (best != null) out.add(best);
  }
  return out;
}

/// Zoom bucket used for feature min-zoom filtering: features appear in steps of
/// half a level (Natural Earth min zooms are on .0 / .5-ish thresholds).
double basemapZoomBucket(double zoom) => (zoom * 2).floorToDouble() / 2;

/// The culled features of one scene, per kind (pure: no dart:ui), so culling
/// and level-of-detail choice are unit-testable.
class BasemapSelection {
  final Map<BasemapKind, List<BasemapFeature>> features;
  final List<BasemapLayer> layers;
  const BasemapSelection(this.features, this.layers);

  static BasemapSelection select(Basemap map, MapViewport area, double zoom) {
    final layers = basemapLayersFor(map, zoom);
    final bounds = BasemapBounds(area.west, area.south, area.east, area.north);
    final z = basemapZoomBucket(zoom);
    final out = <BasemapKind, List<BasemapFeature>>{};
    for (final l in layers) {
      final hits = l.featuresIn(bounds, z);
      if (hits.isNotEmpty) (out[l.kind] ??= []).addAll(hits);
    }
    return BasemapSelection(out, layers);
  }

  int get featureCount => features.values.fold(0, (n, l) => n + l.length);

  /// Same features (by identity) in the same order — the paths can be reused.
  bool sameAs(BasemapSelection other) {
    if (features.length != other.features.length) return false;
    for (final e in features.entries) {
      final o = other.features[e.key];
      if (o == null || o.length != e.value.length) return false;
      for (var i = 0; i < o.length; i++) {
        if (!identical(o[i], e.value[i])) return false;
      }
    }
    return true;
  }
}

/// Merged paths for one viewport query, in pixels at the build zoom
/// ([scale] = world width then) relative to the unit point ([originX],
/// [originY]). Pixel-sized path coordinates keep the rasterizer in its
/// comfortable range (tiny unit coordinates under a huge scale transform show
/// seams on CanvasKit); the per-frame transform is a scale near 1.
class BasemapScene {
  /// Padded area the scene covers; the view may move freely inside it.
  final MapViewport area;
  final double zoomBucket;
  final BasemapSelection selection;
  final double originX, originY;

  /// World width (px) the paths were built at.
  final double scale;
  final Map<BasemapKind, ui.Path> paths;

  /// Union of the paths' bounds (path coordinates), for world copies.
  final Rect bounds;

  /// Number of points added to the paths (diagnostics / tests).
  final int pointCount;

  BasemapScene._(this.area, this.zoomBucket, this.selection, this.originX, this.originY, this.scale,
      this.paths, this.bounds, this.pointCount);

  /// True when this scene can still serve [view] at [zoom].
  bool serves(MapViewport view, double zoom) =>
      basemapZoomBucket(zoom) == zoomBucket &&
      area.contains(view) &&
      // zoomed in a lot → re-cull so the paths shrink with the view
      view.width * (1 + 2 * MapTuning.queryPadFraction) * 2 > area.width;

  /// Scenes built (paths merged anew) and the time spent (µs, total /
  /// longest) — benchmarks.
  static int debugBuilds = 0, debugBuildMicros = 0, debugBuildMaxMicros = 0;

  static BasemapScene build(Basemap map, MapViewport view, double zoom, {BasemapScene? previous}) {
    final sw = Stopwatch()..start();
    final s = _build(map, view, zoom, previous);
    final us = sw.elapsedMicroseconds;
    debugBuilds++;
    debugBuildMicros += us;
    if (us > debugBuildMaxMicros) debugBuildMaxMicros = us;
    return s;
  }

  static BasemapScene _build(Basemap map, MapViewport view, double zoom, BasemapScene? previous) {
    final area = view.padded(MapTuning.queryPadFraction);
    final sel = BasemapSelection.select(map, area, zoom);
    final zb = basemapZoomBucket(zoom);
    if (previous != null && previous.area.contains(area) && previous.selection.sameAs(sel)) {
      // Same features and the old paths (line runs are cut to the old area)
      // still cover the new area: keep them.
      return BasemapScene._(area, zb, sel, previous.originX, previous.originY, previous.scale,
          previous.paths, previous.bounds, previous.pointCount);
    }
    final b = _PathBuilder(area);
    final paths = <BasemapKind, ui.Path>{};
    for (final e in sel.features.entries) {
      paths[e.key] = b.build(e.key, e.value);
    }
    var bounds = Rect.zero;
    var first = true;
    for (final p in paths.values) {
      final r = p.getBounds();
      if (r.isEmpty && r.width == 0 && r.height == 0) continue;
      bounds = first ? r : bounds.expandToInclude(r);
      first = false;
    }
    return BasemapScene._(area, zb, sel, b.ox, b.oy, b.scale, paths, bounds, b.points);
  }
}

class _PathBuilder {
  final MapViewport area;
  final double ox, oy, centerX, scale;
  final List<double> lonRanges;
  final double south, north;
  int points = 0;

  _PathBuilder(this.area)
      : ox = area.x0,
        oy = area.y0,
        scale = area.worldWidth,
        centerX = (area.x0 + area.x1) / 2,
        lonRanges = BasemapLayer.lonRanges(area.west, area.east),
        south = area.south,
        north = area.north;

  ui.Path build(BasemapKind kind, List<BasemapFeature> features) {
    final path = ui.Path()..fillType = ui.PathFillType.evenOdd;
    for (final f in features) {
      // Unwrap the feature to the world copy nearest the view centre.
      final shift = (centerX - unitX((f.west + f.east) / 2)).roundToDouble();
      final ys = _unitYs(f);
      for (var p = 0; p < f.partCount; p++) {
        final from = f.partStarts[p], to = f.partStarts[p + 1];
        if (kind.isPolygon) {
          _addRun(path, f.coords, ys, from, to, shift, true);
        } else {
          _addLineRuns(path, f.coords, ys, from, to, shift);
        }
      }
    }
    return path;
  }

  /// Web-Mercator y of every point of [f] (the costly part of projecting:
  /// sin + log), computed once per feature and kept with it. Double precision —
  /// float32 unit coordinates would be off by pixels at zoom 18. x is a cheap
  /// linear function of longitude and is not cached.
  static final _yCache = Expando<Float64List>('basemapUnitY');
  static Float64List _unitYs(BasemapFeature f) {
    final hit = _yCache[f];
    if (hit != null) return hit;
    final c = f.coords;
    final ys = Float64List(c.length ~/ 2);
    for (var i = 0; i < ys.length; i++) {
      ys[i] = unitY(c[2 * i + 1]);
    }
    return _yCache[f] = ys;
  }

  bool _inside(double lon, double lat) {
    if (lat < south || lat > north) return false;
    for (var i = 0; i < lonRanges.length; i += 2) {
      if (lon >= lonRanges[i] && lon <= lonRanges[i + 1]) return true;
    }
    return false;
  }

  /// Polylines (coastline/border/river) may be long and unclipped: keep only
  /// the runs of points inside the area (plus one neighbour each side so the
  /// line reaches the edge).
  void _addLineRuns(ui.Path path, Float32List c, Float64List ys, int from, int to, double shift) {
    var i = from;
    while (i < to) {
      while (i < to && !_inside(c[2 * i], c[2 * i + 1])) {
        i++;
      }
      if (i >= to) return;
      final start = math.max(from, i - 1);
      while (i < to && _inside(c[2 * i], c[2 * i + 1])) {
        i++;
      }
      _addRun(path, c, ys, start, math.min(to, i + 1), shift, false);
    }
  }

  void _addRun(ui.Path path, Float32List c, Float64List ys, int from, int to, double shift, bool close) {
    if (to - from < 2) return;
    final dx = shift - ox + 0.5, s = scale;
    final pts = List<Offset>.generate(
        to - from, (k) => Offset((c[2 * (from + k)] / 360 + dx) * s, (ys[from + k] - oy) * s),
        growable: false);
    path.addPolygon(pts, close);
    points += pts.length;
  }
}

/// The basemap as a flutter_map child layer. Rebuilds with the camera (via
/// [MapCamera.of]) and when [store] finishes loading a file.
class BasemapVectorLayer extends StatefulWidget {
  final bool dayMode;
  final BasemapStore? store;
  const BasemapVectorLayer({super.key, required this.dayMode, this.store});

  @override
  State<BasemapVectorLayer> createState() => _BasemapLayerState();
}

class _BasemapLayerState extends State<BasemapVectorLayer> {
  BasemapScene? _scene;
  Basemap? _sceneMap;
  final _fill = Paint()..style = PaintingStyle.fill;
  final _stroke = Paint()
    ..style = PaintingStyle.stroke
    ..strokeJoin = StrokeJoin.round;

  BasemapStore get _store => widget.store ?? BasemapStore.instance;

  @override
  void initState() {
    super.initState();
    _store.addListener(_onLoaded);
  }

  @override
  void didUpdateWidget(BasemapVectorLayer old) {
    super.didUpdateWidget(old);
    final prev = old.store ?? BasemapStore.instance;
    if (!identical(prev, _store)) {
      prev.removeListener(_onLoaded);
      _store.addListener(_onLoaded);
      _scene = null;
    }
  }

  @override
  void dispose() {
    _store.removeListener(_onLoaded);
    super.dispose();
  }

  void _onLoaded() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    final store = _store;
    store.ensureZoom(camera.zoom);
    final map = store.basemap;
    if (map == null) return const SizedBox.shrink();

    final ww = camera.getWorldWidthAtZoom();
    final origin = camera.pixelOrigin;
    final view = MapViewport.fromPixels(origin.dx, origin.dy, camera.size.width, camera.size.height, ww);
    var scene = _scene;
    if (scene == null || !identical(_sceneMap, map) || !scene.serves(view, camera.zoom)) {
      scene = _scene = BasemapScene.build(map, view, camera.zoom,
          previous: identical(_sceneMap, map) ? scene : null);
      _sceneMap = map;
    }
    return MobileLayerTransformer(
      child: CustomPaint(
        size: camera.size,
        isComplex: true,
        willChange: true,
        painter: _BasemapPainter(scene, view, Palette.of(widget.dayMode), _fill, _stroke),
      ),
    );
  }
}

class _BasemapPainter extends CustomPainter {
  final BasemapScene scene;
  final MapViewport view;
  final Palette pal;
  final Paint fill, stroke;

  _BasemapPainter(this.scene, this.view, this.pal, this.fill, this.stroke);

  Color _colour(BasemapKind k) => switch (k) {
        BasemapKind.land => pal.mapLand,
        BasemapKind.lake => pal.mapLake,
        BasemapKind.river => pal.mapRiver,
        BasemapKind.coastline => pal.mapCoast,
        BasemapKind.border => pal.mapBorder,
      };

  static double _strokePx(BasemapKind k) => switch (k) {
        BasemapKind.coastline => MapTuning.coastStrokePx,
        BasemapKind.border => MapTuning.borderStrokePx,
        _ => MapTuning.riverStrokePx,
      };

  @override
  void paint(Canvas canvas, Size size) {
    if (scene.paths.isEmpty) return;
    canvas.clipRect(Offset.zero & size);
    final w = view.worldWidth;
    final b = scene.bounds;
    final ps = scene.scale;
    final (k0, k1) = view.copiesFor(scene.originX + b.left / ps, scene.originX + b.right / ps);
    for (final kind in Basemap.drawOrder) {
      final path = scene.paths[kind];
      if (path == null) continue;
      final Paint paint;
      if (kind.isPolygon) {
        paint = fill..color = _colour(kind);
      } else {
        paint = stroke
          ..color = _colour(kind)
          ..strokeWidth = _strokePx(kind) * ps / w;
      }
      for (var k = k0; k <= k1; k++) {
        canvas.save();
        // Offsets in double precision before the float transform.
        canvas.translate((scene.originX + k - view.x0) * w, (scene.originY - view.y0) * w);
        canvas.scale(w / ps);
        canvas.drawPath(path, paint);
        canvas.restore();
      }
    }
  }

  @override
  bool shouldRepaint(_BasemapPainter old) =>
      !identical(old.scene, scene) || old.view.x0 != view.x0 || old.view.y0 != view.y0 ||
      old.view.worldWidth != view.worldWidth || old.pal.day != pal.day;
}
