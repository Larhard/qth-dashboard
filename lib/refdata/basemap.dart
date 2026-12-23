/// Compact world basemap (land, coastline, lakes, borders, rivers) bundled with
/// the app so the map works fully offline. Pure Dart (no Flutter, no dart:io):
/// the build tool `tool/fetch_basemap.dart` encodes, the app (Android and web)
/// decodes.
///
/// ## Model
/// A [Basemap] is a list of [BasemapLayer]s. Each layer has a [BasemapKind], a
/// level-of-detail zoom range `[minZoom, maxZoom)` and features. Several
/// decoded files (one per level of detail) are combined with [Basemap.merge];
/// [Basemap.layersFor] then picks the layers for a map zoom, and
/// [BasemapLayer.featuresIn] culls features by their bounding box (and drops
/// features whose own [BasemapFeature.minZoom] is above the map zoom, e.g. small
/// lakes and rivers).
///
/// A feature's coordinates are one interleaved `lon, lat, lon, lat…`
/// [Float32List] split into parts by [BasemapFeature.partStarts]:
/// * polygon kinds — part 0 is the outer ring, the others are holes; rings are
///   implicitly closed (the first point is not repeated at the end);
/// * line kinds — every part is an independent polyline.
///
/// Big polygons are pre-cut into grid cells by the tool ([BasemapLayer.clipped]),
/// so culling stays effective at high zoom; the cut edges are artificial, so a
/// renderer fills polygons without an outline and strokes the [BasemapKind.coastline]
/// layer instead.
///
/// ## Binary format (all integers are unsigned LEB128 varints unless noted;
/// "zz" = zigzag-encoded signed varint)
/// ```
/// "QBM1"                      magic (4 bytes)
/// version                     = 1
/// layerCount
/// per layer:
///   kind      u8   BasemapKind.code
///   minZoom   u8
///   maxZoom   u8   255 = unbounded
///   flags     u8   bit0 = clipped
///   scale          coordinate units per degree (e.g. 10000)
///   featureCount
///   per feature:
///     zz west, zz south     bbox minimum, in units
///     width, height         bbox size, in units
///     minZoom   u8         feature min zoom × 10 (255 = never)
///     partCount, totalPoints
///     per part: pointCount, then pointCount × (zz dLon, zz dLat) — the first
///               point relative to (west, south), the rest to the previous point
/// ```
/// The decoder avoids bit operations on values ≥ 2³¹ so it is exact on the web.
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../config/tuning.dart';

/// What a layer contains. [code] is the stable on-disk value.
enum BasemapKind {
  land(0, true),
  coastline(1, false),
  lake(2, true),
  border(3, false),
  river(4, false);

  const BasemapKind(this.code, this.isPolygon);
  final int code;

  /// Polygons (outer ring + holes) vs. polylines.
  final bool isPolygon;

  static BasemapKind fromCode(int code) => values.firstWhere((k) => k.code == code,
      orElse: () => throw FormatException('basemap: unknown layer kind $code'));
}

/// A geographic box in degrees. If [west] > [east] the box crosses the
/// antimeridian. Longitudes outside ±180 are normalised by [Basemap] queries.
class BasemapBounds {
  final double west, south, east, north;
  const BasemapBounds(this.west, this.south, this.east, this.north);
  static const world = BasemapBounds(-180, -90, 180, 90);

  @override
  String toString() => 'BasemapBounds($west, $south, $east, $north)';
}

class BasemapFeature {
  /// Bounding box in degrees (from the quantized coordinates, so it always
  /// contains every point).
  final double west, south, east, north;

  /// Smallest map zoom at which this feature is worth drawing.
  final double minZoom;

  /// Interleaved `lon, lat` pairs of all parts.
  final Float32List coords;

  /// Point index where each part starts, plus a final entry = total points.
  /// Part `i` spans points `partStarts[i] .. partStarts[i + 1]`.
  final Int32List partStarts;

  BasemapFeature({
    required this.west,
    required this.south,
    required this.east,
    required this.north,
    required this.minZoom,
    required this.coords,
    required this.partStarts,
  });

