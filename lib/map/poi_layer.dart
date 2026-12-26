/// Clustered POIs (cities, ports, ham-radio references) drawn by ONE painter.
///
/// Never one widget per POI: each [PoiSource] has a cached [ClusterIndex]
/// (built once, off the UI thread on phones). On camera change the layer asks
/// every index for the clusters of the viewport grown by
/// [MapTuning.poiQueryPadFraction] and keeps them in a [PoiScene] (unit
/// coordinates). The scene is re-queried only when the cluster grid level
/// changes or the view leaves the padded box; frames in between only project
/// the stored points. Taps are resolved against the same scene
/// ([PoiScene.hitTest]), so what you hit is exactly what is drawn.
///
/// Drawing (P2): the scene's dots, bubbles and counts are recorded ONCE into a
/// `ui.Picture` ([PoiScenePicture]) in pixel coordinates at the recording zoom;
/// each frame only translates / scales that picture (per world copy), like the
/// basemap. It is re-recorded when the scene, day/night, or the zoom bucket
/// ([MapTuning.poiPictureZoomStep]) changes. Labels (tags) are a second
/// picture ([PoiLabelPicture]): each tag is shown only where it has room,
/// placed deterministically at a quantized zoom ([placePoiLabels]), so pans
/// and pinches don't make them blink.
library;

import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart' show MapCamera, MobileLayerTransformer;

