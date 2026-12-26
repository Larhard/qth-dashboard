import 'package:flutter/material.dart';
import '../config/tuning.dart' show DisplayTuning;
import '../services/waypoint_service.dart';
import '../settings/display_settings.dart';
import '../theme/palette.dart';
import '../utils/coordinate_utils.dart';
import '../utils/formatting.dart';
import '../utils/geo_utils.dart';
import '../utils/mgrs_utils.dart';
import 'compass_painters.dart';
import 'dashboard_vm.dart';
import 'rel_bearing_arrow.dart';

String _locStr(double lat, double lon, LocatorType t) =>
    t == LocatorType.maidenhead ? maidenhead(lat, lon) : mgrs(lat, lon);

/// Bearing arrow that follows the live heading on its own (compass ticks
/// rebuild the arrow, not the card).
Widget _relArrow(DashboardVm vm, double bearingDeg, Color color, double size) => vm.withHeading(
    (h) => RelBearingArrow(bearingDeg: bearingDeg, heading: h, color: color, size: size, dayMode: vm.dayMode));

/// The small dim "hold 3 s to clear" hint on the MOB / nav cards: a tap does
/// nothing there (§5.8 deliberate gesture), so say what does.
/// Sizes shared by the nav-waypoint card and the MOB card, so the two
/// waypoints look alike (dial, name, figures, hint, padding — user report
/// 2026-12-26: they looked like different sizes). They differ by colour,
/// marker shape and MOB's extra position block only.
class _WptMetrics {
  final double arrow, name, data, hint, gap;
  final EdgeInsets padding;
  const _WptMetrics._(this.arrow, this.name, this.data, this.hint, this.gap, this.padding);
  static const portrait = _WptMetrics._(56, 18, 22, 10, 12, EdgeInsets.fromLTRB(12, 8, 12, 8));
  static const landscape = _WptMetrics._(42, 14, 17, 9, 10, EdgeInsets.fromLTRB(10, 5, 10, 5));
  static _WptMetrics of(bool landscape) => landscape ? _WptMetrics.landscape : _WptMetrics.portrait;

  TextStyle nameStyle(Color c) => TextStyle(fontSize: name, fontWeight: FontWeight.w800, color: c, letterSpacing: 1.2);
  TextStyle bearingStyle(Color c) =>
      TextStyle(fontSize: data, color: c, fontFeatures: const [FontFeature.tabularFigures()]);
  TextStyle distStyle(Color c, {double scale = 1, bool emphasis = false}) => TextStyle(
      fontSize: data * scale,
      color: c,
      fontWeight: emphasis ? FontWeight.w800 : FontWeight.w600,
      fontFeatures: const [FontFeature.tabularFigures()]);
}

Widget _holdHint(Palette pal, double fontSize) => Text(
      'hold ${DisplayTuning.holdToClearMs ~/ 1000} s to clear',
      key: const ValueKey('holdToClearHint'),
      maxLines: 1,
      overflow: TextOverflow.fade,
      softWrap: false,
      style: TextStyle(fontSize: fontSize, color: pal.textDim, letterSpacing: 0.3),
    );

/// Compact one-line nav-waypoint row (shown while anchoring): arrow + name +
/// bearing + distance. Long-press opens the Waypoints screen.
class NavWaypointCompact extends StatelessWidget {
  final DashboardVm vm;
  final DashboardActions actions;
  const NavWaypointCompact({super.key, required this.vm, required this.actions});

  @override
  Widget build(BuildContext context) {
    final nav = WaypointService.instance.active;
    if (nav == null) return const SizedBox.shrink();
    final pos = vm.position;
    final b = bearing(pos.latitude, pos.longitude, nav.lat, nav.lon);
    final d = haversineKm(pos.latitude, pos.longitude, nav.lat, nav.lon);
    final navColor = Palette.of(vm.dayMode).nav;
    return GestureDetector(
      onLongPress: actions.openWaypoints,
      behavior: HitTestBehavior.opaque,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(children: [
          _relArrow(vm, b, navColor, 22),
          const SizedBox(width: 6),
          Expanded(child: Text(nav.name,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: navColor, fontWeight: FontWeight.w600))),
          Text('${b.round()}°',
              style: TextStyle(fontSize: 12, color: navColor.withValues(alpha: 0.7),
                  fontFeatures: const [FontFeature.tabularFigures()])),
          const SizedBox(width: 6),
          Text(formatDistanceUnit(d, vm.speedUnit),
              style: TextStyle(fontSize: 12, color: navColor,
                  fontFeatures: const [FontFeature.tabularFigures()])),
        ]),
      ),
    );
  }
}

