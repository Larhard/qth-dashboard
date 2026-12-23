import 'package:flutter/material.dart';
import '../services/anchor_service.dart';
import '../theme/palette.dart';
import 'compass_painters.dart';
import 'rel_bearing_arrow.dart';

/// The anchor-watch status card shown in the adaptive secondary zone while an
/// anchor is deployed: a bearing arrow with the radius progress ring, the current
/// status (RIDING / WARNING / OUTSIDE RADIUS / GPS lost), distance, bearing, and
/// the configured radius. Reads live data from the global [AnchorService].
class AnchorCard extends StatelessWidget {
  final bool dayMode;
  final bool portrait;
  final double heading; // current heading, for the relative-direction ring

  const AnchorCard({
    super.key,
    required this.dayMode,
    required this.portrait,
    required this.heading,
  });

  /// Status colour for an alarm level (also used by the floating-overlay line).
  static Color levelColor(Palette pal, AnchorAlarmLevel lvl) => switch (lvl) {
        AnchorAlarmLevel.alarm => pal.emergency,
        AnchorAlarmLevel.warning => pal.stale,
        AnchorAlarmLevel.idle => pal.pick(kDPort, kN2),
      };

  /// The card's status line: the real cause(s), and "MUTED — …" while a muted
  /// cause is still active.
  static String statusLabel(AnchorService svc) {
    String name(String c) => switch (c) {
          'DRAG' => svc.dragLevel >= 2 ? 'OUTSIDE RADIUS' : 'DRAG',
          'GPS' => 'GPS LOST ${svc.gpsLossSeconds}s',
          'BATTERY' => 'BATTERY ${svc.batteryPct}%',
          'POSITION' => 'INACCURATE ±${svc.positionAccuracyM.round()} m',
          _ => c,
        };
    final ringing = svc.causeNames();
    if (svc.level != AnchorAlarmLevel.idle) {
      if (ringing.isEmpty) return svc.level == AnchorAlarmLevel.alarm ? 'ALARM (LATCHED)' : 'WARNING';
      return ringing.map(name).join(' · ');
    }
    final muted = svc.causeNames(muted: true);
    if (muted.isNotEmpty) return 'MUTED — ${muted.map(name).join(' · ')}';
    if (svc.gpsLost) return 'GPS lost ${svc.gpsLossSeconds}s';
    return 'RIDING';
  }

  /// The distance line: a confident distance only from a recent fix; otherwise
  /// "position N s old" / "no position yet" (display only — no sound).
  static String? positionNote(AnchorService svc) {
    if (!svc.hasFix) return 'no position yet';
    if (svc.positionStale) return 'position ${svc.positionAgeS} s old';
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(dayMode);
    final svc = AnchorService.instance;
    final dist = svc.distanceM ?? 0.0;
    final brg = svc.bearingDeg ?? 0.0;
    final r = svc.radiusM;
    final lvl = svc.level;
    // "Muted and outside" must not look safe: alarm colour while a muted cause
    // is still active.
    final color = svc.isMuted ? pal.emergency : levelColor(pal, lvl);
    final frac = (dist / r).clamp(0.0, 1.2);

    final arrowSz = portrait ? 50.0 : 38.0;
    final distFont = portrait ? 20.0 : 16.0;
    final labelFont = portrait ? 11.0 : 10.0;

    final status = statusLabel(svc);

    return Padding(
      padding: EdgeInsets.all(portrait ? 3 : 2),
      child: Container(
        padding: EdgeInsets.fromLTRB(
            portrait ? 12 : 8, portrait ? 8 : 5,
            portrait ? 12 : 8, portrait ? 8 : 5),
        decoration: BoxDecoration(
          border: Border.all(color: color.withValues(alpha: 0.55), width: 1.5),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(children: [
          // Arrow with relative ring + progress ring overlay
          SizedBox(
            width: arrowSz, height: arrowSz,
            child: Stack(alignment: Alignment.center, children: [
              Positioned.fill(child: CustomPaint(
                painter: AnchorProgressPainter(frac, color, lvl),
              )),
              RelBearingArrow(
                bearingDeg: brg, heading: heading, color: color,
                size: arrowSz * 0.7, dayMode: dayMode),
            ]),
          ),
          SizedBox(width: portrait ? 12 : 8),
          Expanded(child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Icon(Icons.anchor, size: labelFont + 2, color: color),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(status,
                      key: const ValueKey('anchorCardStatus'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: labelFont, color: color,
                          fontWeight: FontWeight.w700, letterSpacing: 1.2)),
                ),
              ]),
              if (positionNote(svc) case final note?)
                Text(note,
                    key: const ValueKey('anchorCardPositionNote'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: distFont * 0.8, fontWeight: FontWeight.w700,
                        color: pal.stale, fontFeatures: const [FontFeature.tabularFigures()]))
              else
              Row(children: [
                Text('${dist.round()} m',
                    style: TextStyle(fontSize: distFont, fontWeight: FontWeight.w700,
                        color: color, fontFeatures: const [FontFeature.tabularFigures()])),
                const SizedBox(width: 8),
                Text('${brg.round()}°',
                    style: TextStyle(fontSize: distFont * 0.8, color: color.withValues(alpha: 0.7),
                        fontFeatures: const [FontFeature.tabularFigures()])),
              ]),
              // Persistent warnings (they replace the radius line to keep the
              // height): the watch is not running at all, or the alarm cannot
              // notify from the background.
              if (svc.watchFailed)
                Text('Anchor watch NOT running — reopen the app',
                    key: const ValueKey('anchorCardWatchFailed'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: labelFont, color: pal.emergency,
                        fontWeight: FontWeight.w700))
              else if (svc.notificationsOff)
                // Without notifications nothing brings the alarm screen up
                // from the background: say what that means.
                Text('Notifications off: open app to mute',
                    key: const ValueKey('anchorCardNotifOff'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: labelFont, color: pal.emergency,
                        fontWeight: FontWeight.w700))
              else
                Text('radius ${r.round()} m · warn ${svc.warningRadiusM.round()} m',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: labelFont, color: color.withValues(alpha: 0.65))),
            ],
          )),
          // Muted indicator (alarm is acknowledged but anchor still deployed).
          if (svc.isMuted)
            Padding(
              padding: const EdgeInsets.all(8),
              child: Icon(Icons.volume_off, color: color.withValues(alpha: 0.6), size: 18),
            ),
        ]),
      ),
    );
  }
}