import '../config/tuning.dart';
import '../models/activation_log.dart';
import '../models/poi_category.dart';
import '../refdata/poi_cluster.dart';
import '../theme/palette.dart';
import 'map_projection.dart';
import 'poi_activation.dart';
import 'poi_label_placement.dart';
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

  /// A single point the user marked as favourite (drawn with a star).
  final bool favourite;

  /// A single point the user rated "avoid", shown dimmed and struck through
  /// (only with the "All" rating filter; otherwise it is not in the scene).
  final bool avoided;

  const PoiSceneHit(this.source, this.index, this.count, this.lat, this.lon,
      {this.mark = ActivationMark.none, this.favourite = false, this.avoided = false});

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

  /// Rating of a single point: [ratingFavourite], [ratingAvoided], else 0
  /// (clusters 0).
  final Uint8List fav;

  static const ratingFavourite = 1, ratingAvoided = 2;

  PoiScene._(this.area, this.level, this.cellPx, this.sources, this.lat, this.lon, this.x, this.y, this.count,
      this.sourceIx, this.index, this.mark, this.fav);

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
  /// [favourites] / [avoided] (parallel too) give favourite / avoided rows
  /// per source → [fav].
  /// [cellPx] is the cluster grid cell in screen pixels (larger = coarser).
  /// Scenes built and the time spent (µs, total / longest) — benchmarks.
  static int debugBuilds = 0, debugBuildMicros = 0, debugBuildMaxMicros = 0;

  static PoiScene build(List<(PoiSource, ClusterIndex)> data, MapViewport view, double zoom,
      {List<Map<int, ActivationMark>?>? marks,
      List<Set<int>?>? favourites,
      List<Set<int>?>? avoided,
      double cellPx = MapTuning.clusterCellPx}) {
    debugBuilds++;
    final sw = Stopwatch()..start();
    final area = view.padded(MapTuning.poiQueryPadFraction);
    final parts = <List<PointCluster>>[];
    var n = 0;
    // Bubbles of neighbouring grid cells that would overlap are merged
    // (mergeOverlapping): one number per bubble, biggest drawn on top.
    final worldPx = 256 * math.pow(2, zoom).toDouble();
    for (final (_, ix) in data) {
      final q = mergeOverlapping(
          ix.query(
              south: area.south,
              west: area.west,
              north: area.north,
              east: area.east,
              zoom: zoom,
              cellPx: cellPx),
          worldPx: worldPx,
          radiusPx: radiusPx);
      parts.add(q);
      n += q.length;
    }
    final lat = Float64List(n), lon = Float64List(n), x = Float64List(n), y = Float64List(n);
    final count = Int32List(n), src = Int32List(n), index = Int32List(n);
    final mark = Uint8List(n), fav = Uint8List(n);
    var k = 0;
    for (var s = 0; s < parts.length; s++) {
      final m = marks == null || s >= marks.length ? null : marks[s];
      final f = favourites == null || s >= favourites.length ? null : favourites[s];
      final av = avoided == null || s >= avoided.length ? null : avoided[s];
      for (final c in parts[s]) {
        if (m != null && c.count == 1) mark[k] = m[c.index]?.index ?? 0;
        if (f != null && c.count == 1 && f.contains(c.index)) fav[k] = ratingFavourite;
        if (av != null && c.count == 1 && av.contains(c.index)) fav[k] = ratingAvoided;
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
    final us = sw.elapsedMicroseconds;
    debugBuildMicros += us;
    if (us > debugBuildMaxMicros) debugBuildMaxMicros = us;
    return PoiScene._(area, levelFor(zoom, cellPx: cellPx), cellPx, [for (final (s, _) in data) s], lat, lon, x, y, count,
        src, index, mark, fav);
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
        mark: ActivationMark.values[mark[best]],
        favourite: fav[best] == ratingFavourite,
        avoided: fav[best] == ratingAvoided);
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

/// Centre of a favourite's star for a single point drawn at [c]: up and to
/// the right of the dot, overlapping its rim.
Offset favouriteStarCentre(Offset c) {
  const d = MapTuning.poiDotRadiusPx * 0.9 + MapTuning.favouriteStarRadiusPx * 0.6;
  return c + const Offset(d, -d);
}

/// Colour of an avoided POI's dot / ring for its category [color] (a Palette
/// colour): alpha only, so night mode stays pure red.
Color avoidedPoiColor(Color color) => color.withValues(alpha: MapTuning.avoidedAlpha);

/// Draws the strike-through of an avoided single point at [dot] (radius [r])
/// with [stroke] (the category colour, full strength — night: pure red).
void drawAvoidedStrike(Canvas canvas, Offset dot, double r, Paint stroke) {
  final d = r + MapTuning.avoidedStrikeOverhangPx;
  canvas.drawLine(dot + Offset(-d, d), dot + Offset(d, -d), stroke);
}

/// A five-pointed star of outer radius [r] centred on the origin.
Path favouriteStarPath(double r) {
  final p = Path();
  for (var i = 0; i < 10; i++) {
    final rad = i.isEven ? r : r * 0.45;
    final a = -math.pi / 2 + i * math.pi / 5;
    final x = rad * math.cos(a), y = rad * math.sin(a);
    i == 0 ? p.moveTo(x, y) : p.lineTo(x, y);
  }
  return p..close();
}

/// Draws a favourite's star beside the single point at [dot]: [fill] (the
/// category colour — night: pure red) with the [rim] outline (the map
/// background colour), so it reads next to a dot or an activation ring.
void drawFavouriteStar(Canvas canvas, Offset dot, Paint fill, Paint rim, [Path? star]) {
  final path = star ?? favouriteStarPath(MapTuning.favouriteStarRadiusPx);
  final at = favouriteStarCentre(dot);
  canvas.save();
  canvas.translate(at.dx, at.dy);
  canvas.drawPath(path, fill);
  canvas.drawPath(path, rim);
  canvas.restore();
}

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

/// The recorded drawing of one [PoiScene] at one zoom bucket (P2).
///
/// Dots, bubbles, rings and counts are recorded once into [dots], in pixels at
/// the recording world width [scale] relative to the unit point ([ox], [oy]);
/// items are unwrapped to the world copy nearest the scene centre, so the
/// recorded coordinates stay small (float precision at zoom 18). A frame draws
/// the picture under translate + scale for each visible world copy. Labels
/// are a separate [PoiLabelPicture].
class PoiScenePicture {
  final PoiScene scene;
  final bool day;
  final bool halo;
  final int zoomBucket;

  /// World width (px) at recording.
  final double scale;
  final double ox, oy;

  /// Unwrapped unit x of each scene item (parallel to the scene arrays).
  final Float64List ux;

  /// Unit x extent of [dots] (with a margin for the drawn radius).
  final double minX, maxX;
  final ui.Picture dots;

  /// Number of single points in the scene.
  final int singles;

  bool _disposed = false;

  /// Dot recordings made — for tests and benchmarks.
  static int debugDotRecords = 0;

  /// Time spent recording dots (µs, total and the longest one) and the items
  /// of the last recording — benchmarks.
  static int debugDotRecordMicros = 0, debugDotRecordMaxMicros = 0, debugDotRecordItems = 0;

  PoiScenePicture._(this.scene, this.day, this.halo, this.zoomBucket, this.scale, this.ox, this.oy, this.ux,
      this.minX, this.maxX, this.dots, this.singles);

  /// Zoom bucket of [zoom] ([MapTuning.poiPictureZoomStep] wide).
  static int bucketOf(double zoom) => (zoom / MapTuning.poiPictureZoomStep).round();

  /// True when this picture still draws [scene] correctly at [zoom].
  bool serves(PoiScene scene, double zoom, bool day, bool halo) =>
      identical(scene, this.scene) && day == this.day && halo == this.halo && bucketOf(zoom) == zoomBucket;

  /// [record] with a private count-text cache (tests: batched vs per item).
  @visibleForTesting
  static PoiScenePicture recordForTest(PoiScene scene, double zoom, double worldWidth, Palette pal,
          {required bool batched}) =>
      record(scene, zoom, worldWidth, pal, _TextCache(256), halo: true, batched: batched);

  /// Records the dots picture of [scene].
  ///
  /// [batched] (default on the web): plain dots and bubbles — not activated,
  /// favourite or avoided — are drawn per source with ONE `drawRawPoints`
  /// per drawn size (a rim-coloured disc of radius r + ½ under a fill disc
  /// of r − ½: the same dot as fill + 1 px rim), then the count texts; the
  /// marked ones follow one by one, on top. On CanvasKit every `drawCircle`
  /// is a round trip into WASM with a paint converted each time: measured
  /// (audit C, headless Chrome, SOTA+POTA+WWFF+GMA over Europe) ~135 ms per
  /// recording drawn per item, re-recorded at every 0.25 zoom step. Bubble
  /// radii are rounded to ½ px for the grouping. Overlapping dots of one
  /// source then share one outline instead of each drawing its own. The
  /// phone (Skia / Impeller draw calls are cheap there) keeps drawing per
  /// item.
  static PoiScenePicture record(PoiScene scene, double zoom, double worldWidth, Palette pal, _TextCache counts,
      {required bool halo, bool batched = kIsWeb}) {
    debugDotRecords++;
    final sw = Stopwatch()..start();
    final area = scene.area;
    final w = worldWidth;
    final ox = area.x0, oy = area.y0;
    final cx = (area.x0 + area.x1) / 2;
    final n = scene.length;
    final ux = Float64List(n);
    var lo = double.infinity, hi = double.negativeInfinity, maxR = 0.0, singles = 0;
    for (var i = 0; i < n; i++) {
      final x = scene.x[i];
      final u = ux[i] = x + (cx - x).roundToDouble();
      if (u < lo) lo = u;
      if (u > hi) hi = u;
      final r = PoiScene.radiusPx(scene.count[i]);
      if (r > maxR) maxR = r;
      if (scene.count[i] == 1) singles++;
    }
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec);
    final fill = Paint()..style = PaintingStyle.fill;
    final rim = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = pal.mapWater;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = MapTuning.activatedRingStrokePx;
    final countStyle = TextStyle(color: pal.mapClusterText, fontSize: 11, fontWeight: FontWeight.bold, height: 1);
    final strike = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = MapTuning.avoidedStrikeStrokePx
      ..strokeCap = StrokeCap.round;
    Path? star; // built on the first favourite only
    Offset at(int i) => Offset((ux[i] - ox) * w, (scene.y[i] - oy) * w);

    void drawItem(int i) {
      final cnt = scene.count[i];
      final r = PoiScene.radiusPx(cnt);
      final c = at(i);
      final base = pal.poi(scene.sources[scene.sourceIx[i]].category);
      final mark = scene.mark[i];
      final rating = scene.fav[i];
      // Avoided (shown with "All" only): dimmed, then struck through.
      final avoided = rating == PoiScene.ratingAvoided;
      final color = avoided ? avoidedPoiColor(base) : base;
      if (rating == PoiScene.ratingFavourite) {
        star ??= favouriteStarPath(MapTuning.favouriteStarRadiusPx);
        fill.color = color;
        drawFavouriteStar(canvas, c, fill, rim, star);
      }
      if (mark != 0) {
        // Activated: a hollow ring in the category colour (night: the
        // palette's pure red) — strong if recent, faint if long ago.
        ring.color = activationMarkColor(color, ActivationMark.values[mark]);
        canvas.drawCircle(c, r + MapTuning.activatedRingStrokePx / 2, rim);
        canvas.drawCircle(c, r, ring);
      } else {
        fill.color = color;
        canvas.drawCircle(c, r, fill);
        canvas.drawCircle(c, r, rim);
      }
      if (avoided) {
        strike.color = base;
        drawAvoidedStrike(canvas, c, r, strike);
      }
      if (mark != 0) return;
      if (cnt > 1) {
        final tp = counts.get(clusterCountLabel(cnt), countStyle);
        tp.paint(canvas, c - Offset(tp.width / 2, tp.height / 2));
      }
    }

    if (!batched) {
      for (var i = 0; i < n; i++) {
        drawItem(i);
      }
    } else {
      final dots = Paint()..strokeCap = StrokeCap.round;
      var i = 0;
      while (i < n) {
        // Items of one source are contiguous (PoiScene.build).
        final s = scene.sourceIx[i];
        var end = i;
        while (end < n && scene.sourceIx[end] == s) {
          end++;
        }
        // Plain items grouped by drawn radius (½ px steps), in key order.
        final groups = SplayTreeMap<int, List<int>>();
        final marked = <int>[];
        for (var k = i; k < end; k++) {
          if (scene.mark[k] != 0 || scene.fav[k] != 0) {
            marked.add(k);
          } else {
            (groups[(PoiScene.radiusPx(scene.count[k]) * 2).round()] ??= []).add(k);
          }
        }
        final color = pal.poi(scene.sources[s].category);
        groups.forEach((r2, items) {
          final pts = Float32List(items.length * 2);
          for (var j = 0; j < items.length; j++) {
            final c = at(items[j]);
            pts[2 * j] = c.dx;
            pts[2 * j + 1] = c.dy;
          }
          final r = r2 / 2;
          canvas.drawRawPoints(ui.PointMode.points, pts, dots
            ..color = pal.mapWater
            ..strokeWidth = 2 * r + 1);
          canvas.drawRawPoints(ui.PointMode.points, pts, dots
            ..color = color
            ..strokeWidth = 2 * r - 1);
        });
        for (final items in groups.values) {
          for (final k in items) {
            final cnt = scene.count[k];
            if (cnt <= 1) continue;
            final tp = counts.get(clusterCountLabel(cnt), countStyle);
            tp.paint(canvas, at(k) - Offset(tp.width / 2, tp.height / 2));
          }
        }
        marked.forEach(drawItem);
        i = end;
      }
    }
    // Margin: radius + stroke, ×1.2 for the scale drift within a bucket.
    final m = n == 0
        ? 0.0
        : (math.max(maxR, MapTuning.poiDotRadiusPx * 1.9 + MapTuning.favouriteStarRadiusPx * 2) +
                MapTuning.activatedRingStrokePx +
                1) *
            1.2 /
            w;
    final out = PoiScenePicture._(scene, pal.day, halo, bucketOf(zoom), w, ox, oy, ux, n == 0 ? 0 : lo - m,
        n == 0 ? -1 : hi + m, rec.endRecording(), singles);
    final us = sw.elapsedMicroseconds;
    debugDotRecordMicros += us;
    debugDotRecordItems = n;
    if (us > debugDotRecordMaxMicros) debugDotRecordMaxMicros = us;
    return out;
  }

  void paint(Canvas canvas, MapViewport view) {
    if (_disposed) return;
    _drawPictureCopies(canvas, view, dots, ox, oy, scale, minX, maxX);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    dots.dispose();
  }
}

/// Draws [pic] (recorded at world width [scale] relative to the unit point
/// ([ox], [oy])) for every world copy of the unit x range [minX, maxX] in
/// [view].
void _drawPictureCopies(
    Canvas canvas, MapViewport view, ui.Picture pic, double ox, double oy, double scale, double minX, double maxX) {
  if (minX > maxX) return;
  final w = view.worldWidth;
  final (k0, k1) = view.copiesFor(minX, maxX);
  for (var k = k0; k <= k1; k++) {
    canvas.save();
    // Offsets in double precision before the float transform.
    canvas.translate((ox + k - view.x0) * w, (oy - view.y0) * w);
    canvas.scale(w / scale);
    canvas.drawPicture(pic);
    canvas.restore();
  }
}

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

  /// Draw the dark outline under labels. Needed on light raster tiles; on the
  /// dark vector basemap alone it is skipped (half the text draws).
  final bool labelHalo;

  const PoiLayer({
    super.key,
    required this.sources,
    required this.dayMode,
    this.holder,
    this.activation,
    this.clusterCellPx = MapTuning.clusterCellPx,
    this.labelHalo = true,
  });

  @override
  State<PoiLayer> createState() => _PoiLayerState();
}