  int get partCount => partStarts.length - 1;
  int get pointCount => coords.length ~/ 2;

  /// Interleaved `lon, lat` view of part [i] (no copy).
  Float32List part(int i) =>
      Float32List.sublistView(coords, partStarts[i] * 2, partStarts[i + 1] * 2);

  /// Whether the bbox overlaps the longitude range [w, e] (w ≤ e, both within
  /// ±180) and latitude range [s, n].
  bool _overlaps(double w, double s, double e, double n) =>
      west <= e && east >= w && south <= n && north >= s;
}

class BasemapLayer {
  final BasemapKind kind;

  /// Level-of-detail zoom range: the layer is used for `minZoom ≤ z < maxZoom`.
  final int minZoom;
  final int maxZoom; // [unbounded] = no upper limit

  /// Polygons were cut into grid cells by the tool (cut edges are artificial).
  final bool clipped;

  /// Coordinate resolution, units per degree.
  final int scale;

  final List<BasemapFeature> features;

  static const int unbounded = 255;

  BasemapLayer({
    required this.kind,
    required this.minZoom,
    required this.maxZoom,
    required this.features,
    this.clipped = false,
    this.scale = 10000,
  });

  bool coversZoom(double zoom) => zoom >= minZoom && (maxZoom == unbounded || zoom < maxZoom);

  /// Features whose bbox intersects [b] and whose own min zoom is ≤ [zoom], in
  /// stored order. Handles boxes crossing the antimeridian and longitudes beyond
  /// ±180. Uses a coarse grid index built on first call, so a small viewport
  /// only looks at the features of a few cells.
  List<BasemapFeature> featuresIn(BasemapBounds b, double zoom) {
    final ranges = lonRanges(b.west, b.east);
    final s = math.max(-90.0, b.south), n = math.min(90.0, b.north);
    if (s > n || features.isEmpty) return const [];
    final grid = _grid ??= _buildGrid();
    final stamp = ++_queryStamp;
    final seen = _seen!;
    final hits = <int>[];
    final r0 = _row(s), r1 = _row(n);
    for (var i = 0; i < ranges.length; i += 2) {
      final w = ranges[i], e = ranges[i + 1];
      final c0 = _col(w), c1 = _col(e);
      for (var r = r0; r <= r1; r++) {
        for (var c = c0; c <= c1; c++) {
          final cell = grid[r * _cols + c];
          if (cell == null) continue;
          for (var k = 0; k < cell.length; k++) {
            final idx = cell[k];
            if (seen[idx] == stamp) continue;
            final f = features[idx];
            if (f.minZoom <= zoom && f._overlaps(w, s, e, n)) {
              seen[idx] = stamp;
              hits.add(idx);
            }
          }
        }
      }
    }
    hits.sort();
    return [for (final i in hits) features[i]];
  }

  // Grid index: _cellDeg cells, each listing the features whose bbox touches it.
  static const _cellDeg = 5.0;
  static const _cols = 72; // 360 / _cellDeg
  static const _rows = 36; // 180 / _cellDeg
  List<Int32List?>? _grid;
  Int32List? _seen;
  int _queryStamp = 0;

  static int _col(double lon) => ((lon + 180) / _cellDeg).floor().clamp(0, _cols - 1);
  static int _row(double lat) => ((lat + 90) / _cellDeg).floor().clamp(0, _rows - 1);

  List<Int32List?> _buildGrid() {
    final lists = List<List<int>?>.filled(_cols * _rows, null);
    for (var i = 0; i < features.length; i++) {
      final f = features[i];
      final c0 = _col(f.west), c1 = _col(f.east), r0 = _row(f.south), r1 = _row(f.north);
      for (var r = r0; r <= r1; r++) {
        for (var c = c0; c <= c1; c++) {
          (lists[r * _cols + c] ??= <int>[]).add(i);
        }
      }
    }
    _seen = Int32List(features.length);
    return [for (final l in lists) l == null ? null : Int32List.fromList(l)];
  }

