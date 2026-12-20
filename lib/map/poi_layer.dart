/// Clustered POIs (cities, ports, ham-radio references) drawn by ONE painter.
///
/// Never one widget per POI: each [PoiSource] has a cached [ClusterIndex]
/// (built once, off the UI thread on phones). On camera change the layer asks
/// every index for the clusters of the viewport grown by
/// [MapTuning.queryPadFraction] and keeps them in a [PoiScene] (unit
/// coordinates). The scene is re-queried only when the cluster grid level
/// changes or the view leaves the padded box; frames in between only project
/// the stored points. Taps are resolved against the same scene
/// ([PoiScene.hitTest]), so what you hit is exactly what is drawn.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart' show MapCamera, MobileLayerTransformer;

import '../config/tuning.dart';
import '../models/activation_log.dart';
import '../refdata/poi_cluster.dart';
import '../theme/palette.dart';
import 'map_projection.dart';
import 'poi_activation.dart';
import 'poi_source.dart';

/// What a tap on the POI layer found.
class PoiSceneHit {
  final PoiSource source;

  /// Row in [source] — the point itself for a single, a representative for a cluster.
  final int index;
  final int count;

  /// The point (single) or the cluster centroid.
  final double lat, lon;

  /// How a single point is drawn: activated recently / long ago / not at
  /// all (POIs hidden by the activation filter are not in the scene).
  final ActivationMark mark;

  const PoiSceneHit(this.source, this.index, this.count, this.lat, this.lon,
      {this.mark = ActivationMark.none});

  bool get isCluster => count > 1;

  /// The unfiltered source and its row (differ from [source] / [index] when
  /// the activation filter hides some POIs).
  PoiSource get rootSource => source.root;
  int get rootIndex => source.rootIndex(index);
}

/// Clusters of all sources for one padded viewport at one grid level.
class PoiScene {
  final MapViewport area;
  final int level;

  /// Cluster grid cell (screen px) this scene was built with.
  final double cellPx;
  final List<PoiSource> sources;

  // Parallel arrays, one entry per drawn item (cluster or single), in drawing
  // order (sources in the given order).
  final Float64List lat, lon, x, y;
  final Int32List count, sourceIx, index;

  /// [ActivationMark.index] of each single point (0 = none; clusters 0).
  final Uint8List mark;

  PoiScene._(this.area, this.level, this.cellPx, this.sources, this.lat, this.lon, this.x, this.y, this.count,
      this.sourceIx, this.index, this.mark);

  int get length => count.length;

  /// Cluster grid level at [zoom] for cells of [cellPx] screen pixels.
  static int levelFor(double zoom, {double cellPx = MapTuning.clusterCellPx}) =>
      ClusterIndex.levelFor(zoom, cellPx: cellPx);

  /// True when this scene can still serve [view] at [zoom] (same cell size).
  bool serves(MapViewport view, double zoom, {double cellPx = MapTuning.clusterCellPx}) =>
      cellPx == this.cellPx && levelFor(zoom, cellPx: cellPx) == level && area.contains(view);

  /// Queries each (source, index) pair for [view] grown by the query padding.
  /// [marks] (parallel to [data], entries may be null) gives activated rows per
  /// source; single points among them get their [ActivationMark] in [mark].
  /// [cellPx] is the cluster grid cell in screen pixels (larger = coarser).
  static PoiScene build(List<(PoiSource, ClusterIndex)> data, MapViewport view, double zoom,
      {List<Map<int, ActivationMark>?>? marks, double cellPx = MapTuning.clusterCellPx}) {
    final area = view.padded(MapTuning.queryPadFraction);
    final parts = <List<PointCluster>>[];
    var n = 0;
    for (final (_, ix) in data) {
      final q = ix.query(
          south: area.south,
          west: area.west,
          north: area.north,
          east: area.east,
          zoom: zoom,
          cellPx: cellPx);
      parts.add(q);
      n += q.length;
    }
    final lat = Float64List(n), lon = Float64List(n), x = Float64List(n), y = Float64List(n);
    final count = Int32List(n), src = Int32List(n), index = Int32List(n);
    final mark = Uint8List(n);
    var k = 0;
    for (var s = 0; s < parts.length; s++) {
      final m = marks == null || s >= marks.length ? null : marks[s];
      for (final c in parts[s]) {
        if (m != null && c.count == 1) mark[k] = m[c.index]?.index ?? 0;
        lat[k] = c.lat;
        lon[k] = c.lon;
        x[k] = unitX(c.lon);
        y[k] = unitY(c.lat);
        count[k] = c.count;
        src[k] = s;
        index[k] = c.index;
        k++;
      }
    }
    return PoiScene._(area, levelFor(zoom, cellPx: cellPx), cellPx, [for (final (s, _) in data) s], lat, lon, x, y, count,
        src, index, mark);
  }

