/// Which POI tags (labels) are shown: a deterministic, stable placement.
///
/// Pure Dart (no Flutter) so it is unit-testable on its own; [PoiLayer]
/// feeds it the scene and draws the result.
///
/// Why: tags used to be all-or-nothing — shown while at most N singles were
/// on screen. Near N every pan or pinch flipped the whole set on and off
/// ("blinking"). Now each tag is shown only where it has room, decided:
/// - in scene pixels at a quantized zoom (a fixed step with hysteresis),
///   never in viewport pixels — panning only translates the result;
/// - greedily in a fixed priority order that depends on the points, never on
///   query / iteration / arrival order: tags shown before go first (oldest
///   first), then favourites, then the rest by a hash of (category, row);
/// - against every drawn dot and the tags already placed, with a small gap;
///   a tag must lie inside the scene area, where all its obstacles are known.
/// Uniform scaling keeps disjoint boxes disjoint, so a placement made at one
/// zoom stays overlap-free while the picture is scaled within its band.
library;

import 'dart:typed_data';

import '../config/tuning.dart';

/// Stable key of a POI tag: the category and the row in the UNFILTERED
/// source (filters don't change it). Arithmetic, not shifts: the web's
/// bitwise ops are 32-bit.
int poiLabelKey(int category, int rootRow) => category * 0x100000000 + rootRow;

/// Deterministic pseudo-random rank of [key] (lower = placed first): spreads
/// the tie-break evenly over space instead of favouring low rows. Every
/// intermediate stays below 2^53 (exact on the web).
int poiLabelRank(int key) {
  final row = key % 0x100000000, cat = key ~/ 0x100000000;
  var h = ((row + 1) * 2654435761) % 0x100000000;
  h = (h ^ (cat * 40503 + 0x5bd1e995)) % 0x100000000;
  h = (h * 40503) % 0x100000000;
  return h ^ (h ~/ 0x10000);
}

/// Input of [placePoiLabels], all in scene pixels at the placement zoom.
class PoiLabelProblem {
  /// Every drawn item (dots and bubbles): centre and obstacle radius.
  final Float64List x, y, r;

  /// Items that want a tag (indices into [x]) with their tag [width]s,
  /// stable [keys] ([poiLabelKey]) and [favourite] flags, all parallel.
  final Int32List candidates;
  final Float64List width;
  final List<int> keys;
  final Uint8List favourite;

  /// Tag text height and its horizontal offset from the dot centre.
  final double height, offsetX;

  /// Halo stroke (px): the drawn box grows by half of it on every side.
  final double halo;

  /// Free space kept around a tag.
  final double gap;

  /// Area a tag must lie inside (scene area).
  final double minX, minY, maxX, maxY;

  PoiLabelProblem({
    required this.x,
    required this.y,
    required this.r,
    required this.candidates,
    required this.width,
    required this.keys,
    required this.favourite,
    required this.height,
    required this.offsetX,
    required this.minX,
    required this.minY,
    required this.maxX,
    required this.maxY,
    this.halo = MapTuning.poiLabelHaloPx,
    this.gap = MapTuning.poiLabelGapPx,
  });
}

/// Placed tags: positions into [PoiLabelProblem.candidates], in placement
/// order, and the hysteresis memory to pass to the next placement.
class PoiLabelPlacement {
  final List<int> shown;

  /// Key → generation since which the tag has been shown continuously.
  /// Only shown tags (bounded by [MapTuning.poiMaxLabels]).
  final Map<int, int> since;

  PoiLabelPlacement(this.shown, this.since);
}

/// Places tags (see the library doc). [previous] = [PoiLabelPlacement.since]
/// of the last placement (empty for none); [generation] increases by one per
/// placement. Cost: O(items + candidates · log candidates).
PoiLabelPlacement placePoiLabels(PoiLabelProblem p,
    {Map<int, int> previous = const {}, int generation = 0, int maxLabels = MapTuning.poiMaxLabels}) {
  final n = p.candidates.length;
  // Sort keys precomputed (no map lookups in the comparator): remembered
  // tags by age, then favourites, then the rest; ties by rank, then key.
  const fresh = 0x10000000000; // > any generation, < 2^53
  final prio = List<int>.generate(n, (c) => previous[p.keys[c]] ?? (p.favourite[c] != 0 ? fresh : fresh + 1));
  final ranks = List<int>.generate(n, (c) => poiLabelRank(p.keys[c]));
  final order = List<int>.generate(n, (c) => c)
    ..sort((a, b) {
      var d = prio[a].compareTo(prio[b]);
      if (d != 0) return d;
      d = ranks[a].compareTo(ranks[b]);
      return d != 0 ? d : p.keys[a].compareTo(p.keys[b]);
    });

  final grid = _BoxGrid(p.x.length + n, p.minX, p.minY, p.maxX, p.maxY);
  for (var i = 0; i < p.x.length; i++) {
    final r = p.r[i];
    grid.add(p.x[i] - r, p.y[i] - r, p.x[i] + r, p.y[i] + r, i);
  }
  final shown = <int>[];
  final since = <int, int>{};
  final hh = p.height / 2 + p.halo / 2, g = p.gap;
  for (final c in order) {
    if (shown.length >= maxLabels) break;
    final i = p.candidates[c];
    final x0 = p.x[i] + p.offsetX - p.halo / 2, x1 = p.x[i] + p.offsetX + p.width[c] + p.halo / 2;
    final y0 = p.y[i] - hh, y1 = p.y[i] + hh;
    if (x0 < p.minX || y0 < p.minY || x1 > p.maxX || y1 > p.maxY) continue;
    if (grid.hits(x0 - g, y0 - g, x1 + g, y1 + g, i)) continue;
    grid.add(x0, y0, x1, y1, i);
    shown.add(c);
    since[p.keys[c]] = previous[p.keys[c]] ?? generation;
  }
  return PoiLabelPlacement(shown, since);
}