  /// Splits a viewport longitude span into one or two `[w, e]` ranges inside
  /// ±180 (flat list `w0, e0[, w1, e1]`).
  static List<double> lonRanges(double west, double east) {
    if (east - west >= 360) return const [-180, 180];
    final w = _normLon(west), e = _normLon(east);
    if (west <= east && w <= e) return [w, e];
    return [w, 180, -180, e]; // crosses the antimeridian
  }

  static double _normLon(double lon) {
    if (lon >= -180 && lon <= 180) return lon;
    final x = (lon + 180) % 360; // Dart % is non-negative for positive divisor
    return x - 180;
  }
}

class Basemap {
  final List<BasemapLayer> layers;
  Basemap(this.layers);

  static const _magic = [0x51, 0x42, 0x4D, 0x31]; // "QBM1"
  static const formatVersion = 1;

  /// Combines several decoded files (e.g. one per level of detail).
  factory Basemap.merge(Iterable<Basemap> parts) =>
      Basemap([for (final p in parts) ...p.layers]);

  /// Layers whose level-of-detail range contains [zoom], sorted bottom-to-top
  /// by [drawOrder].
  List<BasemapLayer> layersFor(double zoom) {
    final out = [for (final l in layers) if (l.coversZoom(zoom)) l];
    out.sort((a, b) => drawOrder.indexOf(a.kind).compareTo(drawOrder.indexOf(b.kind)));
    return out;
  }

  /// Bottom-to-top painting order suggested for the renderer.
  static const drawOrder = [
    BasemapKind.land,
    BasemapKind.lake,
    BasemapKind.river,
    BasemapKind.coastline,
    BasemapKind.border,
  ];

  /// Features of [kind] to draw for viewport [b] at [zoom] (LOD chosen by zoom).
  List<BasemapFeature> featuresIn(BasemapBounds b, double zoom, BasemapKind kind) => [
        for (final l in layers)
          if (l.kind == kind && l.coversZoom(zoom)) ...l.featuresIn(b, zoom),
      ];

  int get featureCount => layers.fold(0, (n, l) => n + l.features.length);
  int get pointCount =>
      layers.fold(0, (n, l) => n + l.features.fold(0, (m, f) => m + f.pointCount));

  // ── decode ────────────────────────────────────────────────────────────────

  static Basemap decode(Uint8List bytes) => (_Decoder(bytes)..run(null)).result;

  /// [decode] for the web, where there are no isolates: the same work cut into
  /// slices of about [sliceMs] (checked every [checkEvery] features), yielding
  /// to the event loop between them, so a big file (world_10m.bin, ≈ 200 ms
  /// of work in a browser) never blocks the page in one long task. The result
  /// is identical to [decode]; format errors are thrown the same way.
  static Future<Basemap> decodeAsync(Uint8List bytes,
      {int sliceMs = PlannerTuning.webWorkSliceMs, int checkEvery = 64}) async {
    final d = _Decoder(bytes, checkEvery: checkEvery);
    final sw = Stopwatch()..start();
    final budgetUs = sliceMs * 1000;
    bool timeUp() => sw.elapsedMicroseconds >= budgetUs;
    while (!d.run(timeUp)) {
      await Future<void>.delayed(Duration.zero);
      sw.reset();
    }
    return d.result;
  }

  static final _empty = BasemapFeature(
      west: 0, south: 0, east: 0, north: 0, minZoom: 0, coords: Float32List(0), partStarts: Int32List(1));
}

// ── encode (build tool / tests) ─────────────────────────────────────────────

/// One feature before quantization: parts of `[lon, lat]` doubles.
class BasemapSourceFeature {
  final List<List<double>> parts; // each part: interleaved lon, lat
  final double minZoom;
  BasemapSourceFeature(this.parts, {this.minZoom = 0});
}

class BasemapSourceLayer {
  final BasemapKind kind;
  final int minZoom, maxZoom;
  final bool clipped;
  final int scale;
  final List<BasemapSourceFeature> features;
  BasemapSourceLayer({
    required this.kind,
    required this.minZoom,
    required this.maxZoom,
    required this.scale,
    required this.features,
    this.clipped = false,
  });
}

