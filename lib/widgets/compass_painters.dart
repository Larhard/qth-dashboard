import 'dart:math' as math;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import '../theme/palette.dart';
import '../utils/anchor_math.dart';

/// Custom painters for the dashboard's compass / bearing visuals. Each is a pure
/// renderer: it receives everything it draws via its constructor and holds no
/// reference to the screen state. Colours come from the [Palette] constants so the
/// pure-red night rule still holds.

/// Shape of a target marker on the compass ring (S26): POIs and waypoints
/// have different shapes, not only colours — at night every colour is red,
/// and colours alone are hard to tell apart (colour blindness, glare). The
/// same shape is drawn next to the matching dashboard row ([MarkerGlyph]).
///   circle   — dashboard POI (city / port / reference)
///   square   — the second dashboard POI row
///   diamond  — the active nav waypoint
///   triangle — MOB: a warning triangle with a black "!" knocked out of it,
///              so at night (every colour red; MOB only brighter) it never
///              passes for a waypoint (user decision 2026-12-26, replacing
///              the shared waypoint / MOB diamond of 2026-12-24)
/// The index is sent to the native overlay (OverlayGeometry codes): append
/// new shapes, never reorder.
enum MarkerShape { circle, square, diamond, triangle }

/// What a compass-ring marker stands for; fixes its shape and size.
///
/// [poi2] is the second dashboard POI row: a square, so it stays told apart
/// from the first row's circle at night, when every POI is the same red.
enum MarkerKind { poi, poi2, nav, mob }

extension MarkerKindStyle on MarkerKind {
  MarkerShape get shape => switch (this) {
        MarkerKind.poi => MarkerShape.circle,
        MarkerKind.poi2 => MarkerShape.square,
        MarkerKind.nav => MarkerShape.diamond,
        MarkerKind.mob => MarkerShape.triangle,
      };

  /// Size multiplier: waypoints (nav and MOB) share the MOB size.
  double get sizeScale => switch (this) {
        MarkerKind.poi => 1.0,
        MarkerKind.poi2 => 1.0,
        MarkerKind.nav => 1.45,
        MarkerKind.mob => 1.45,
      };
}

/// One target marker on the compass ring.
typedef BearingMarker = ({double bearingDeg, Color color, double sizeScale, MarkerShape shape});

/// Fills [shape] centred on [c] with "radius" [r] (diamond half-diagonal
/// 1.25 r, square half-side 0.9 r, triangle circumradius 1.55 r — the
/// triangle has the diamond's area, so MOB and waypoint look the same size), then strokes [outline] around it when given. The MOB
/// triangle carries a black "!" (black is valid at night).
void paintMarkerShape(Canvas canvas, Offset c, double r, MarkerShape shape, Paint fill, [Paint? outline]) {
  switch (shape) {
    case MarkerShape.circle:
      canvas.drawCircle(c, r, fill);
      if (outline != null) canvas.drawCircle(c, r, outline);
    case MarkerShape.square:
      final rect = Rect.fromCenter(center: c, width: r * 1.8, height: r * 1.8);
      canvas.drawRect(rect, fill);
      if (outline != null) canvas.drawRect(rect, outline);
    case MarkerShape.diamond:
      final d = r * 1.25;
      final path = Path()
        ..moveTo(c.dx, c.dy - d)
        ..lineTo(c.dx + d, c.dy)
        ..lineTo(c.dx, c.dy + d)
        ..lineTo(c.dx - d, c.dy)
        ..close();
      canvas.drawPath(path, fill);
      if (outline != null) canvas.drawPath(path, outline);
    case MarkerShape.triangle:
      final t = r * 1.55; // circumradius (= the diamond's area); centred on the centroid
      final path = Path()
        ..moveTo(c.dx, c.dy - t)
        ..lineTo(c.dx + t * 0.8660, c.dy + t * 0.5)
        ..lineTo(c.dx - t * 0.8660, c.dy + t * 0.5)
        ..close();
      canvas.drawPath(path, fill);
      if (outline != null) canvas.drawPath(path, outline);
      // "!" knocked out in black.
      final ink = Paint()
        ..color = Colors.black
        ..strokeWidth = t * 0.17
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(Offset(c.dx, c.dy - t * 0.42), Offset(c.dx, c.dy + t * 0.02), ink);
      canvas.drawCircle(Offset(c.dx, c.dy + t * 0.25), t * 0.095, Paint()..color = Colors.black);
  }
}