  /// Drawn radius (px) of an item with [count] points.
  static double radiusPx(int count) => count <= 1
      ? MapTuning.poiDotRadiusPx
      : MapTuning.clusterMinRadiusPx +
          MapTuning.clusterRadiusPerDecadePx * (math.log(count) / math.ln10 - math.log(2) / math.ln10);

  /// The top-most item under the unit point ([ux], [uy]) within its radius +
  /// [slopPx] at a map of [worldWidth] px; the closest one wins. World copies
  /// are handled (any wrap of [ux] works).
  PoiSceneHit? hitTest(double ux, double uy, double worldWidth, {double slopPx = MapTuning.tapSlopPx}) {
    var best = -1;
    var bestD = double.infinity;
    for (var i = length - 1; i >= 0; i--) {
      final dx = wrapDeltaX(ux, x[i]) * worldWidth;
      final dy = (y[i] - uy) * worldWidth;
      final d = math.sqrt(dx * dx + dy * dy);
      final r = radiusPx(count[i]) + slopPx;
      if (d <= r && d - radiusPx(count[i]) < bestD) {
        bestD = d - radiusPx(count[i]);
        best = i;
      }
    }
    if (best < 0) return null;
    return PoiSceneHit(sources[sourceIx[best]], index[best], count[best], lat[best], lon[best],
        mark: ActivationMark.values[mark[best]]);
  }
}

/// Shared between [PoiLayer] (writes the scene it draws) and the map's tap
/// handler (hit-tests it).
class PoiSceneHolder {
  PoiScene? scene;
}

/// Short count text for a cluster bubble: 7, 85, 999, 1.2k, 12k, 120k.
String clusterCountLabel(int n) {
  if (n < 1000) return '$n';
  if (n < 10000) {
    final s = (n / 1000).toStringAsFixed(1);
    return '${s.endsWith('.0') ? s.substring(0, s.length - 2) : s}k';
  }
  return '${(n / 1000).round()}k';
}

/// Colour of an activated POI's ring / check mark for its category [color]
/// (a Palette colour): full for [ActivationMark.recent], faded for
/// [ActivationMark.old]. Alpha only, so night mode stays pure red. Shared
/// with list rows (phase 2).
Color activationMarkColor(Color color, ActivationMark mark) =>
    mark == ActivationMark.old ? color.withValues(alpha: MapTuning.activatedOldAlpha) : color;

/// Text styles of a POI label: [halo] (an outline stroke in
/// [Palette.mapLabelHalo], painted first) under [fill] ([Palette.mapLabel]),
/// so tags stay readable on light online tiles as well as on the dark
/// basemap. Night: pure red text on a black halo.
({TextStyle fill, TextStyle halo}) poiLabelStyles(Palette p) => (
      fill: TextStyle(color: p.mapLabel, fontSize: 11, height: 1),
      halo: TextStyle(
        fontSize: 11,
        height: 1,
        foreground: Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = MapTuning.poiLabelHaloPx
          ..strokeJoin = StrokeJoin.round
          ..color = p.mapLabelHalo,
      ),
    );

/// The POI layer (a flutter_map child). Rebuilds with the camera and when a
/// cluster index finishes building.
class PoiLayer extends StatefulWidget {
  /// Unfiltered sources (not [FilteredPoiSource]s).
  final List<PoiSource> sources;
  final bool dayMode;
  final PoiSceneHolder? holder;

  /// Activated POIs: hidden from clustering or marked (see [PoiActivation]).
  /// Null = nothing activated.
  final PoiActivation? activation;

  /// Cluster grid cell in screen pixels: [MapTuning.clusterCellPx] on the
  /// phone; the desktop planner passes a coarser one.
  final double clusterCellPx;
  final bool labelHalo;

  const PoiLayer({
    this.labelHalo = true,
    super.key,
    required this.sources,
    required this.dayMode,
    this.holder,
    this.activation,
    this.clusterCellPx = MapTuning.clusterCellPx,
  });