/// Encodes [layers] in the format described in the library doc. Coordinates are
/// rounded to the layer's scale; consecutive duplicate points are dropped and
/// parts that degenerate (polygon ring < 3 points, line < 2) are removed; a
/// polygon whose outer ring degenerates is removed whole.
Uint8List encodeBasemap(List<BasemapSourceLayer> layers) {
  final w = _Writer();
  for (final m in Basemap._magic) {
    w.u8(m);
  }
  w.uv(Basemap.formatVersion);
  w.uv(layers.length);
  for (final l in layers) {
    final polygon = l.kind.isPolygon;
    final minPts = polygon ? 3 : 2;
    final feats = <List<Int32List>>[];
    final featZ = <double>[];
    for (final f in l.features) {
      final parts = <Int32List>[];
      for (var pi = 0; pi < f.parts.length; pi++) {
        final q = _quantize(f.parts[pi], l.scale, polygon);
        if (q.length ~/ 2 < minPts) {
          if (polygon && pi == 0) break; // outer ring gone → drop polygon
          continue;
        }
        parts.add(q);
      }
      if (parts.isEmpty) continue;
      feats.add(parts);
      featZ.add(f.minZoom);
    }
    w.u8(l.kind.code);
    w.u8(l.minZoom);
    w.u8(l.maxZoom);
    w.u8(l.clipped ? 1 : 0);
    w.uv(l.scale);
    w.uv(feats.length);
    for (var fi = 0; fi < feats.length; fi++) {
      final parts = feats[fi];
      var x0 = 1 << 30, y0 = 1 << 30, x1 = -(1 << 30), y1 = -(1 << 30);
      for (final p in parts) {
        for (var k = 0; k < p.length; k += 2) {
          x0 = math.min(x0, p[k]);
          x1 = math.max(x1, p[k]);
          y0 = math.min(y0, p[k + 1]);
          y1 = math.max(y1, p[k + 1]);
        }
      }
      w.sv(x0);
      w.sv(y0);
      w.uv(x1 - x0);
      w.uv(y1 - y0);
      final z = featZ[fi];
      w.u8(z.isFinite ? (z * 10).round().clamp(0, 254) : 255);
      w.uv(parts.length);
      w.uv(parts.fold<int>(0, (n, p) => n + p.length ~/ 2));
      for (final p in parts) {
        w.uv(p.length ~/ 2);
        var px = x0, py = y0;
        for (var k = 0; k < p.length; k += 2) {
          w.sv(p[k] - px);
          w.sv(p[k + 1] - py);
          px = p[k];
          py = p[k + 1];
        }
      }
    }
  }
  return w.takeBytes();
}

Int32List _quantize(List<double> pts, int scale, bool ring) {
  final out = <int>[];
  for (var k = 0; k + 1 < pts.length; k += 2) {
    final x = (pts[k] * scale).round(), y = (pts[k + 1] * scale).round();
    final n = out.length;
    if (n >= 2 && out[n - 2] == x && out[n - 1] == y) continue;
    out..add(x)..add(y);
  }
  // Rings are stored open: drop a closing point equal to the first.
  if (ring && out.length >= 4 && out[0] == out[out.length - 2] && out[1] == out[out.length - 1]) {
    out.length -= 2;
  }
  return Int32List.fromList(out);
}

// ── geometry helpers used by the build tool ─────────────────────────────────