/// Radius of the circle that encloses [shape] drawn by [paintMarkerShape]
/// with "radius" [r] (outline not included).
double markerExtent(MarkerShape shape, double r) => switch (shape) {
      MarkerShape.circle => r,
      MarkerShape.square => r * 0.9 * math.sqrt2,
      MarkerShape.diamond => r * 1.25,
      MarkerShape.triangle => r * 1.55,
    };

/// A marker as drawn: always at its true bearing, at [radius] from the dial
/// centre — the ring, unless it had to move inward to stay clear of a more
/// important marker (user decision 2026-12-26: the direction must stay
/// exact; the distance from the centre carries no meaning).
typedef PlacedMarker = ({BearingMarker marker, double radius});

/// Radial steps tried by [placeMarkers] between the ring and the innermost
/// radius ([markerMinRadiusShare] of the ring).
const markerRadialSteps = 40;

/// How far inward a marker may move, as a share of the ring radius (user
/// request 2026-12-26: near the centre its direction was hard to read; a
/// slight overlap is better).
const markerMinRadiusShare = 0.6;

/// Two markers may overlap by this share of their combined enclosing radii —
/// enough that both shapes and colours stay recognisable (the more important
/// one is painted on top).
const markerOverlapShare = 0.35;

/// Places [markers] at their bearings so each stays recognisable (S26,
/// reworked 2026-12-26). The most important marker (MOB, then largest
/// sizeScale: nav > POI) sits on the ring of radius [ringR]; each next one
/// sits on the ring if it fits, else at the first radius inward (in
/// [markerRadialSteps] steps down to [markerMinRadiusShare] of the ring) that
/// fits — fits = centre distance ≥ (both enclosing radii) × (1 −
/// [markerOverlapShare]) to every placed marker. [gap] (the outline) is
/// added only when there is no overlap at all, i.e. on the ring. If nothing
/// fits (several markers at one bearing on a small dial), the radius in that
/// band with the least overlap. Returned least important first (paint order:
/// MOB ends on top). Pure; a handful of markers — and [BearingRingPainter]
/// still caches the result per marker list.
List<PlacedMarker> placeMarkers(List<BearingMarker> markers, double ringR, double baseR, double gap) {
  // MOB first, then by size (nav > POI); ties keep their order.
  int rank(BearingMarker m) => m.shape == MarkerShape.triangle ? 1 : 0;
  final byPriority = [...markers]
    ..sort((a, b) {
      final r = rank(b) - rank(a);
      return r != 0 ? r : b.sizeScale.compareTo(a.sizeScale);
    });
  final placed = <({BearingMarker marker, double radius, double ext, double x, double y})>[];
  for (final m in byPriority) {
    final ext = markerExtent(m.shape, baseR * m.sizeScale);
    final a = m.bearingDeg * math.pi / 180;
    final sx = math.sin(a), sy = -math.cos(a);
    // Smallest (centre distance − needed distance) to the placed ones; with
    // [share] = 0: clear by [gap]; else the allowed overlap.
    double margin(double r, double share) {
      var worst = double.infinity;
      for (final p in placed) {
        final dx = sx * r - p.x, dy = sy * r - p.y;
        final need = share == 0 ? ext + p.ext + gap : (ext + p.ext) * (1 - share);
        final d = math.sqrt(dx * dx + dy * dy) - need;
        if (d < worst) worst = d;
      }
      return worst;
    }

    var radius = ringR;
    // On the ring: fully clear, or within the allowed overlap.
    var best = margin(ringR, 0) >= 0 ? 0.0 : margin(ringR, markerOverlapShare);
    if (best < 0) {
      final minR = math.min(ringR, math.max(ext, ringR * markerMinRadiusShare));
      for (var i = 1; i <= markerRadialSteps; i++) {
        final r = ringR - (ringR - minR) * i / markerRadialSteps;
        final mg = margin(r, markerOverlapShare);
        if (mg >= 0) {
          radius = r;
          best = mg;
          break;
        }
        if (mg > best + 1e-9) {
          radius = r;
          best = mg;
        }
      }
    }
    placed.add((marker: m, radius: radius, ext: ext, x: sx * radius, y: sy * radius));
  }
  return [for (final p in placed.reversed) (marker: p.marker, radius: p.radius)];
}