/// Full nav-waypoint card with the hold-to-deactivate border ring (targets nav).
class NavWaypointCard extends StatelessWidget {
  final DashboardVm vm;
  final DashboardActions actions;
  final bool landscape;

  /// Driving layout (S26): modestly larger arrow (×1.4) and distance digits.
  final bool emphasis;
  const NavWaypointCard(
      {super.key, required this.vm, required this.actions, required this.landscape, this.emphasis = false});

  @override
  Widget build(BuildContext context) {
    final wp = WaypointService.instance.active;
    if (wp == null) return const SizedBox.shrink();
    final pal = Palette.of(vm.dayMode);
    final pos = vm.position;
    final b = bearing(pos.latitude, pos.longitude, wp.lat, wp.lon);
    final d = haversineKm(pos.latitude, pos.longitude, wp.lat, wp.lon);
    final navColor = pal.nav;
    final navSub = pal.navLabel;
    // The name is the row's identity: as bright as the POI / MOB names at
    // night (kN1), not the sub-text red.
    final navName = pal.pick(kDNavL, kN1);
    final m = _WptMetrics.of(landscape);
    final arrowSz = m.arrow * (emphasis ? 1.4 : 1);
    return Padding(
      padding: const EdgeInsets.all(3),
      child: Listener(
        onPointerDown: (_) => actions.startClear(WptHoldTarget.nav),
        onPointerUp: (_) => actions.cancelClear(),
        onPointerCancel: (_) => actions.cancelClear(),
        child: CustomPaint(
          painter: WptBorderPainter(
              vm.holdTarget == WptHoldTarget.nav ? vm.clearProgress : 0.0,
              dayMode: vm.dayMode),
          child: Padding(
            padding: m.padding,
            child: Row(children: [
              _relArrow(vm, b, navColor, arrowSz),
              SizedBox(width: m.gap),
              Expanded(child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    // Same shape as the nav marker on the compass ring.
                    MarkerGlyph(MarkerKind.nav.shape, color: navColor, size: m.name * 0.8),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(wp.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: m.nameStyle(navName)),
                    ),
                    const SizedBox(width: 8),
                    _holdHint(pal, m.hint),
                  ]),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text('${b.round()}°', style: m.bearingStyle(navSub)),
                      SizedBox(width: m.gap),
                      Text(formatDistanceUnit(d, vm.speedUnit),
                          key: const ValueKey('navDistance'),
                          style: m.distStyle(navColor, scale: emphasis ? 1.35 : 1, emphasis: emphasis)),
                    ]),
                  ),
                ],
              )),
            ]),
          ),
        ),
      ),
    );
  }
}

/// MOB section pinned to the bottom: the emergency-waypoint card (with
/// hold-to-clear) when one is set, otherwise the big MOB drop button.
class MobSection extends StatelessWidget {
  final DashboardVm vm;
  final DashboardActions actions;
  final bool portrait;
  const MobSection({super.key, required this.vm, required this.actions, required this.portrait});

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(vm.dayMode);
    final mob = WaypointService.instance.emergency;
    if (mob == null) {
      return SizedBox(
        width: double.infinity,
        height: portrait ? 80 : 62,
        child: ElevatedButton(
          key: const ValueKey('mobButton'),
          onPressed: actions.addMob,
          // Night: brightest red text + border on the dark red card fill
          // (≈ 5:1); kN1 on a kN3 fill was ≈ 2:1. Still pure red.
          style: ElevatedButton.styleFrom(
            backgroundColor: pal.pick(kDEmgBg, kNBg),
            foregroundColor: pal.pick(kDFg0, kN0),
            side: vm.dayMode ? null : const BorderSide(color: kN0, width: 2),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
            elevation: 0,
          ),
          child: Text('MOB',
              style: TextStyle(
                  fontSize: portrait ? 38 : 30,
                  fontWeight: FontWeight.w900,
                  letterSpacing: portrait ? 5 : 4)),
        ),
      );
    }

