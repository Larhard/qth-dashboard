/// Navigation overlays: own position (accuracy disc + heading arrow),
/// waypoints, the active target with a line from the position, MOB points and
/// the anchor swing circle. One painter; all data comes in as plain values —
/// the map never subscribes to GPS or compass itself.
library;

import 'dart:math' as math;

import 'package:flutter/material.dart' show Colors;
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart' show MapCamera, MobileLayerTransformer;
import 'package:latlong2/latlong.dart' show LatLng;

import '../config/tuning.dart';
import '../models/waypoint.dart';
import '../theme/palette.dart';
import '../widgets/compass_painters.dart' show MarkerShape, markerExtent, paintMarkerShape;
import 'map_projection.dart';

/// Anchor swing circle: centre + alarm radius in metres.
class AnchorCircle {
  final LatLng center;
  final double radiusM;
  const AnchorCircle(this.center, this.radiusM);

  @override
  bool operator ==(Object other) =>
      other is AnchorCircle && other.center == center && other.radiusM == radiusM;
  @override
  int get hashCode => Object.hash(center, radiusM);
}

/// Everything the nav layer draws. Pass a new instance when anything changes
/// (a GPS fix, a waypoint edit); the layer repaints only then or on camera moves.
class NavOverlay {
  /// Own position (null = no fix yet → nothing drawn for it).
  final LatLng? position;

  /// Heading / course, degrees true (null = no arrow).
  final double? headingDeg;

  /// GPS horizontal accuracy, metres (null/0 = no disc).
  final double? accuracyM;

  /// All waypoints to show; MOB waypoints ([Waypoint.isEmergency]) are drawn
  /// in the emergency colour.
  final List<Waypoint> waypoints;

  /// The active navigation target (also drawn if not in [waypoints]).
  final Waypoint? target;

  final AnchorCircle? anchor;

  const NavOverlay({
    this.position,
    this.headingDeg,
    this.accuracyM,
    this.waypoints = const [],
    this.target,
    this.anchor,
  });

  bool get isEmpty => position == null && waypoints.isEmpty && target == null && anchor == null;

  /// Waypoints to draw, target included once.
  List<Waypoint> get allWaypoints {
    final t = target;
    if (t == null || waypoints.any((w) => w.id == t.id)) return waypoints;
    return [...waypoints, t];
  }
}

/// Map waypoint markers use the compass shapes (user request 2026-12-26: an
/// orange disc read as a playground): a waypoint is a diamond, a MOB the
/// warning triangle with "!", both with a black outline — the same as on
/// the dashboard dial and the overlay.
MarkerShape waypointShape(Waypoint w) => w.isEmergency ? MarkerShape.triangle : MarkerShape.diamond;

/// Shape "radius" of a waypoint marker ([paintMarkerShape]).
const double waypointShapeR = 8;

/// Radius (px) of the circle around a waypoint marker (taps, label offset).
double waypointRadiusPx(Waypoint w) => markerExtent(waypointShape(w), waypointShapeR);

/// Index (in [waypoints]) of the waypoint marker under the unit point
/// ([ux], [uy]) at a map of [worldWidth] px — the closest within its radius +
/// [slopPx] — or null. Later waypoints win ties (they are drawn on top).
int? hitWaypointIndex(List<Waypoint> waypoints, double ux, double uy, double worldWidth,
    {double slopPx = MapTuning.tapSlopPx}) {
  int? best;
  var bestD = double.infinity;
  for (var i = waypoints.length - 1; i >= 0; i--) {
    final w = waypoints[i];
    final dx = wrapDeltaX(ux, unitX(w.lon)) * worldWidth;
    final dy = (unitY(w.lat) - uy) * worldWidth;
    final d = math.sqrt(dx * dx + dy * dy);
    if (d <= waypointRadiusPx(w) + slopPx && d < bestD) {
      bestD = d;
      best = i;
    }
  }
  return best;
}

/// The nav overlays as a flutter_map child layer.
class NavLayer extends StatefulWidget {
  final NavOverlay nav;
  final bool dayMode;
  const NavLayer({super.key, required this.nav, required this.dayMode});

  @override
  State<NavLayer> createState() => _NavLayerState();
}

class _NavLayerState extends State<NavLayer> {
  final _labels = <String, TextPainter>{};
  bool? _labelsDay;
  final _fill = Paint()..style = PaintingStyle.fill;
  final _stroke = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;

  @override
  void dispose() {
    _clearLabels();
    super.dispose();
  }

  void _clearLabels() {
    for (final t in _labels.values) {
      t.dispose();
    }
    _labels.clear();
  }