/// The marker shape as a small inline icon, placed next to the matching
/// dashboard row's name so ring marker ↔ row is obvious.
class MarkerGlyph extends StatelessWidget {
  final MarkerShape shape;
  final Color color;
  final double size;
  const MarkerGlyph(this.shape, {super.key, required this.color, this.size = 12});

  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: CustomPaint(painter: _GlyphPainter(shape, color)),
      );
}

class _GlyphPainter extends CustomPainter {
  final MarkerShape shape;
  final Color color;
  const _GlyphPainter(this.shape, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    // The same r for every shape (as on the ring): the diamond fills the box,
    // the equal-area triangle pokes ~1 px over its top — same visual size.
    final r = math.min(size.width, size.height) / 2 / 1.25;
    paintMarkerShape(canvas, size.center(Offset.zero), r, shape, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_GlyphPainter old) => old.shape != shape || old.color != color;
}

/// Hold-to-clear progress ring drawn around the MOB / nav waypoint card border.
/// [progress] 0 → 1 fills the rounded-rectangle border clockwise.
class WptBorderPainter extends CustomPainter {
  final double progress;
  final bool dayMode;
  const WptBorderPainter(this.progress, {required this.dayMode});

  static const _trackWidth = 1.5;
  static const _arcWidth = 5.5;
  static const _borderRadius = Radius.circular(6.0);

  @override
  void paint(Canvas canvas, Size size) {
    const inset = _arcWidth / 2 + 1.0;
    final rrect = RRect.fromLTRBR(
        inset, inset, size.width - inset, size.height - inset, _borderRadius);

    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = _trackWidth
        ..color = progress > 0
            ? (dayMode ? kDEmgRing    : kNEmgRing)
            : (dayMode ? kDEmgRingDim : kNEmgRingDim),
    );

    if (progress <= 0) return;

    final path = Path()..addRRect(rrect);
    final metric = path.computeMetrics().first;
    final arc = metric.extractPath(0, metric.length * progress.clamp(0.0, 1.0));

    canvas.drawPath(
      arc,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = _arcWidth
        ..color = dayMode
            ? Color.lerp(kDEmg, kDEmgArc, progress)!
            : Color.lerp(kN2,   kNEmgArc, progress)!
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(WptBorderPainter old) =>
      old.progress != progress || old.dayMode != dayMode;
}

// ── Bearing ring (the dashboard compass dial) ───────────────────────────────
//
// Drawn behind the heading arrows. Glance-readable (S26): a thick ring, the
// cardinal letters sitting ON the ring (knocked out of it, N largest and in
// the north colour), four intercardinal ticks only, and coloured dots at the
// bearing of each POI / waypoint / MOB so "is it ahead, left, right?" reads
// without the numbers.
//
//   arrow mode    : north-up dial (letters fixed), the arrows show the heading.
//   wind-rose mode: the dial rotates (heading up) and a bold index at 12 o'clock
//                   marks the direction you are facing / travelling.
//
// Every size scales with the canvas, so the same painter serves the 96 dp
// portrait dial and the 80 dp landscape one. Letters are laid out once and
// cached ([_label]); wind-rose repaints (compass rate) only re-position them.

class BearingRingPainter extends CustomPainter {
  final double primaryHeading;
  final List<BearingMarker> markers;
  final bool dayMode;
  final bool windRoseMode;
  final double? secondaryBearing; // shown as a dash in wind-rose mode
  final Color secondaryColor;

