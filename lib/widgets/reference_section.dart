import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../models/poi_hit.dart';
import '../services/in_zone_service.dart';
import '../utils/formatting.dart';
import 'city_section.dart' show CityVariant, poiInfoIcon, poiInfoTarget;
import 'dashboard_vm.dart';
import 'in_zone_badge.dart';
import 'poi_widgets.dart';
import 'compass_painters.dart' show MarkerGlyph, MarkerShape;
import 'rel_bearing_arrow.dart';

/// Nearest amateur-radio reference (SOTA, POTA, WWFF…) on the dashboard.
///
/// Gestures (same for every POI category): TAP copies the reference's
/// coordinates (paste into Google Maps / a hiking map), LONG-PRESS cycles the
/// active categories, the ⓘ button opens the detail sheet with the full rules.
///
/// In-zone badge (S24, [InZoneBadge]) in the first row, next to the code:
/// "IN ZONE" / "EDGE" for this reference, a pinned zone you are in otherwise;
/// tap = the details (this reference, or the pinned one via [onTapPinnedZone]).
/// [headingListenable]: when given, the bearing arrow follows it (the section
/// itself need not rebuild on compass ticks); else [DashboardVm.heading].
class ReferenceSection extends StatelessWidget {
  final PoiHit hit;
  final DashboardVm vm;
  final DashboardActions actions;
  final CityVariant variant;
  final InZoneSummary inZone;
  final void Function(InZoneEntry entry)? onTapPinnedZone;
  final ValueListenable<double>? headingListenable;

  /// Driving layout (S26): a modestly larger arrow (×1.4) and bigger distance
  /// digits; the layout is otherwise the same.
  final bool emphasis;

  /// The second dashboard POI row (Settings → Dashboard): its own colours
  /// ([DashboardVm.poi2Color]), a square marker glyph, the category tag, and
  /// long-press cycles the second row ([DashboardActions.cycleSecondPoi]).
  /// Drawn as [CityVariant.second] (or the one-line [CityVariant.compact]
  /// row while anchoring).
  final bool secondary;

  /// Size factor of [CityVariant.compact] (1 = the anchoring row) and
  /// [CityVariant.second] (1 = portrait).
  final double compactScale;

  const ReferenceSection({
    super.key,
    required this.hit,
    required this.vm,
    required this.actions,
    required this.variant,
    this.inZone = InZoneSummary.none,
    this.onTapPinnedZone,
    this.headingListenable,
    this.emphasis = false,
    this.secondary = false,
    this.compactScale = 1,
  });

  Color get _color => secondary ? vm.poi2Color : vm.poiColor;
  Color get _subColor => secondary ? vm.poi2SubColor : vm.poiSubColor;

  Widget _arrow(double size) {
    Widget arrow(double heading) => RelBearingArrow(
        bearingDeg: hit.bearingDeg, heading: heading, color: _color, size: size, dayMode: vm.dayMode);
    final l = headingListenable;
    // Its own layer: a compass tick repaints the arrow, not the row's text.
    return RepaintBoundary(
        child: l == null
            ? arrow(vm.heading)
            : ValueListenableBuilder<double>(valueListenable: l, builder: (_, h, __) => arrow(h)));
  }