class _PoiLayerState extends State<PoiLayer> {
  PoiScene? _scene;
  List<Object> _sceneKey = const [];
  PoiScenePicture? _pic;
  final _labels = PoiLabeler();
  ({TextStyle fill, TextStyle halo})? _labelStyles;
  final _counts = _TextCache(2048);
  bool? _cachesDay;
  final _pending = <PoiSource>{};
  final _resolver = PoiActivationResolver();
  // Last drawable state per category: kept on screen while the index of a
  // new view is still building (no flicker when a filter or the "Private"
  // toggle — which swaps the playground base source — changes).
  final _lastReady = <PoiCategory, _Ready>{};
  List<PoiSource> _effective = const [];

  @override
  void dispose() {
    _pic?.dispose();
    _pic = null;
    _labels.dispose();
    _counts.clear();
    super.dispose();
  }

  /// Ready (source, index, marks) triples; kicks off builds for the others
  /// (showing their last ready state meanwhile).
  List<_Ready> _ready() {
    final resolved = _resolver.resolve(widget.sources, widget.activation ?? PoiActivation.none);
    _effective = [for (final r in resolved) r.effective];
    final out = <_Ready>[];
    for (final r in resolved) {
      final s = r.effective;
      var ix = readyClusterIndex(s);
      if (ix == null) {
        // A view of a ready index may be derived in this frame (small or
        // mid-size views, see clusterIndexFor); big ones arrive later.
        clusterIndexFor(s);
        ix = readyClusterIndex(s);
      }
      if (ix != null) {
        releaseReplacedIndex(s);
        final entry = (s, ix, r.marks, r.favourites, r.avoided);
        _lastReady[s.category] = entry;
        out.add(entry);
        continue;
      }
      final stale = _lastReady[s.category];
      if (stale != null) out.add(stale);
      if (_pending.add(s)) {
        clusterIndexFor(s).then((_) {
          _pending.remove(s);
          if (mounted && _effective.contains(s)) setState(() {});
        });
      }
    }
    if (_lastReady.length > widget.sources.length) {
      final shown = {for (final b in widget.sources) b.category};
      _lastReady.removeWhere((c, _) => !shown.contains(c));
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
    final key = [
      for (final (s, ix, m, f, av) in ready) ...[s.category, ix, m ?? _noMarks, f ?? _noMarks, av ?? _noMarks]
    ];
    var scene = _scene;
    final cell = widget.clusterCellPx;
    if (scene == null || !_sameKey(key) || !scene.serves(view, camera.zoom, cellPx: cell)) {
      scene = _scene = PoiScene.build([for (final (s, ix, _, _, _) in ready) (s, ix)], view, camera.zoom,
          marks: [for (final (_, _, m, _, _) in ready) m],
          favourites: [for (final (_, _, _, f, _) in ready) f],
          avoided: [for (final (_, _, _, _, av) in ready) av],
          cellPx: cell);
      _sceneKey = key;
    }
    widget.holder?.scene = scene;
    final pal = Palette.of(widget.dayMode);
    if (_cachesDay != widget.dayMode || _labelStyles == null) {
      _labels.clear();
      _counts.clear();
      _cachesDay = widget.dayMode;
      _labelStyles = poiLabelStyles(pal);
    }
    if (scene.length == 0) {
      _pic?.dispose();
      _pic = null;
      _labels.reset();
      return const SizedBox.shrink();
    }
    var pic = _pic;
    if (pic == null || !pic.serves(scene, camera.zoom, widget.dayMode, widget.labelHalo)) {
      pic?.dispose();
      pic = _pic = PoiScenePicture.record(scene, camera.zoom, ww, pal, _counts, halo: widget.labelHalo);
    }
    PoiLabelPicture? labels;
    if (camera.zoom >= MapTuning.poiLabelMinZoom && pic.singles > 0) {
      labels = _labels.update(scene, camera.zoom, ww, _labelStyles!, halo: widget.labelHalo);
    } else {
      _labels.reset();
    }
    return MobileLayerTransformer(
      child: CustomPaint(
        size: camera.size,
        willChange: true,
        painter: _PoiPainter(pic, labels, view),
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

/// Once a big filtered view ([FilteredPoiSource] — e.g. the playgrounds
/// without the avoided ones, the default rating filter) has its own index,
/// its parent's index is not drawn any more: drop it so the two (≈ 28 bytes
/// per point each) are not resident together (S15). Views of smaller
/// parents (SOTA ≈ 170 k) keep it, so a filter change there stays a
/// same-frame derive. Switching back rebuilds the parent's index in the
/// background while the last drawn state stays on screen.
@visibleForTesting
void releaseReplacedIndex(PoiSource effective, {int minRows = MapTuning.clusterSyncSubsetMaxRows}) {
  if (effective is! FilteredPoiSource) return;
  final parent = effective.root;
  if (parent.length > minRows && readyClusterIndex(parent) != null) releaseClusterIndex(parent);
}

/// A drawable source: (effective source, its index, activation marks,
/// favourite rows, avoided rows).
typedef _Ready = (PoiSource, ClusterIndex, Map<int, ActivationMark>?, Set<int>?, Set<int>?);

/// LRU cache of laid-out text (count bubbles), keyed by the text itself.
class _TextCache {
  final int cap;
  final _map = LinkedHashMap<String, TextPainter>();
  _TextCache(this.cap);

  TextPainter get(String text, TextStyle style) {
    final hit = _map.remove(text);
    if (hit != null) return _map[text] = hit;
    if (_map.length >= cap) _map.remove(_map.keys.first)?.dispose();
    return _map[text] = TextPainter(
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

/// LRU cache for labels: an optional halo and a fill painter per label (same
/// layout). The label text is only computed on a miss.
class _LabelCache {
  final int cap;
  final _map = LinkedHashMap<int, (TextPainter?, TextPainter)>();
  _LabelCache(this.cap);

  (TextPainter?, TextPainter) get(int key, String Function() text, ({TextStyle fill, TextStyle halo}) styles,
      {required bool halo}) {
    final hit = _map.remove(key);
    if (hit != null && (hit.$1 != null || !halo)) return _map[key] = hit;
    if (hit != null) _dispose(hit);
    if (_map.length >= cap) _dispose(_map.remove(_map.keys.first)!);
    final t = text();
    TextPainter lay(TextStyle st) => TextPainter(
          text: TextSpan(text: t, style: st),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
    return _map[key] = (halo ? lay(styles.halo) : null, lay(styles.fill));
  }

  static void _dispose((TextPainter?, TextPainter) e) {
    e.$1?.dispose();
    e.$2.dispose();
  }

  void clear() {
    _map.values.forEach(_dispose);
    _map.clear();
  }
}

class _PoiPainter extends CustomPainter {
  final PoiScenePicture pic;
  final PoiLabelPicture? labels;
  final MapViewport view;

  _PoiPainter(this.pic, this.labels, this.view);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    pic.paint(canvas, view);
    labels?.paint(canvas, view);
  }

  @override
  bool shouldRepaint(_PoiPainter old) =>
      !identical(old.pic, pic) || !identical(old.labels, labels) ||
      old.view.x0 != view.x0 || old.view.y0 != view.y0 || old.view.worldWidth != view.worldWidth;
}

/// The recorded tags of one placement: [placePoiLabels] over one [scene] at
/// one placement zoom step, in pixels at world width [scale] relative to the
/// unit point ([ox], [oy]). Frames only translate / scale it.
class PoiLabelPicture {
  final PoiScene scene;
  final int zoomStep;
  final bool halo;
  final ({TextStyle fill, TextStyle halo}) styles;
  final double scale, ox, oy;

  /// Unit x extent of the tags.
  final double minX, maxX;
  final ui.Picture picture;

  /// [poiLabelKey]s of the shown tags, in placement order — tests.
  final List<int> shownKeys;

  /// Shown tags' boxes in pixels at [scale] (x0, y0, x1, y1 each, parallel to
  /// [shownKeys], halo included) — tests.
  final Float64List boxes;

  bool _disposed = false;

  PoiLabelPicture._(this.scene, this.zoomStep, this.halo, this.styles, this.scale, this.ox, this.oy, this.minX,
      this.maxX, this.picture, this.shownKeys, this.boxes);

  void paint(Canvas canvas, MapViewport view) {
    if (_disposed) return;
    _drawPictureCopies(canvas, view, picture, ox, oy, scale, minX, maxX);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    picture.dispose();
  }
}

/// Places and records POI tags for [PoiLayer] (see poi_label_placement.dart):
/// re-placed only when the scene, the placement zoom step (with hysteresis),
/// the halo or the styles change — never per frame, never on a pan inside
/// the scene. Keeps the hysteresis memory (the shown tags) between
/// placements, and caches tag widths and laid-out text.
class PoiLabeler {
  final _texts = _LabelCache(2048);
  final _charW = HashMap<int, double>();
  final _widths = HashMap<int, double>();
  double? _textH;
  ({TextStyle fill, TextStyle halo})? _measured;
  Map<int, int> _since = const {};
  int _gen = 0;
  PoiLabelPicture? _current;

  /// Placements made and their time (µs, total / longest; recording the
  /// picture included) and the candidates of the last one — tests, benchmarks.
  static int debugPlacements = 0, debugPlaceMicros = 0, debugPlaceMaxMicros = 0, debugLastCandidates = 0;

  /// The tags last returned by any [update] — tests.
  static PoiLabelPicture? debugLastPicture;

  PoiLabelPicture? get current => _current;

  /// The tags for [scene] at [zoom] (camera world width [worldWidth]).
  PoiLabelPicture update(PoiScene scene, double zoom, double worldWidth, ({TextStyle fill, TextStyle halo}) styles,
      {required bool halo}) {
    final cur = _current;
    final step = poiLabelZoomStep(zoom, cur?.zoomStep);
    if (cur != null &&
        identical(cur.scene, scene) &&
        cur.zoomStep == step &&
        cur.halo == halo &&
        identical(cur.styles, styles)) {
      return debugLastPicture = cur;
    }
    debugPlacements++;
    final sw = Stopwatch()..start();
    if (!identical(_measured, styles)) {
      _charW.clear();
      _widths.clear();
      _textH = null;
      _measured = styles;
    }
    final w = worldWidth * math.pow(2, step * MapTuning.poiPictureZoomStep - zoom);
    final area = scene.area;
    final ox = area.x0, oy = area.y0, cx = (area.x0 + area.x1) / 2;
    final n = scene.length;
    final x = Float64List(n), y = Float64List(n), r = Float64List(n);
    var singles = 0;
    for (var i = 0; i < n; i++) {
      final sx = scene.x[i];
      x[i] = (sx + (cx - sx).roundToDouble() - ox) * w;
      y[i] = (scene.y[i] - oy) * w;
      final cnt = scene.count[i];
      r[i] = PoiScene.radiusPx(cnt) + (scene.mark[i] != 0 ? MapTuning.activatedRingStrokePx : 0.5);
      if (cnt == 1) singles++;
    }
    // Singles with a non-empty tag (most playgrounds have no name).
    final cand = Int32List(singles), width = Float64List(singles), fav = Uint8List(singles);
    final keys = List<int>.filled(singles, 0);
    var c = 0;
    for (var i = 0; i < n; i++) {
      if (scene.count[i] != 1) continue;
      final src = scene.sources[scene.sourceIx[i]];
      final key = poiLabelKey(src.category.index, src.rootIndex(scene.index[i]));
      final wd = _widths[key] ??= _measure(src.label(scene.index[i]), styles.fill);
      if (wd <= 0) continue;
      cand[c] = i;
      keys[c] = key;
      fav[c] = scene.fav[i] == PoiScene.ratingFavourite ? 1 : 0;
      width[c] = wd;
      c++;
    }
    if (_widths.length > 65536) _widths.clear();
    const offsetX = MapTuning.poiDotRadiusPx + 3;
    final placed = placePoiLabels(
        PoiLabelProblem(
          x: x,
          y: y,
          r: r,
          candidates: Int32List.sublistView(cand, 0, c),
          width: Float64List.sublistView(width, 0, c),
          keys: keys.sublist(0, c),
          favourite: Uint8List.sublistView(fav, 0, c),
          height: _textH ?? _measureHeight(styles.fill),
          offsetX: offsetX,
          minX: 0,
          minY: 0,
          maxX: (area.x1 - area.x0) * w,
          maxY: (area.y1 - area.y0) * w,
        ),
        previous: _since,
        generation: _gen++);
    _since = placed.since;

    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec);
    var lo = double.infinity, hi = double.negativeInfinity;
    final shownKeys = <int>[];
    final boxes = Float64List(placed.shown.length * 4);
    const hp = MapTuning.poiLabelHaloPx / 2;
    for (final k in placed.shown) {
      final i = cand[k];
      final src = scene.sources[scene.sourceIx[i]];
      final row = scene.index[i];
      final (h, tp) = _texts.get(keys[k], () => src.label(row), styles, halo: halo);
      final at = Offset(x[i] + offsetX, y[i] - tp.height / 2);
      h?.paint(canvas, at);
      tp.paint(canvas, at);
      final b = shownKeys.length * 4;
      boxes[b] = at.dx - hp;
      boxes[b + 1] = at.dy - hp;
      boxes[b + 2] = at.dx + tp.width + hp;
      boxes[b + 3] = at.dy + tp.height + hp;
      shownKeys.add(keys[k]);
      // ×1.2: the picture is scaled by up to ±13 % within its zoom band.
      final u0 = ox + x[i] / w, u1 = u0 + (offsetX + tp.width + hp) * 1.2 / w;
      if (u0 < lo) lo = u0;
      if (u1 > hi) hi = u1;
    }
    cur?.dispose();
    final out = _current = PoiLabelPicture._(scene, step, halo, styles, w, ox, oy, lo, hi, rec.endRecording(),
        shownKeys, boxes);
    final us = sw.elapsedMicroseconds;
    debugPlaceMicros += us;
    if (us > debugPlaceMaxMicros) debugPlaceMaxMicros = us;
    debugLastCandidates = c;
    return debugLastPicture = out;
  }

  /// Width (px) of [text] in [style]: the sum of per-character advances
  /// (each character measured once), +1 px for rounding / kerning; 0 for no
  /// text (no tag).
  double _measure(String text, TextStyle style) {
    if (text.trim().isEmpty) return 0;
    var sum = 1.0;
    for (final rune in text.runes) {
      sum += _charW[rune] ??= () {
        final tp = TextPainter(
            text: TextSpan(text: String.fromCharCode(rune), style: style), textDirection: TextDirection.ltr)
          ..layout();
        final cw = tp.width;
        tp.dispose();
        return cw;
      }();
    }
    return sum;
  }

  double _measureHeight(TextStyle style) {
    final tp = TextPainter(text: TextSpan(text: 'Ag', style: style), textDirection: TextDirection.ltr)..layout();
    final h = _textH = tp.height;
    tp.dispose();
    return h;
  }

  /// Drops the tags and the hysteresis memory (labels hidden).
  void reset() {
    _current?.dispose();
    _current = null;
    _since = const {};
  }

  /// [reset] and drop the text caches (day / night switch).
  void clear() {
    reset();
    _texts.clear();
  }

  void dispose() => clear();
}
