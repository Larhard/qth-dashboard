/// Which tiles to preload around a view (pure Dart; no Flutter).
///
/// The user's rule (2026-12-23): `process(visible, radius = 4) { selected :=
/// visible including radius; preload(selected); process(parents(selected),
/// ceil(radius / 2)); }` — each step one zoom level down:
///   • z:      the visible tiles plus a [TileCacheTuning.preloadRadius] ring;
///   • z − 1:  the parents of that set plus a ring of 2;
///   • z − 2 … z0: the parents of the level above plus a ring of
///     ceil(previous / 2), never below [TileCacheTuning.preloadMinRing] (1).
/// Never a higher zoom than the viewed one. x wraps around the antimeridian,
/// y is clamped to the map; a level whose set is wider than the world takes
/// the whole row once.
///
/// Every level is a rectangle (the view is one; rings and parents keep it
/// one), so the plan is a few integer bounds per level; only [PreloadPlan.tiles]
/// lists tiles. Size: a 3 × 5-tile phone view at z14 → 143 at z (128 beyond
/// the visible), 428–465 below; ~0.2 ms to list and sort on a PC.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../../config/tuning.dart';

/// Inclusive tile bounds at zoom [z]. [x0]..[x1] may run past the world's
/// edges (unwrapped, as a view across the antimeridian gives them).
class TileRect {
  final int z, x0, y0, x1, y1;
  const TileRect(this.z, this.x0, this.y0, this.x1, this.y1);

  int get width => x1 - x0 + 1;
  int get height => y1 - y0 + 1;

  bool contains(int x, int y) => x >= x0 && x <= x1 && y >= y0 && y <= y1;

  @override
  bool operator ==(Object other) =>
      other is TileRect && other.z == z && other.x0 == x0 && other.y0 == y0 && other.x1 == x1 && other.y1 == y1;
  @override
  int get hashCode => Object.hash(z, x0, y0, x1, y1);
  @override
  String toString() => 'TileRect(z$z, x $x0..$x1, y $y0..$y1)';
}

/// One tile address (zoom, wrapped x, y) — no source: one plan per provider.
typedef TileZxy = (int z, int x, int y);

/// The wanted set of one view, level by level from the viewed zoom down.
class PreloadPlan {
  /// The visible tiles (at the viewed zoom), as given.
  final TileRect visible;

  /// The selected rectangle per level: [levels].first is the viewed zoom,
  /// then one per lower zoom (y clamped; x unwrapped, or the whole row).
  final List<TileRect> levels;

  /// Wanted tiles per level, wrapped and deduplicated, in fetch order:
  /// nearest the view's centre first. The viewed level leaves out the
  /// visible tiles (flutter_map loads those). Tiles outside [inBounds] are
  /// left out.
  final List<List<TileZxy>> perLevel;

  const PreloadPlan._(this.visible, this.levels, this.perLevel);

  /// Every wanted tile in priority order: the ring at the viewed zoom
  /// (nearest the centre first), then z − 1, z − 2 … z0.
  Iterable<TileZxy> get tiles => perLevel.expand((l) => l);

  /// Number of wanted tiles at each level, the visible ones included
  /// (before [inBounds] filtering) — the estimate's counts.
  List<int> get wantedCounts => [
        for (var i = 0; i < levels.length; i++) _wrappedCount(levels[i]),
      ];

  static int _wrappedCount(TileRect r) => math.min(r.width, 1 << r.z) * r.height;
}

/// The wanted set around [visible] (see the library comment). [inBounds]
/// (optional) drops tiles a layer never has (a source's coverage).
/// [minZoom]: the lowest level planned (a layer's minNativeZoom).
PreloadPlan preloadPlan(
  TileRect visible, {
  int radius = TileCacheTuning.preloadRadius,
  int minRing = TileCacheTuning.preloadMinRing,
  int minZoom = 0,
  bool Function(int z, int x, int y)? inBounds,
}) {
  final levels = <TileRect>[];
  final perLevel = <List<TileZxy>>[];
  // The view's centre in tile units at the viewed zoom.
  final cx = (visible.x0 + visible.x1 + 1) / 2, cy = (visible.y0 + visible.y1 + 1) / 2;
  var rect = visible;
  var ring = math.max(radius, 0);
  for (var z = visible.z; z >= math.max(minZoom, 0); z--) {
    final n = 1 << z;
    var sel = TileRect(z, rect.x0 - ring, math.max(0, rect.y0 - ring), rect.x1 + ring, math.min(n - 1, rect.y1 + ring));
    if (sel.width >= n) sel = TileRect(z, 0, sel.y0, n - 1, sel.y1);
    levels.add(sel);
    final scale = 1 / (1 << (visible.z - z));
    final lcx = cx * scale, lcy = cy * scale;
    // A row narrower than the world never meets itself mod n, so the
    // wrapped tiles are distinct without a set.
    final w = sel.width, h = sel.height;
    final dist = Float64List(w * h);
    final ids = <int>[];
    for (var j = 0; j < h; j++) {
      final y = sel.y0 + j;
      final dy = y + 0.5 - lcy;
      for (var i = 0; i < w; i++) {
        final x = sel.x0 + i;
        final wx = x % n; // Dart's % is never negative for a positive n
        if (z == visible.z && _shows(visible, wx, y, n)) continue;
        if (inBounds != null && !inBounds(z, wx, y)) continue;
        final dx = x + 0.5 - lcx;
        final id = j * w + i;
        dist[id] = dx * dx + dy * dy;
        ids.add(id);
      }
    }
    // Nearest first; ties by row, then column (ids are row-major).
    ids.sort((a, b) {
      final c = dist[a].compareTo(dist[b]);
      return c != 0 ? c : a - b;
    });
    perLevel.add([for (final id in ids) (z, (sel.x0 + id % w) % n, sel.y0 + id ~/ w)]);
    // Parents of the selection (floor division: >> on negative x too).
    rect = TileRect(z - 1, sel.x0 >> 1, sel.y0 >> 1, sel.x1 >> 1, sel.y1 >> 1);
    ring = math.max(minRing, (ring + 1) ~/ 2);
  }
  return PreloadPlan._(visible, levels, perLevel);
}

/// Whether the (possibly unwrapped) view [v] shows the wrapped tile (x, y).
bool _shows(TileRect v, int x, int y, int n) =>
    y >= v.y0 && y <= v.y1 && (v.width >= n || (x - v.x0) % n < v.width);