/// Douglas–Peucker simplification of an interleaved `lon, lat` list with
/// tolerance [tol] degrees. Endpoints are always kept. For a closed ring
/// (first == last) the ring is split at its farthest point from the start, so
/// it never collapses to a single segment.
List<double> simplifyLine(List<double> pts, double tol) {
  final n = pts.length ~/ 2;
  if (n <= 2 || tol <= 0) return List.of(pts);
  final closed = pts[0] == pts[2 * n - 2] && pts[1] == pts[2 * n - 1];
  final keep = Uint8List(n);
  keep[0] = 1;
  keep[n - 1] = 1;
  void dp(int a, int b) {
    final stack = <int>[a, b];
    while (stack.isNotEmpty) {
      final j = stack.removeLast(), i = stack.removeLast();
      if (j <= i + 1) continue;
      var maxD = -1.0;
      var idx = -1;
      for (var k = i + 1; k < j; k++) {
        final d = _segDist2(pts[2 * k], pts[2 * k + 1], pts[2 * i], pts[2 * i + 1], pts[2 * j], pts[2 * j + 1]);
        if (d > maxD) {
          maxD = d;
          idx = k;
        }
      }
      if (maxD > tol * tol) {
        keep[idx] = 1;
        stack..add(i)..add(idx)..add(idx)..add(j);
      }
    }
  }

  if (closed) {
    // Split at the farthest point from the start so both halves are proper.
    var far = 1;
    var farD = -1.0;
    for (var k = 1; k < n - 1; k++) {
      final dx = pts[2 * k] - pts[0], dy = pts[2 * k + 1] - pts[1];
      final d = dx * dx + dy * dy;
      if (d > farD) {
        farD = d;
        far = k;
      }
    }
    keep[far] = 1;
    dp(0, far);
    dp(far, n - 1);
  } else {
    dp(0, n - 1);
  }
  final out = <double>[];
  for (var k = 0; k < n; k++) {
    if (keep[k] == 1) out..add(pts[2 * k])..add(pts[2 * k + 1]);
  }
  return out;
}

double _segDist2(double px, double py, double ax, double ay, double bx, double by) {
  final dx = bx - ax, dy = by - ay;
  final len2 = dx * dx + dy * dy;
  var t = len2 == 0 ? 0.0 : ((px - ax) * dx + (py - ay) * dy) / len2;
  t = t < 0 ? 0 : (t > 1 ? 1 : t);
  final ex = ax + t * dx - px, ey = ay + t * dy - py;
  return ex * ex + ey * ey;
}

/// Sutherland–Hodgman clip of a ring (interleaved, open or closed) to a box.
/// Returns an open ring (possibly empty). Concave rings may produce zero-width
/// connecting edges along the box sides — harmless for filling.
List<double> clipRing(List<double> ring, double w, double s, double e, double n) {
  var pts = ring;
  // Edge 0: x >= w, 1: x <= e, 2: y >= s, 3: y <= n
  for (var edge = 0; edge < 4 && pts.length >= 6; edge++) {
    bool inside(double x, double y) => switch (edge) {
          0 => x >= w,
          1 => x <= e,
          2 => y >= s,
          _ => y <= n,
        };
    final out = <double>[];
    final cnt = pts.length ~/ 2;
    var px = pts[2 * cnt - 2], py = pts[2 * cnt - 1];
    var pin = inside(px, py);
    for (var k = 0; k < cnt; k++) {
      final cx = pts[2 * k], cy = pts[2 * k + 1];
      final cin = inside(cx, cy);
      if (cin != pin) {
        final double t;
        if (edge < 2) {
          final bound = edge == 0 ? w : e;
          t = (bound - px) / (cx - px);
          out..add(bound)..add(py + t * (cy - py));
        } else {
          final bound = edge == 2 ? s : n;
          t = (bound - py) / (cy - py);
          out..add(px + t * (cx - px))..add(bound);
        }
      }
      if (cin) out..add(cx)..add(cy);
      px = cx;
      py = cy;
      pin = cin;
    }
    pts = out;
  }
  return pts.length >= 6 ? pts : const [];
}

/// Absolute area of an interleaved ring (shoelace, degrees²).
double ringArea(List<double> r) {
  var a = 0.0;
  final n = r.length ~/ 2;
  for (var i = 0, j = n - 1; i < n; j = i++) {
    a += (r[2 * j] * r[2 * i + 1]) - (r[2 * i] * r[2 * j + 1]);
  }
  return a.abs() / 2;
}