  @override
  State<PoiLayer> createState() => _PoiLayerState();
}

class _PoiLayerState extends State<PoiLayer> {
  PoiScene? _scene;
  List<Object> _sceneKey = const [];
  final _labels = _LabelCache(400);
  ({TextStyle fill, TextStyle halo})? _labelStyles;
  final _counts = _TextCache(300);
  bool? _labelsDay;
  final _pending = <PoiSource>{};
  final _resolver = PoiActivationResolver();
  // Last drawable state per base source: kept on screen while the index of a
  // new filtered view is still building (no flicker when the filter changes).
  final _lastReady = <PoiSource, (PoiSource, ClusterIndex, Map<int, ActivationMark>?)>{};
  List<PoiSource> _effective = const [];
  final _fill = Paint()..style = PaintingStyle.fill;
  final _rim = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1;
  final _ring = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = MapTuning.activatedRingStrokePx;

  @override
  void dispose() {
    _labels.clear();
    _counts.clear();
    super.dispose();
  }

  /// Ready (source, index, marks) triples; kicks off builds for the others
  /// (showing their last ready state meanwhile).
  List<(PoiSource, ClusterIndex, Map<int, ActivationMark>?)> _ready() {
    final resolved = _resolver.resolve(widget.sources, widget.activation ?? PoiActivation.none);
    _effective = [for (final r in resolved) r.effective];
    final out = <(PoiSource, ClusterIndex, Map<int, ActivationMark>?)>[];
    for (final r in resolved) {
      final s = r.effective;
      final ix = readyClusterIndex(s);
      if (ix != null) {
        final entry = (s, ix, r.marks);
        _lastReady[r.base] = entry;
        out.add(entry);
        continue;
      }
      final stale = _lastReady[r.base];
      if (stale != null) out.add(stale);
      if (_pending.add(s)) {
        clusterIndexFor(s).then((_) {
          _pending.remove(s);
          if (mounted && _effective.contains(s)) setState(() {});
        });
      }
    }
    if (_lastReady.length > widget.sources.length) {
      _lastReady.removeWhere((b, _) => !widget.sources.contains(b));
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    final ready = _ready();
    final ww = camera.getWorldWidthAtZoom();
    final origin = camera.pixelOrigin;
    final view = MapViewport.fromPixels(origin.dx, origin.dy, camera.size.width, camera.size.height, ww);
    final key = [for (final (s, ix, m) in ready) ...[s.category, ix, m ?? _noMarks]];
    var scene = _scene;
    final cell = widget.clusterCellPx;
    if (scene == null || !_sameKey(key) || !scene.serves(view, camera.zoom, cellPx: cell)) {
      scene = _scene = PoiScene.build([for (final (s, ix, _) in ready) (s, ix)], view, camera.zoom,
          marks: [for (final (_, _, m) in ready) m], cellPx: cell);
      _sceneKey = key;
    }
    widget.holder?.scene = scene;
    if (_labelsDay != widget.dayMode || _labelStyles == null) {
      _labels.clear();
      _labelsDay = widget.dayMode;
      _labelStyles = poiLabelStyles(Palette.of(widget.dayMode));
    }
    if (scene.length == 0) return const SizedBox.shrink();
    return MobileLayerTransformer(
      child: CustomPaint(
        size: camera.size,
        willChange: true,
        painter: _PoiPainter(
          scene: scene,
          view: view,
          zoom: camera.zoom,
          pal: Palette.of(widget.dayMode),
          fill: _fill,
          rim: _rim,
          ring: _ring,
          labels: _labels,
          labelStyles: _labelStyles!,
          counts: _counts,
        ),
      ),
    );
  }

  bool _sameKey(List<Object> key) {
    if (key.length != _sceneKey.length) return false;
    for (var i = 0; i < key.length; i++) {
      if (!identical(key[i], _sceneKey[i])) return false;
    }
    return true;
  }
}

const Object _noMarks = Object();

/// Small LRU-ish cache of laid-out text (cleared wholesale when full).
class _TextCache {
  final int cap;
  final _map = <Object, TextPainter>{};
  _TextCache(this.cap);

  TextPainter get(Object key, String text, TextStyle style) {
    final hit = _map[key];
    if (hit != null) return hit;
    if (_map.length >= cap) clear();
    return _map[key] = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
  }

