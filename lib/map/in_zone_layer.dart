/// The zone(s) you are in, highlighted on the map (S24): a thicker outline
/// and a light fill in [Palette.mapZoneInside] (night: pure red) over the
/// pinned zone / the dashboard POI's zone that the last fix is inside of (or
/// at the edge of).
///
/// Web-safe like the rest of `lib/map/`. The phone dashboard publishes what
/// it evaluated ([InZoneHighlight.notifier], set by `InZoneService` on a
/// status change only); the web planner never sets it, so nothing is drawn
/// there. The layer rebuilds its polygons only when that value changes.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';

import '../config/tuning.dart';
import '../theme/palette.dart';
import 'activation_zone.dart';

/// Zones the last fix is inside of / at the edge of.
@immutable
class InZoneHighlight {
  /// Pinned zones (the same shape instances as `PinnedZones.shapes`): drawn
  /// highlighted only while the map draws them (pins shown).
  final List<ActivationZoneShape> pinned;

  /// The dashboard POI's zone (drawn highlighted even when it is neither
  /// selected nor pinned on the map), or null.
  final ActivationZoneShape? current;

  const InZoneHighlight({this.pinned = const [], this.current});

  bool get isEmpty => pinned.isEmpty && current == null;

  static const none = InZoneHighlight();

  /// Published by the phone dashboard; read by [QthMap].
  static final notifier = ValueNotifier<InZoneHighlight>(none);

  /// Fill and outline (exposed for tests).
  static ({Color fill, Color border}) colors(bool dayMode) {
    final base = Palette.of(dayMode).mapZoneInside;
    return (fill: base.withValues(alpha: InZoneTuning.mapFillAlpha), border: base);
  }

  /// The shapes to draw given the pinned shapes the map currently draws.
  List<ActivationZoneShape> drawable(List<ActivationZoneShape> drawnPinned) => [
        for (final s in pinned)
          if (drawnPinned.any((d) => identical(d, s)) && !identical(s, current)) s,
        if (current != null) current!,
      ];
}

/// Draws [InZoneHighlight] (from [listenable]) for the pinned shapes the map
/// draws ([drawnPinned]). Put it above the zones, under the POI markers.
class InZoneHighlightLayer extends StatelessWidget {
  final ValueListenable<InZoneHighlight> listenable;
  final List<ActivationZoneShape> drawnPinned;
  final bool dayMode;
  const InZoneHighlightLayer({super.key, required this.listenable, required this.drawnPinned, required this.dayMode});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<InZoneHighlight>(
        valueListenable: listenable,
        builder: (_, h, __) => h.isEmpty
            ? const SizedBox.shrink()
            : _InZonePolygons(shapes: h.drawable(drawnPinned), dayMode: dayMode),
      );
}

class _InZonePolygons extends StatefulWidget {
  final List<ActivationZoneShape> shapes;
  final bool dayMode;
  const _InZonePolygons({required this.shapes, required this.dayMode});

  @override
  State<_InZonePolygons> createState() => _InZonePolygonsState();
}

class _InZonePolygonsState extends State<_InZonePolygons> {
  late List<Polygon> _polygons = _build();

  @override
  void didUpdateWidget(_InZonePolygons old) {
    super.didUpdateWidget(old);
    if (old.dayMode != widget.dayMode || !_sameShapes(old.shapes, widget.shapes)) _polygons = _build();
  }

  static bool _sameShapes(List<ActivationZoneShape> a, List<ActivationZoneShape> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }

  List<Polygon> _build() {
    final c = InZoneHighlight.colors(widget.dayMode);
    return [
      for (final s in widget.shapes)
        for (final p in s.polygons)
          if (p.outer.length >= 3)
            Polygon(
              points: p.outer,
              holePointsList: p.holes.isEmpty ? null : p.holes,
              color: c.fill,
              borderColor: c.border,
              borderStrokeWidth: InZoneTuning.mapStrokeWidth,
            ),
    ];
  }

  @override
  Widget build(BuildContext context) =>
      _polygons.isEmpty ? const SizedBox.shrink() : IgnorePointer(child: PolygonLayer(polygons: _polygons));
}
