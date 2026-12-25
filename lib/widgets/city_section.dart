import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import '../models/city.dart';
import '../models/poi_hit.dart';
import '../services/in_zone_service.dart';
import '../utils/formatting.dart';
import '../utils/text_fit.dart';
import 'dashboard_vm.dart';
import 'in_zone_badge.dart';
import 'poi_widgets.dart';
import 'compass_painters.dart' show MarkerGlyph, MarkerShape;
import 'rel_bearing_arrow.dart';

/// [second]: the dashboard's second POI row (two lines beside its arrow).
enum CityVariant { portrait, landscape, compact, second }

/// Wraps a dashboard POI section so its ⓘ (details) is easy to hit: the icon
/// stays small in its row (the layout height does not change), and the tap
/// target is a transparent 48 × 48 dp square over the section's top-right
/// corner, where the icon sits (the full row height for the one-line
/// [CityVariant.compact] row, which is shorter than 48 dp).
Widget poiInfoTarget(Widget section, {required VoidCallback onTap, required CityVariant variant}) {
  final compact = variant == CityVariant.compact;
  return Stack(fit: StackFit.passthrough, children: [
    section,
    Positioned(
      top: 0,
      right: 0,
      width: poiInfoTargetSize,
      height: compact ? null : poiInfoTargetSize,
      bottom: compact ? 0 : null,
      child: GestureDetector(
        key: const ValueKey('poiInfoTarget'),
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: const SizedBox.expand(),
      ),
    ),
  ]);
}

/// Minimum touch target (Material) for the ⓘ, dp.
const double poiInfoTargetSize = 48;

/// The ⓘ glyph (tap: [poiInfoTarget]).
Widget poiInfoIcon(double size, Color color) => Padding(
      padding: const EdgeInsets.all(4),
      child: Icon(Icons.info_outline, key: const ValueKey('poiInfoIcon'), size: size, color: color),
    );

/// Nearest city / port section. Gestures match every POI category: TAP copies
/// the coordinates, LONG-PRESS cycles the active categories, ⓘ opens the detail
/// sheet. Three layouts share one widget: full (portrait), landscape, and a
/// one-line compact row (used while anchoring). Colours/data come from the VM.
/// A pinned activation zone you are in shows as a small badge in the first
/// row ([InZoneBadge], S24; tap: its details via [onTapPinnedZone]).
/// [headingListenable]: see `ReferenceSection`.
class CitySection extends StatelessWidget {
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

