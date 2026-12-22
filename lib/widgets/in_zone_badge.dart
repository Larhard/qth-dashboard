import 'package:flutter/material.dart';

import '../services/in_zone_service.dart';
import '../theme/palette.dart';

/// The dashboard's in-zone indicator (S24): one small badge in the POI
/// section's first row (no extra row — the no-scroll layout is unchanged).
///
///  * the dashboard POI's zone: filled "IN ZONE", or outlined "EDGE";
///  * else a pinned zone of another reference: pin icon + its code
///    ("📌 SP/BZ-001"), "+N" when you are in more than one;
///  * both: "IN ZONE" + pin icon "+N".
///
/// Nothing is shown when you are in no zone. Tap: [onTapCurrent] (the POI's
/// details, like ⓘ) or [onTapPinned] with the first pinned zone listed.
/// Colours: [color] (the POI category colour; night: pure red) and
/// [Palette.inZoneOnBadge] on the filled badge.
class InZoneBadge extends StatelessWidget {
  final InZoneSummary summary;
  final Color color;
  final bool dayMode;
  final double fontSize;
  final VoidCallback? onTapCurrent;
  final void Function(InZoneEntry entry)? onTapPinned;

  const InZoneBadge({
    super.key,
    required this.summary,
    required this.color,
    required this.dayMode,
    this.fontSize = 11,
    this.onTapCurrent,
    this.onTapPinned,
  });

  /// The badge's text (exposed for tests): null when nothing is shown.
  static String? textOf(InZoneSummary s) {
    final cur = s.current;
    final pins = s.pinned;
    if (cur != null) {
      final head = cur == InZoneStatus.inside ? 'IN ZONE' : 'EDGE';
      return pins.isEmpty ? head : '$head +${pins.length}';
    }
    if (pins.isEmpty) return null;
    final first = pins.first;
    final head = first.status == InZoneStatus.edge ? '${first.code} edge' : first.code;
    return pins.length == 1 ? head : '$head +${pins.length - 1}';
  }

  @override
  Widget build(BuildContext context) {
    final s = summary;
    if (s.isEmpty) return const SizedBox.shrink();
    final cur = s.current;
    final filled = cur == InZoneStatus.inside || (cur == null && s.pinned.first.status == InZoneStatus.inside);
    final fg = filled ? Palette.of(dayMode).inZoneOnBadge : color;
    final style = TextStyle(
        fontSize: fontSize, color: fg, fontWeight: FontWeight.w800, letterSpacing: 0.5, height: 1.1);
    final icon = fontSize + 1;
    final pinIcon = Icon(Icons.push_pin, size: icon, color: fg);

    final List<Widget> children;
    if (cur != null) {
      children = [
        Text(cur == InZoneStatus.inside ? 'IN ZONE' : 'EDGE', style: style),
        if (s.pinned.isNotEmpty) ...[
          SizedBox(width: fontSize * 0.4),
          pinIcon,
          Text('+${s.pinned.length}', style: style),
        ],
      ];
    } else {
      final first = s.pinned.first;
      children = [
        pinIcon,
        const SizedBox(width: 2),
        Text(first.status == InZoneStatus.edge ? '${first.code} edge' : first.code,
            maxLines: 1, softWrap: false, style: style),
        if (s.pinned.length > 1) Text(' +${s.pinned.length - 1}', style: style),
      ];
    }

    final VoidCallback? onTap = cur != null
        ? onTapCurrent
        : (onTapPinned == null ? null : () => onTapPinned!(s.pinned.first));
    return Semantics(
      label: textOf(s),
      button: onTap != null,
      child: GestureDetector(
        key: const ValueKey('inZoneBadge'),
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Padding(
          // A slightly larger tap target than the badge itself.
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          // Scales down (never wraps or overflows) when the row is tight.
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: fontSize * 0.45, vertical: 1),
              decoration: BoxDecoration(
                color: filled ? color : null,
                border: Border.all(color: color, width: 1.2),
                borderRadius: BorderRadius.circular(3),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: children),
            ),
          ),
        ),
      ),
    );
  }
}

/// Settings: the optional entry alert (default off) — a short haptic + a
/// SnackBar on the dashboard when you enter the dashboard POI's zone or a
/// pinned zone, only while the app is in front (no notification).
class InZoneAlertSwitchTile extends StatefulWidget {
  final bool dayMode;

  /// Default: [InZoneService.instance].
  final InZoneService? service;
  const InZoneAlertSwitchTile({super.key, required this.dayMode, this.service});

  @override
  State<InZoneAlertSwitchTile> createState() => _InZoneAlertSwitchTileState();
}

class _InZoneAlertSwitchTileState extends State<InZoneAlertSwitchTile> {
  InZoneService get _svc => widget.service ?? InZoneService.instance;

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(widget.dayMode);
    return SwitchListTile(
      key: const ValueKey('settingsInZoneAlert'),
      secondary: Icon(Icons.where_to_vote_outlined, color: pal.textSecondary),
      title: Text('Activation-zone alert', style: TextStyle(color: pal.textPrimary)),
      subtitle: Text(
          'Vibrate and show a short message on the dashboard when you enter the zone of the '
          'shown reference or of a pinned zone (app in front only).',
          style: TextStyle(fontSize: 12, color: pal.textDim, height: 1.35)),
      value: _svc.alertEnabled,
      onChanged: (v) => setState(() => _svc.alertEnabled = v),
      // Palette only — Material's defaults would leak non-red light at night.
      thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? pal.textPrimary : pal.textFaint),
      trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? pal.textDim : pal.tileBg),
      trackOutlineColor: WidgetStateProperty.all(pal.border),
    );
  }
}