    final pos = vm.position;
    final b = bearing(pos.latitude, pos.longitude, mob.lat, mob.lon);
    final d = haversineKm(pos.latitude, pos.longitude, mob.lat, mob.lon);
    final cName = pal.pick(kDEmg, kN1);
    final cData = pal.pick(kDEmg, kN2);
    final cCoords = pal.pick(kDEmgS, kN2);
    final m = _WptMetrics.of(!portrait);
    final coordFontSize = portrait ? 14.0 : 11.0;

    Widget dataRow(String left, String right, {Color? rightColor, Key? rightKey}) {
      final style = TextStyle(
          fontSize: coordFontSize, color: cCoords,
          fontFeatures: const [FontFeature.tabularFigures()]);
      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(left, style: style),
          const SizedBox(width: 8),
          Flexible(
            child: Text(right,
                key: rightKey,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: rightColor == null ? style : style.copyWith(color: rightColor)),
          ),
        ],
      );
    }

    // Outer Padding ensures the border ring is never clipped by parent bounds.
    return Padding(
      padding: EdgeInsets.all(portrait ? 3 : 2),
      child: Listener(
        onPointerDown: (_) => actions.startClear(WptHoldTarget.emergency),
        onPointerUp: (_) => actions.cancelClear(),
        onPointerCancel: (_) => actions.cancelClear(),
        child: CustomPaint(
          painter: WptBorderPainter(
              vm.holdTarget == WptHoldTarget.emergency ? vm.clearProgress : 0.0,
              dayMode: vm.dayMode),
          child: Padding(
            padding: m.padding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [ // dial centred on the name + figures, as in the nav card
                    _relArrow(vm, b, cName, m.arrow),
                    SizedBox(width: m.gap),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(children: [
                            Flexible(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Row(mainAxisSize: MainAxisSize.min, children: [
                                  // Same shape as the MOB marker on the compass ring.
                                  MarkerGlyph(MarkerKind.mob.shape, color: cName, size: m.name * 0.8),
                                  const SizedBox(width: 6),
                                  Text(mob.name, style: m.nameStyle(cName)),
                                ]),
                              ),
                            ),
                            const SizedBox(width: 8),
                            _holdHint(pal, m.hint),
                          ]),
                          Row(children: [
                            Text('${b.round()}°', style: m.bearingStyle(cData)),
                            SizedBox(width: m.gap),
                            Text(formatDistanceUnit(d, vm.speedUnit), style: m.distStyle(cName)),
                          ]),
                        ],
                      ),
                    ),
                  ],
                ),
                SizedBox(height: portrait ? 6 : 2),
                dataRow(formatLatF(mob.lat, vm.coordFormat),
                    formatDateYmd(mob.timestamp, utc: vm.timeUtc)),
                dataRow(formatLonF(mob.lon, vm.coordFormat),
                    '${formatTimeHms(mob.timestamp, utc: vm.timeUtc)} ${vm.timeUtc ? 'UTC' : 'LCL'}'),
                const SizedBox(height: 2),
                // Elapsed time (and, while the MOB point comes from a stale fix,
                // that fix's age — §5.4) follow the 1 Hz tick on their own.
                vm.withTick((_) {
                  final now = DateTime.now();
                  final elapsed = formatElapsed(now.difference(mob.timestamp));
                  final since = vm.mobStaleSince;
                  final loc = _locStr(mob.lat, mob.lon, vm.locatorType);
                  if (since == null) return dataRow(loc, elapsed, rightKey: const ValueKey('mobElapsed'));
                  final age = formatStaleDuration(now.difference(since).inSeconds);
                  return dataRow(loc, 'pos $age old · $elapsed',
                      rightColor: pal.stale, rightKey: const ValueKey('mobElapsed'));
                }),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