  /// Which parts to paint: the dial (ring, letters, ticks) and / or the
  /// target markers. Arrow mode paints the markers in a layer above the
  /// heading arrows — a marker moved inward stays visible over them.
  final bool paintDial, paintMarkers;

  BearingRingPainter({
    required this.primaryHeading,
    required this.markers,
    required this.dayMode,
    this.windRoseMode = false,
    this.secondaryBearing,
    this.secondaryColor = kDFg0,
    this.paintDial = true,
    this.paintMarkers = true,
  });

  /// Font size of the N letter for a dial of [s] dp (others are 0.75 of it).
  static double northFontSize(double s) => s * 0.2;

  /// Ring radius for a dial of [s] dp: letters centred on it stay inside.
  static double ringRadius(double s) => s / 2 - northFontSize(s) * 0.62;

  /// Base radius of a target marker for a dial of [s] dp (×sizeScale).
  static double markerRadius(double s) => s * 0.085;

  /// The largest arrow (ArrowWidget size) that clears the letters on the ring.
  static double arrowSize(double s) => (ringRadius(s) - northFontSize(s) * 0.6) * 2 / 0.92;

  static final _labels = <(String, double, int), TextPainter>{};

  static TextPainter _label(String t, double fs, Color c) {
    final key = (t, fs, c.toARGB32());
    final hit = _labels[key];
    if (hit != null) return hit;
    if (_labels.length > 48) _labels.clear();
    return _labels[key] = TextPainter(
      text: TextSpan(text: t, style: TextStyle(fontSize: fs, fontWeight: FontWeight.w900, color: c, height: 1.0)),
      textDirection: TextDirection.ltr,
    )..layout();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final s = math.min(size.width, size.height);
    final cx = size.width / 2;
    final cy = size.height / 2;
    final pal = Palette.of(dayMode);
    final ringR = ringRadius(s);
    final nFs = northFontSize(s);
    final ringW = math.max(2.0, s * 0.035);
    final ringColor = pal.dialRing;
    final rot = windRoseMode ? primaryHeading : 0.0;
    Offset at(double deg, double r) {
      final a = (deg - rot) * _piOver180 - _halfPi;
      return Offset(cx + r * _cos(a), cy + r * _sin(a));
    }

    if (paintDial) _paintDial(canvas, s, cx, cy, pal, ringR, nFs, ringW, ringColor, at);
    if (paintMarkers) _paintMarkers(canvas, s, ringR, at);
  }

  void _paintDial(Canvas canvas, double s, double cx, double cy, Palette pal, double ringR, double nFs, double ringW,
      Color ringColor, Offset Function(double, double) at) {
    // ── Ring + intercardinal ticks ─────────────────────────────────────────
    canvas.drawCircle(Offset(cx, cy), ringR,
        Paint()..color = ringColor..style = PaintingStyle.stroke..strokeWidth = ringW);
    final tick = Paint()
      ..color = ringColor
      ..strokeWidth = math.max(1.5, s * 0.03)
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 4; i++) {
      final b = 45.0 + i * 90;
      canvas.drawLine(at(b, ringR + ringW / 2), at(b, ringR - s * 0.09), tick);
    }

    // ── Cardinal letters on the ring (knocked out of it) ──────────────────
    final knock = Paint()..color = Colors.black;
    for (final (letter, b) in const [('N', 0.0), ('E', 90.0), ('S', 180.0), ('W', 270.0)]) {
      final north = letter == 'N';
      final tp = _label(letter, north ? nFs : nFs * 0.75, north ? pal.dialNorth : ringColor);
      final p = at(b, ringR);
      canvas.drawCircle(p, math.max(tp.width, tp.height) * 0.62, knock);
      tp.paint(canvas, p - Offset(tp.width / 2, tp.height / 2));
    }