  void clear() {
    for (final t in _map.values) {
      t.dispose();
    }
    _map.clear();
  }
}

/// [_TextCache] for labels: a halo and a fill painter per label (same layout).
class _LabelCache {
  final int cap;
  final _map = <Object, (TextPainter, TextPainter)>{};
  _LabelCache(this.cap);

  (TextPainter, TextPainter) get(Object key, String text, ({TextStyle fill, TextStyle halo}) styles) {
    final hit = _map[key];
    if (hit != null) return hit;
    if (_map.length >= cap) clear();
    TextPainter lay(TextStyle st) => TextPainter(
          text: TextSpan(text: text, style: st),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
    return _map[key] = (lay(styles.halo), lay(styles.fill));
  }

  void clear() {
    for (final (h, f) in _map.values) {
      h.dispose();
      f.dispose();
    }
    _map.clear();
  }
}

class _PoiPainter extends CustomPainter {
  final PoiScene scene;
  final MapViewport view;
  final double zoom;
  final Palette pal;
  final Paint fill, rim, ring;
  final _LabelCache labels;
  final ({TextStyle fill, TextStyle halo}) labelStyles;
  final _TextCache counts;

  _PoiPainter({
    required this.scene,
    required this.view,
    required this.zoom,
    required this.pal,
    required this.fill,
    required this.rim,
    required this.ring,
    required this.labels,
    required this.labelStyles,
    required this.counts,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final w = view.worldWidth;
    final rect = Offset.zero & size;
    canvas.clipRect(rect);
    rim.color = pal.mapWater;
    final countStyle = TextStyle(
        color: pal.mapClusterText, fontSize: 11, fontWeight: FontWeight.bold, height: 1);
    var singles = 0;
    for (var i = 0; i < scene.length; i++) {
      final n = scene.count[i];
      final r = PoiScene.radiusPx(n);
      final m = r / w;
      final x = scene.x[i];
      final (k0, k1) = view.copiesFor(x - m, x + m);
      if (k0 > k1) continue;
      final sy = (scene.y[i] - view.y0) * w;
      if (sy < -r || sy > size.height + r) continue;
      final color = pal.poi(scene.sources[scene.sourceIx[i]].category);
      final mark = scene.mark[i];
      if (mark != 0) {
        ring.color = activationMarkColor(color, ActivationMark.values[mark]);
      } else {
        fill.color = color;
      }
      for (var k = k0; k <= k1; k++) {
        final c = Offset((x + k - view.x0) * w, sy);
        if (mark != 0) {
          // Activated: a hollow ring in the category colour (night: the
          // palette's pure red) — strong if recent, faint if long ago.
          canvas.drawCircle(c, r + MapTuning.activatedRingStrokePx / 2, rim);
          canvas.drawCircle(c, r, ring);
          singles++;
          continue;
        }
        canvas.drawCircle(c, r, fill);
        canvas.drawCircle(c, r, rim);
        if (n > 1) {
          final tp = counts.get(n, clusterCountLabel(n), countStyle);
          tp.paint(canvas, c - Offset(tp.width / 2, tp.height / 2));
        } else {
          singles++;
        }
      }
    }
    if (zoom < MapTuning.poiLabelMinZoom || singles > MapTuning.poiMaxLabels) return;
    for (var i = 0; i < scene.length; i++) {
      if (scene.count[i] != 1) continue;
      final x = scene.x[i];
      final (k0, k1) = view.copiesFor(x, x);
      final sy = (scene.y[i] - view.y0) * w;
      if (k0 > k1 || sy < 0 || sy > size.height) continue;
      final src = scene.sources[scene.sourceIx[i]];
      final row = scene.index[i];
      final (halo, tp) = labels.get((src, row), src.label(row), labelStyles);
      for (var k = k0; k <= k1; k++) {
        final at = Offset((x + k - view.x0) * w + MapTuning.poiDotRadiusPx + 3, sy - tp.height / 2);
        halo.paint(canvas, at);
        tp.paint(canvas, at);
      }
    }
  }

  @override
  bool shouldRepaint(_PoiPainter old) =>
      !identical(old.scene, scene) || old.view.x0 != view.x0 || old.view.y0 != view.y0 ||
      old.view.worldWidth != view.worldWidth || old.pal.day != pal.day;
}

class PoiScenePicture { static int debugDotRecords = 0; }