  /// The in-zone badge, at most [maxWidth] wide; nothing when not in a zone.
  Widget _badge(double fontSize, double maxWidth) => inZone.isEmpty
      ? const SizedBox.shrink()
      : ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: InZoneBadge(
            summary: inZone,
            color: _color,
            dayMode: vm.dayMode,
            fontSize: fontSize,
            onTapCurrent: () => actions.showPoiDetails(hit),
            onTapPinned: onTapPinnedZone,
          ),
        );

  Widget _info(double size) => poiInfoIcon(size, _subColor);

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: () => actions.copy(hit.coordsText),
        onLongPress: secondary ? actions.cycleSecondPoi : actions.cyclePoi,
        behavior: HitTestBehavior.opaque,
        child: poiInfoTarget(
          switch (variant) {
            CityVariant.portrait => _portrait(),
            CityVariant.landscape => _landscape(),
            CityVariant.compact => _compact(),
            CityVariant.second => _second(),
          },
          onTap: () => actions.showPoiDetails(hit),
          variant: variant,
        ),
      );

  /// The reference code and the in-zone badge, sharing the row's free width.
  /// The code is never truncated ("PL-0910", not "PL-09…"): it gets at least
  /// its width at [minSize] (the badge, which scales down, gives way first,
  /// down to half its width),
  /// is drawn at the largest size up to [maxSize] that fits, and below
  /// [minSize] scales down rather than ellipsize.
  Widget _refAndBadge(double maxSize, double minSize, double badgeFont, double badgeMax) =>
      LayoutBuilder(builder: (context, bc) {
        final ref = hit.ref!.ref;
        final style = TextStyle(fontSize: maxSize, fontWeight: FontWeight.w800, color: _color, letterSpacing: 0.5);
        final text = Text(ref, maxLines: 1, softWrap: false, style: style);
        final code = FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: text);
        if (inZone.isEmpty) return Align(alignment: Alignment.centerLeft, child: code);
        final tp = TextPainter(
          text: TextSpan(text: ref, style: DefaultTextStyle.of(context).style.merge(style.copyWith(fontSize: minSize))),
          textDirection: TextDirection.ltr,
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        )..layout();
        final refMin = tp.width + 1;
        tp.dispose();
        // The badge keeps at least half its width even then (it scales down
        // and stays tappable; the code then scales below [minSize] rather
        // than lose the in-zone cue).
        final badgeMin = badgeMax / 2;
        final room = (bc.maxWidth - refMin).clamp(badgeMin, badgeMax).toDouble();
        return Row(children: [
          Expanded(child: Align(alignment: Alignment.centerLeft, child: code)),
          _badge(badgeFont, room),
        ]);
      });

  // With [emphasis] the row scales down as a whole instead (bigger digits).
  Widget _distRow(double fs) => emphasis
      ? FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(mainAxisSize: MainAxisSize.min, children: _distChildren(fs)))
      : Row(children: _distChildren(fs));

  List<Widget> _distChildren(double fs) => [
        Text('${hit.bearingDeg.round()}°',
            style: TextStyle(fontSize: fs, color: _subColor,
                fontFeatures: const [FontFeature.tabularFigures()])),
        SizedBox(width: fs * 0.8),
        Text(formatDistanceUnit(hit.distKm, vm.speedUnit),
            key: const ValueKey('poiDistance'),
            style: TextStyle(
                fontSize: emphasis ? fs * 1.35 : fs, color: _color,
                fontWeight: emphasis ? FontWeight.w800 : FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()])),
        if (hit.ref!.altM > 0) ...[
          SizedBox(width: fs * 0.8),
          if (emphasis)
            Text(formatAlt(hit.ref!.altM.toDouble(), vm.speedUnit),
                maxLines: 1, style: TextStyle(fontSize: fs * 0.75, color: _subColor))
          else
            Flexible(
              child: Text(formatAlt(hit.ref!.altM.toDouble(), vm.speedUnit),
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: fs * 0.75, color: _subColor)),
            ),
        ],
      ];

  Widget _portrait() => Row(children: [
        _arrow(emphasis ? 84 : 60),
        const SizedBox(width: 16),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              // Same shape as this POI's marker on the compass ring.
              MarkerGlyph(MarkerShape.circle, color: _color, size: 14),
              const SizedBox(width: 6),
              PoiTag(hit.category, dayMode: vm.dayMode, fontSize: 11),
              const SizedBox(width: 8),
              Expanded(child: _refAndBadge(30, 16, 11, 112)),
              _info(20),
            ]),
            Text(hit.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: _subColor)),
            _distRow(20),
            const SizedBox(height: 2),
            RefRuleChips(hit: hit, dayMode: vm.dayMode, fontSize: 14, position: vm.position),
          ]),
        ),
      ]);

  Widget _landscape() => Row(children: [
        _arrow(emphasis ? 60 : 44),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              MarkerGlyph(MarkerShape.circle, color: _color, size: 11),
              const SizedBox(width: 5),
              PoiTag(hit.category, dayMode: vm.dayMode, fontSize: 9),
              const SizedBox(width: 6),
              Expanded(child: _refAndBadge(20, 10, 9, 96)),
              _info(16),
            ]),
            Text(hit.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: _subColor)),
            _distRow(15),
            RefRuleChips(hit: hit, dayMode: vm.dayMode, fontSize: 11, position: vm.position),
          ]),
        ),
      ]);

  // One-line row used while anchoring, and, scaled, the second POI row (with
  // its marker glyph).
  Widget _compact() {
    final k = compactScale, fs = 12 * k;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 3 * k),
      child: Row(children: [
        _arrow(22 * k),
        SizedBox(width: 6 * k),
        if (secondary) ...[
          MarkerGlyph(MarkerShape.square, color: _color, size: 10 * k),
          SizedBox(width: 5 * k),
        ],
        PoiTag(hit.category, dayMode: vm.dayMode, fontSize: 8 * k),
        SizedBox(width: 6 * k),
        Expanded(
          child: Text(hit.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: fs, color: _color, fontWeight: FontWeight.w600)),
        ),
        _badge(8 * k, 84),
        Text('${hit.bearingDeg.round()}°',
            style: TextStyle(fontSize: fs, color: _subColor,
                fontFeatures: const [FontFeature.tabularFigures()])),
        SizedBox(width: 6 * k),
        Text(formatDistanceUnit(hit.distKm, vm.speedUnit),
            key: secondary ? const ValueKey('poi2Distance') : null,
            style: TextStyle(fontSize: fs, color: _color,
                fontWeight: secondary ? FontWeight.w700 : null,
                fontFeatures: const [FontFeature.tabularFigures()])),
        _info(14 * k),
      ]),
    );
  }

  // The second POI row (not anchoring): two lines beside the arrow — marker
  // glyph, tag, the name across the row's width and ⓘ; then bearing and the
  // distance — so the name never starves on a narrow phone.
  Widget _second() {
    final k = compactScale;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 2 * k),
      child: Row(children: [
        _arrow(40 * k),
        SizedBox(width: 10 * k),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
              MarkerGlyph(MarkerShape.square, color: _color, size: 11 * k),
              SizedBox(width: 5 * k),
              PoiTag(hit.category, dayMode: vm.dayMode, fontSize: 9 * k),
              SizedBox(width: 6 * k),
              Expanded(
                child: Text(hit.label,
                    key: const ValueKey('poi2Name'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 16 * k, fontWeight: FontWeight.w700, color: _color)),
              ),
              _info(16 * k),
            ]),
            Row(children: [
              Text('${hit.bearingDeg.round()}°',
                  style: TextStyle(fontSize: 15 * k, color: _subColor,
                      fontFeatures: const [FontFeature.tabularFigures()])),
              SizedBox(width: 12 * k),
              Text(formatDistanceUnit(hit.distKm, vm.speedUnit),
                  key: const ValueKey('poi2Distance'),
                  style: TextStyle(fontSize: 19 * k, color: _color, fontWeight: FontWeight.w800,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ]),
          ]),
        ),
      ]),
    );
  }
}