/// Cuts a polygon (outer ring + holes) into pieces on a [cell]-degree grid.
/// A polygon that fits in one cell is returned unchanged.
List<List<List<double>>> clipPolygonToGrid(List<List<double>> rings, double cell) {
  final outer = rings.first;
  var x0 = double.infinity, y0 = double.infinity, x1 = -double.infinity, y1 = -double.infinity;
  for (var k = 0; k + 1 < outer.length; k += 2) {
    x0 = math.min(x0, outer[k]);
    x1 = math.max(x1, outer[k]);
    y0 = math.min(y0, outer[k + 1]);
    y1 = math.max(y1, outer[k + 1]);
  }
  final cx0 = (x0 / cell).floor(), cx1 = (x1 / cell).ceil();
  final cy0 = (y0 / cell).floor(), cy1 = (y1 / cell).ceil();
  if (cx1 - cx0 <= 1 && cy1 - cy0 <= 1) return [rings];
  final out = <List<List<double>>>[];
  for (var cy = cy0; cy < cy1; cy++) {
    final s = cy * cell, n = (cy + 1) * cell;
    // Clip to the row first (cheap pre-filter), then to each cell of the row.
    final rowOuter = clipRing(outer, -1e9, s, 1e9, n);
    if (rowOuter.isEmpty) continue;
    final rowHoles = [
      for (final h in rings.skip(1)) clipRing(h, -1e9, s, 1e9, n),
    ].where((h) => h.isNotEmpty).toList();
    for (var cx = cx0; cx < cx1; cx++) {
      final w = cx * cell, e = (cx + 1) * cell;
      final o = clipRing(rowOuter, w, s, e, n);
      if (o.isEmpty || ringArea(o) < 1e-12) continue;
      final piece = <List<double>>[o];
      for (final h in rowHoles) {
        final c = clipRing(h, w, s, e, n);
        if (c.isNotEmpty && ringArea(c) >= 1e-12) piece.add(c);
      }
      out.add(piece);
    }
  }
  return out;
}

/// Splits a polyline into chunks of at most [maxPoints] points (consecutive
/// chunks share their joining point) so each chunk gets a tight bbox.
List<List<double>> chunkLine(List<double> line, int maxPoints) {
  final n = line.length ~/ 2;
  if (n <= maxPoints) return [line];
  final out = <List<double>>[];
  for (var i = 0; i < n - 1; i += maxPoints - 1) {
    final end = math.min(n, i + maxPoints);
    out.add(line.sublist(2 * i, 2 * end));
  }
  return out;
}

// ── manifest ────────────────────────────────────────────────────────────────

/// One bundled basemap file as listed in `assets/basemap/manifest.json`.
typedef BasemapFileInfo = ({String file, int minZoom, int maxZoom, int bytes});

/// Parses the manifest written by the build tool. `maxZoom` 255 = unbounded.
List<BasemapFileInfo> parseBasemapManifest(String json) {
  final m = jsonDecode(json) as Map<String, dynamic>;
  return [
    for (final f in (m['files'] as List).cast<Map<String, dynamic>>())
      (
        file: f['file'] as String,
        minZoom: (f['minZoom'] as num).toInt(),
        maxZoom: (f['maxZoom'] as num).toInt(),
        bytes: (f['bytes'] as num?)?.toInt() ?? 0,
      ),
  ];
}

// ── varint I/O ──────────────────────────────────────────────────────────────

/// Incremental [Basemap.decode]: header, then layer by layer, feature by
/// feature; [run] can stop between features and resume.
class _Decoder {
  _Decoder(Uint8List bytes, {this.checkEvery = 64}) : _r = _Reader(bytes);

  final _Reader _r;
  final int checkEvery;
  final _layers = <BasemapLayer>[];
  int _layerCount = -1; // -1: header not read yet
  // Current layer (while _feats != null).
  List<BasemapFeature>? _feats;
  late BasemapKind _kind;
  late int _minZ, _maxZ, _flags, _scale;
  late double _inv;
  int _fi = 0;
  Basemap? _result;

  Basemap get result => _result!;