/// Boxes in a dense uniform grid over the placement area (boxes outside it
/// are clamped to the border cells: tags only live inside it). Each box
/// remembers its owner item, which never collides with itself (a tag with
/// its own dot). Cell lists are linked through flat arrays: no per-cell
/// allocations.
class _BoxGrid {
  final double x0, y0, cell;
  final int cols, rows;
  final Float64List _b;
  final Int32List _owner;
  final Int32List _head; // first link of each cell, -1 = empty
  Int32List _linkBox, _linkNext;
  int _n = 0, _links = 0;

  _BoxGrid._(int capacity, this.x0, this.y0, this.cell, this.cols, this.rows)
      : _b = Float64List(capacity * 4),
        _owner = Int32List(capacity),
        _head = Int32List(cols * rows)..fillRange(0, cols * rows, -1),
        _linkBox = Int32List(capacity * 4 + 16),
        _linkNext = Int32List(capacity * 4 + 16);

  factory _BoxGrid(int capacity, double minX, double minY, double maxX, double maxY) {
    var cell = 64.0;
    int cols() => ((maxX - minX) / cell).floor() + 1;
    int rows() => ((maxY - minY) / cell).floor() + 1;
    while (cols() * rows() > 65536) {
      cell *= 2;
    }
    return _BoxGrid._(capacity, minX, minY, cell, cols(), rows());
  }

  int _gx(double x) => ((x - x0) / cell).floor().clamp(0, cols - 1);
  int _gy(double y) => ((y - y0) / cell).floor().clamp(0, rows - 1);

  void add(double bx0, double by0, double bx1, double by1, int owner) {
    final id = _n++, o = id * 4;
    _b[o] = bx0;
    _b[o + 1] = by0;
    _b[o + 2] = bx1;
    _b[o + 3] = by1;
    _owner[id] = owner;
    final gx1 = _gx(bx1), gy1 = _gy(by1);
    for (var gy = _gy(by0); gy <= gy1; gy++) {
      for (var gx = _gx(bx0); gx <= gx1; gx++) {
        if (_links == _linkBox.length) {
          _linkBox = Int32List(_links * 2)..setRange(0, _links, _linkBox);
          _linkNext = Int32List(_links * 2)..setRange(0, _links, _linkNext);
        }
        final c = gy * cols + gx;
        _linkBox[_links] = id;
        _linkNext[_links] = _head[c];
        _head[c] = _links++;
      }
    }
  }

  bool hits(double bx0, double by0, double bx1, double by1, int owner) {
    final gx1 = _gx(bx1), gy1 = _gy(by1);
    for (var gy = _gy(by0); gy <= gy1; gy++) {
      for (var gx = _gx(bx0); gx <= gx1; gx++) {
        for (var l = _head[gy * cols + gx]; l >= 0; l = _linkNext[l]) {
          final id = _linkBox[l];
          if (_owner[id] == owner) continue;
          final o = id * 4;
          if (_b[o] < bx1 && _b[o + 2] > bx0 && _b[o + 1] < by1 && _b[o + 3] > by0) return true;
        }
      }
    }
    return false;
  }
}

/// Placement zoom step to use at [zoom]: [current] while the zoom stays
/// within half a step plus [MapTuning.poiLabelZoomHysteresis] of it, else
/// the nearest step. Steps are [MapTuning.poiPictureZoomStep] wide.
int poiLabelZoomStep(double zoom, int? current) {
  const step = MapTuning.poiPictureZoomStep;
  if (current != null && (zoom - current * step).abs() <= step / 2 + MapTuning.poiLabelZoomHysteresis) {
    return current;
  }
  return (zoom / step).round();
}