  TextPainter _label(Waypoint w, Palette p) {
    if (_labelsDay != p.day) {
      _clearLabels();
      _labelsDay = p.day;
    }
    final key = '${w.id}\u0000${w.name}\u0000${w.isEmergency}';
    return _labels[key] ??= TextPainter(
      text: TextSpan(
          text: w.name,
          style: TextStyle(
              color: w.isEmergency ? p.emergency : p.mapLabel,
              fontSize: 12,
              fontWeight: w.isEmergency ? FontWeight.bold : FontWeight.normal,
              height: 1)),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.nav.isEmpty) return const SizedBox.shrink();
    final camera = MapCamera.of(context);
    final ww = camera.getWorldWidthAtZoom();
    final o = camera.pixelOrigin;
    final view = MapViewport.fromPixels(o.dx, o.dy, camera.size.width, camera.size.height, ww);
    final wps = widget.nav.allWaypoints;
    if (_labels.length > 200) _clearLabels();
    final p = Palette.of(widget.dayMode);
    return MobileLayerTransformer(
      child: CustomPaint(
        size: camera.size,
        willChange: true,
        painter: _NavPainter(widget.nav, wps, view, p, _fill, _stroke, (w) => _label(w, p)),
      ),
    );
  }
}

final _outline = Paint()
  ..color = Colors.black
  ..style = PaintingStyle.stroke
  ..strokeWidth = 2
  ..strokeJoin = StrokeJoin.miter;

class _NavPainter extends CustomPainter {
  final NavOverlay nav;
  final List<Waypoint> wps;
  final MapViewport view;
  final Palette pal;
  final Paint fill, stroke;
  final TextPainter Function(Waypoint) label;

  _NavPainter(this.nav, this.wps, this.view, this.pal, this.fill, this.stroke, this.label);

  double get _w => view.worldWidth;
  double get _cx => (view.x0 + view.x1) / 2;

  /// Screen offset of a point, using the world copy nearest the view centre.
  Offset _px(double lat, double lon) {
    final x = unitX(lon);
    final k = (_cx - x).roundToDouble();
    return Offset((x + k - view.x0) * _w, (unitY(lat) - view.y0) * _w);
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    final anchor = nav.anchor;
    if (anchor != null) {
      final c = _px(anchor.center.latitude, anchor.center.longitude);
      final r = anchor.radiusM * pixelsPerMetre(anchor.center.latitude, _w);
      stroke
        ..color = pal.mapAnchor
        ..strokeWidth = MapTuning.anchorStrokePx;
      canvas.drawCircle(c, r, stroke);
      fill.color = pal.mapAnchor;
      canvas.drawCircle(c, 3, fill);
    }

    final pos = nav.position;
    final target = nav.target;
    Offset? posPx;
    if (pos != null) posPx = _px(pos.latitude, pos.longitude);

    // Line from the position to the active target (straight on the chart).
    if (posPx != null && target != null) {
      final tx = unitX(target.lon);
      final px = unitX(pos!.longitude);
      final t = Offset(posPx.dx + wrapDeltaX(px, tx) * _w, (unitY(target.lat) - view.y0) * _w);
      stroke
        ..color = target.isEmergency ? pal.emergency : pal.mapRoute
        ..strokeWidth = MapTuning.routeStrokePx;
      canvas.drawLine(posPx, t, stroke);
    }

    for (final w in wps) {
      final c = _px(w.lat, w.lon);
      final r = waypointRadiusPx(w);
      if (c.dx < -100 || c.dy < -100 || c.dx > size.width + 100 || c.dy > size.height + 100) continue;
      final isTarget = target != null && w.id == target.id;
      final col = w.isEmergency ? pal.emergency : (isTarget ? pal.mapRoute : pal.mapWaypoint);
      // The compass shapes with a black outline; the colour tells the active
      // target from the other waypoints.
      fill.color = col;
      paintMarkerShape(canvas, c, waypointShapeR, waypointShape(w), fill, _outline);
      final tp = label(w);
      tp.paint(canvas, Offset(c.dx + r + 4, c.dy - tp.height / 2));
    }

    if (pos != null && posPx != null) {
      final acc = nav.accuracyM;
      if (acc != null && acc > 0) {
        fill.color = pal.mapAccuracy;
        canvas.drawCircle(posPx, acc * pixelsPerMetre(pos.latitude, _w), fill);
      }
      final h = nav.headingDeg;
      if (h != null && h.isFinite) {
        final a = h * math.pi / 180;
        final dir = Offset(math.sin(a), -math.cos(a));
        final side = Offset(-dir.dy, dir.dx);
        final tip = posPx + dir * 20;
        final arrow = Path()
          ..moveTo(tip.dx, tip.dy)
          ..lineTo(posPx.dx + side.dx * 7 + dir.dx * 4, posPx.dy + side.dy * 7 + dir.dy * 4)
          ..lineTo(posPx.dx - side.dx * 7 + dir.dx * 4, posPx.dy - side.dy * 7 + dir.dy * 4)
          ..close();
        fill.color = pal.mapPosition;
        canvas.drawPath(arrow, fill);
      }
      fill.color = pal.mapPosition;
      canvas.drawCircle(posPx, 6, fill);
      stroke
        ..color = pal.mapWater
        ..strokeWidth = 2;
      canvas.drawCircle(posPx, 6, stroke);
    }
  }

  @override
  bool shouldRepaint(_NavPainter old) =>
      !identical(old.nav, nav) || old.view.x0 != view.x0 || old.view.y0 != view.y0 ||
      old.view.worldWidth != view.worldWidth || old.pal.day != pal.day;
}