  /// Works until done (true) or until [timeUp] — asked every [checkEvery]
  /// features — returns true (false: call again to continue).
  bool run(bool Function()? timeUp) {
    final r = _r;
    if (_layerCount < 0) {
      for (final m in Basemap._magic) {
        if (r.u8() != m) throw const FormatException('basemap: bad magic');
      }
      final version = r.uv();
      if (version != Basemap.formatVersion) throw FormatException('basemap: unsupported version $version');
      _layerCount = r.uv();
    }
    var tick = 0;
    while (true) {
      var feats = _feats;
      if (feats == null) {
        if (_layers.length == _layerCount) break;
        _kind = BasemapKind.fromCode(r.u8());
        _minZ = r.u8();
        _maxZ = r.u8();
        _flags = r.u8();
        _scale = r.uv();
        _inv = 1.0 / _scale;
        feats = _feats = List<BasemapFeature>.filled(r.uv(), Basemap._empty, growable: false);
        _fi = 0;
      }
      final inv = _inv;
      while (_fi < feats.length) {
        final x0 = r.sv(), y0 = r.sv();
        final w = r.uv(), h = r.uv();
        final fz = r.u8();
        final parts = r.uv();
        final totalPts = r.uv();
        final starts = Int32List(parts + 1);
        final coords = Float32List(totalPts * 2);
        var total = 0, o = 0;
        var x = x0, y = y0;
        for (var p = 0; p < parts; p++) {
          starts[p] = total;
          final cnt = r.uv();
          total += cnt;
          if (total > totalPts) throw const FormatException('basemap: point count mismatch');
          x = x0;
          y = y0;
          for (var k = 0; k < cnt; k++) {
            x += r.sv();
            y += r.sv();
            coords[o++] = x * inv;
            coords[o++] = y * inv;
          }
        }
        if (total != totalPts) throw const FormatException('basemap: point count mismatch');
        starts[parts] = total;
        feats[_fi++] = BasemapFeature(
          west: x0 * inv,
          south: y0 * inv,
          east: (x0 + w) * inv,
          north: (y0 + h) * inv,
          minZoom: fz == 255 ? double.infinity : fz / 10,
          coords: coords,
          partStarts: starts,
        );
        // Checked after a feature, so every call makes progress.
        if (timeUp != null && ++tick >= checkEvery) {
          tick = 0;
          if (timeUp()) return false;
        }
      }
      _layers.add(BasemapLayer(
          kind: _kind, minZoom: _minZ, maxZoom: _maxZ, clipped: _flags & 1 != 0, scale: _scale, features: feats));
      _feats = null;
    }
    _result = Basemap(_layers);
    return true;
  }
}

class _Writer {
  final _b = BytesBuilder(copy: false);
  void u8(int v) => _b.addByte(v & 0xFF);
  void uv(int v) {
    assert(v >= 0);
    while (v >= 0x80) {
      _b.addByte((v % 128) | 0x80);
      v ~/= 128;
    }
    _b.addByte(v);
  }

  void sv(int v) => uv(v >= 0 ? v * 2 : -v * 2 - 1);
  Uint8List takeBytes() => _b.takeBytes();
}

class _Reader {
  final Uint8List _d;
  int _p = 0;
  _Reader(this._d);

  int u8() {
    if (_p >= _d.length) throw const FormatException('basemap: truncated');
    return _d[_p++];
  }

  int uv() {
    var result = 0, mul = 1;
    while (true) {
      final b = u8();
      result += (b & 0x7F) * mul;
      if (b < 0x80) return result;
      mul *= 128;
    }
  }

  @pragma('vm:prefer-inline')
  int sv() {
    // Fast path: most deltas fit one byte.
    final p = _p;
    if (p < _d.length) {
      final b = _d[p];
      if (b < 0x80) {
        _p = p + 1;
        return b.isOdd ? -((b + 1) >> 1) : b >> 1;
      }
    }
    final n = uv();
    return n.isOdd ? -((n + 1) ~/ 2) : n ~/ 2;
  }
}