  const CitySection({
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
  City get _city => hit.city!;

  Widget _info(double size) => poiInfoIcon(size, _subColor);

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

  /// The bearing / distance row (never overflows, never scrolls). With
  /// [emphasis] the bigger digits may not fit beside the tag: the whole row
  /// then scales down (FittedBox). Normally the bearing / distance / tag group
  /// keeps its natural size and the [country] ellipsises; only when the group
  /// alone would leave the country less than [_countryMinWidth] (large text
  /// scale on a narrow phone) does the group scale down to make room.
  Widget _fitRow(List<Widget> fixed, Widget country) {
    if (emphasis) {
      return FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(mainAxisSize: MainAxisSize.min, children: [...fixed, country]));
    }
    return LayoutBuilder(builder: (_, bc) {
      final maxFixed = (bc.maxWidth - _countryMinWidth).clamp(0.0, double.infinity);
      return Row(children: [
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxFixed),
          child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Row(mainAxisSize: MainAxisSize.min, children: fixed)),
        ),
        Flexible(child: country),
      ]);
    });
  }

  /// Room the country keeps beside the bearing / distance group (gap included)
  /// before that group starts to scale down, dp.
  static const double _countryMinWidth = 40;

  /// Pinned zones only (a city has no zone of its own).
  Widget _badge(double fontSize, double maxWidth) => inZone.pinned.isEmpty
      ? const SizedBox.shrink()
      : ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: InZoneBadge(
            summary: InZoneSummary(pinned: inZone.pinned),
            color: _color,
            dayMode: vm.dayMode,
            fontSize: fontSize,
            onTapPinned: onTapPinnedZone,
          ),
        );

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

  Widget _portrait() => Row(children: [
        _arrow(emphasis ? 84 : 60),
        const SizedBox(width: 16),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              // Same shape as this POI's marker on the compass ring.
              Padding(
                padding: const EdgeInsets.only(top: 12, right: 6),
                child: MarkerGlyph(MarkerShape.circle, color: _color, size: 14),
              ),
              Expanded(
                child: LayoutBuilder(builder: (_, bc) {
                  final fs = fitFontSize(_city.name, bc.maxWidth, maxSize: 32, minSize: 18);
                  return Text(_city.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: fs, fontWeight: FontWeight.w700, color: _color));
                }),
              ),
              _badge(11, 112),
              _info(20),
            ]),
            _fitRow([
              Text('${hit.bearingDeg.round()}°',
                  style: TextStyle(
                      fontSize: 22, color: _subColor,
                      fontFeatures: const [FontFeature.tabularFigures()])),
              const SizedBox(width: 18),
              Text(formatDistanceUnit(hit.distKm, vm.speedUnit),
                  key: const ValueKey('poiDistance'),
                  style: TextStyle(
                      fontSize: emphasis ? 30 : 22, color: _color,
                      fontWeight: emphasis ? FontWeight.w800 : FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()])),
              const SizedBox(width: 14),
              PoiTag(hit.category, dayMode: vm.dayMode, fontSize: 10),
              const SizedBox(width: 6),
            ], Text(_city.country,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 14, color: _subColor.withValues(alpha: 0.7),
                    fontFeatures: const [FontFeature.tabularFigures()]))),
            if (_city.vhf.isNotEmpty)
              GestureDetector(
                onTap: () => actions.copy('VHF ${_city.vhf}'),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.radio, size: 14, color: _subColor),
                  const SizedBox(width: 4),
                  Text('VHF ${_city.vhf}',
                      style: TextStyle(
                          fontSize: 16, color: _color,
                          fontWeight: FontWeight.w600, letterSpacing: 1.5)),
                ]),
              ),
            if (_city.callSign.isNotEmpty)
              Text(_city.callSign,
                  style: TextStyle(
                      fontSize: 14, color: _subColor.withValues(alpha: 0.8),
                      letterSpacing: 2.0)),
          ]),
        ),
      ]);

  Widget _landscape() => Row(children: [
        _arrow(emphasis ? 60 : 44),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Padding(
                padding: const EdgeInsets.only(right: 5),
                child: MarkerGlyph(MarkerShape.circle, color: _color, size: 11),
              ),
              Flexible(
                child: LayoutBuilder(builder: (_, bc) {
                  final fs = fitFontSize(_city.name, bc.maxWidth, maxSize: 24, minSize: 10);
                  return Text(_city.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: fs, fontWeight: FontWeight.w700, color: _color));
                }),
              ),
              const SizedBox(width: 6),
              Text(_city.country,
                  style: TextStyle(fontSize: 12, color: _subColor.withValues(alpha: 0.7))),
              _badge(9, 96),
              _info(16),
            ]),
            Row(children: [
              Text('${hit.bearingDeg.round()}°',
                  style: TextStyle(
                      fontSize: 16, color: _subColor,
                      fontFeatures: const [FontFeature.tabularFigures()])),
              const SizedBox(width: 10),
              Text(formatDistanceUnit(hit.distKm, vm.speedUnit),
                  style: TextStyle(
                      fontSize: emphasis ? 21 : 16, color: _color,
                      fontWeight: emphasis ? FontWeight.w800 : FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()])),
              const SizedBox(width: 8),
              PoiTag(hit.category, dayMode: vm.dayMode, fontSize: 9),
            ]),
          ]),
        ),
      ]);

  // One-line row used while anchoring (mirrors the nav-waypoint compact row),
  // and, scaled, the second POI row (with its marker glyph and tag).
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
          PoiTag(hit.category, dayMode: vm.dayMode, fontSize: 8 * k),
          SizedBox(width: 6 * k),
        ],
        Expanded(child: Text(_city.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: fs, color: _color, fontWeight: FontWeight.w600))),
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
                child: Text(_city.name,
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