    // ── Wind-rose: heading index at 12 o'clock + secondary bearing dash ───
    if (windRoseMode) {
      final idx = pal.textPrimary;
      final t = s * 0.07;
      final top = cy - ringR + nFs * 0.62 + 1;
      canvas.drawPath(
          Path()
            ..moveTo(cx, top)
            ..lineTo(cx - t, top + t * 1.5)
            ..lineTo(cx + t, top + t * 1.5)
            ..close(),
          Paint()..color = idx);
      canvas.drawLine(Offset(cx, top + t * 1.4), Offset(cx, cy - s * 0.04),
          Paint()..color = idx..strokeWidth = math.max(2.0, s * 0.035)..strokeCap = StrokeCap.round);

      final sb = secondaryBearing;
      if (sb != null) {
        canvas.drawLine(at(sb, ringR + ringW), at(sb, ringR - s * 0.14),
            Paint()
              ..color = secondaryColor.withValues(alpha: 0.85)
              ..strokeWidth = math.max(2.5, s * 0.045)
              ..strokeCap = StrokeCap.round);
      }
    }

  }

  void _paintMarkers(Canvas canvas, double s, double ringR, Offset Function(double, double) at) {
    // ── Target markers (on the ring, at their bearing; drawn last = on top)
    // Solid shape per target type + a black outline that separates it from
    // the ring and the letters (black is valid in the pure-red night palette).
    final dotR = markerRadius(s);
    final outlineW = math.max(2.0, s * 0.028);
    final outline = Paint()
      ..color = Colors.black
      ..style = PaintingStyle.stroke
      ..strokeWidth = outlineW;
    // Markers at (nearly) the same bearing would hide each other: the less
    // important ones move inward along their own bearing (the direction stays
    // exact; no leader lines). Least important first.
    final placed = _placed(s, ringR, dotR, outlineW);
    for (final p in placed) {
      final m = p.marker;
      paintMarkerShape(canvas, at(m.bearingDeg, p.radius), dotR * m.sizeScale, m.shape, Paint()..color = m.color, outline);
    }
  }

  // Placement depends only on the marker list and the dial size: computed
  // once per marker update, not per compass-rate repaint. Compared by value:
  // the dashboard builds a new (equal) list on every rebuild.
  static List<BearingMarker>? _cacheFor;
  static double _cacheS = -1;
  static List<PlacedMarker> _cache = const [];

  /// Times the placement was computed (tests).
  static int placements = 0;

  List<PlacedMarker> _placed(double s, double ringR, double dotR, double outlineW) {
    if (_cacheS != s || !(identical(_cacheFor, markers) || listEquals(_cacheFor, markers))) {
      placements++;
      _cacheFor = markers;
      _cacheS = s;
      _cache = placeMarkers(markers, ringR, dotR, outlineW + 1);
    }
    return _cache;
  }

  static const _halfPi    = 1.5707963267948966;
  static const _piOver180 = 0.017453292519943295;
  static double _cos(double a) => math.cos(a);
  static double _sin(double a) => math.sin(a);

  @override
  bool shouldRepaint(BearingRingPainter old) {
    // Arrow mode is north-up: the dial itself does not depend on the heading.
    if (windRoseMode && old.primaryHeading != primaryHeading) return true;
    if (old.dayMode != dayMode) return true;
    if (old.windRoseMode != windRoseMode) return true;
    if (old.secondaryBearing != secondaryBearing) return true;
    if (old.secondaryColor != secondaryColor) return true;
    if (old.paintDial != paintDial || old.paintMarkers != paintMarkers) return true;
    if (old.markers.length != markers.length) return true;
    // Check per-marker bearing and color — bearing changes when user moves.
    for (int i = 0; i < markers.length; i++) {
      if (old.markers[i].bearingDeg != markers[i].bearingDeg) return true;
      if (old.markers[i].color != markers[i].color) return true;
      if (old.markers[i].sizeScale != markers[i].sizeScale) return true;
      if (old.markers[i].shape != markers[i].shape) return true;
    }
    return false;
  }
}

// ── Relative bearing dot ring ─────────────────────────────────────────────────
//
// Drawn around an ArrowWidget in the city / waypoint / MOB cards.
// The arrow shows the ABSOLUTE bearing to the POI; this ring shows the bearing
// RELATIVE to the current heading — at a glance you can see whether the POI is
// ahead (12 o'clock), to the right (3 o'clock), behind (6 o'clock), etc.
//
// The ring shares the same size as the ArrowWidget it wraps; no extra space needed.

class RelativeDotRingPainter extends CustomPainter {
  final double relBearing; // 0 = ahead, 90 = right, 180 = behind, 270 = left
  final Color color;
  final bool dayMode;

  const RelativeDotRingPainter({
    required this.relBearing,
    required this.color,
    required this.dayMode,
  });

  static const _halfPi    = 1.5707963267948966;
  static const _piOver180 = 0.017453292519943295;

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width  / 2;
    final cy = size.height / 2;
    final r  = size.width  / 2 - 3.0; // ring just inside widget bounds

    // Thin reference ring
    canvas.drawCircle(Offset(cx, cy), r,
        Paint()
          ..color = color.withValues(alpha: dayMode ? 0.18 : 0.22)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0);

    // Four small ticks at ahead / right / behind / left
    for (int q = 0; q < 4; q++) {
      final a = q * math.pi / 2 - _halfPi;
      canvas.drawLine(
        Offset(cx + r * math.cos(a), cy + r * math.sin(a)),
        Offset(cx + (r - 3.5) * math.cos(a), cy + (r - 3.5) * math.sin(a)),
        Paint()
          ..color = color.withValues(alpha: dayMode ? 0.28 : 0.33)
          ..strokeWidth = 1.0
          ..strokeCap = StrokeCap.round,
      );
    }

    // Relative-bearing dot
    final angle = relBearing * _piOver180 - _halfPi;
    final dx = cx + r * math.cos(angle);
    final dy = cy + r * math.sin(angle);
    // Glow
    canvas.drawCircle(Offset(dx, dy), 5.0,
        Paint()..color = color.withValues(alpha: 0.28)..style = PaintingStyle.fill);
    // Dot
    canvas.drawCircle(Offset(dx, dy), 3.5,
        Paint()..color = color..style = PaintingStyle.fill);
  }

  @override
  bool shouldRepaint(RelativeDotRingPainter old) =>
      old.relBearing != relBearing ||
      old.color      != color      ||
      old.dayMode    != dayMode;
}

// ── Anchor radius progress ring ───────────────────────────────────────────────
// Drawn inside the anchor card behind the bearing arrow.
// frac = 0 (at anchor) → 1 (at boundary) → >1 (outside — alarm).
class AnchorProgressPainter extends CustomPainter {
  final double frac;
  final Color color;
  final AnchorAlarmLevel level;
  const AnchorProgressPainter(this.frac, this.color, this.level);

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;
    final r  = size.width / 2 - 3.0;

    // Background track ring
    canvas.drawCircle(Offset(cx, cy), r,
        Paint()
          ..color = color.withValues(alpha: 0.15)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4.0);

    // Progress arc — fills clockwise from the top
    if (frac > 0) {
      canvas.drawArc(
        Rect.fromLTWH(cx - r, cy - r, r * 2, r * 2),
        -math.pi / 2,         // start at 12 o'clock
        2 * math.pi * frac.clamp(0.0, 1.0),
        false,
        Paint()
          ..color = color.withValues(alpha: frac >= 1.0 ? 0.9 : 0.7)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4.0
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  @override
  bool shouldRepaint(AnchorProgressPainter old) =>
      old.frac != frac || old.color != color || old.level != level;
}
