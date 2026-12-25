import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../utils/units.dart' show CoordFormat;
import '../theme/palette.dart';
import '../utils/coordinate_utils.dart';
import '../utils/geo_area.dart';
import '../utils/mgrs_utils.dart';

/// One position in every notation the app knows, for copying: the plain
/// "lat, lon" decimal pair first (pastes into any map app), then the IARU
/// (Maidenhead) locator, MGRS and the three degree notations.
List<({String label, String value})> positionFormatRows(double lat, double lon) {
  final m = mgrs(lat, lon);
  return [
    (label: 'Lat, lon', value: '${lat.toStringAsFixed(6)}, ${lon.toStringAsFixed(6)}'),
    (label: 'Locator', value: maidenhead6(lat, lon)),
    (label: 'Locator (10)', value: maidenhead10(lat, lon)),
    if (m != 'POLAR') (label: 'MGRS', value: m),
    for (final (name, f) in [
      ('Degrees', CoordFormat.degDec),
      ('Deg min', CoordFormat.degMinDec),
      ('Deg min sec', CoordFormat.degMinSec),
    ])
      (label: name, value: '${formatLatF(lat, f)}  ${formatLonF(lon, f)}'),
  ];
}

/// What [area] covers, as text ("Locator 5′ × 2.5′ · ≈ 6.0 × 4.6 km").
String areaSummary(GeoArea area) {
  final kind = switch (area.notation) {
    AreaNotation.coordinates => 'Coordinates',
    AreaNotation.locator => 'Locator',
    AreaNotation.mgrs => 'MGRS',
  };
  return '$kind ${area.precision} · ${area.sizeText}';
}

/// Every row of [positionFormatRows] as plain text, one per line.
String positionFormatsText(double lat, double lon, {GeoArea? area}) => [
      if (area != null) '${area.label} (${areaSummary(area)})',
      for (final r in positionFormatRows(lat, lon)) '${r.label}: ${r.value}',
    ].join('\n');

/// The rows of [positionFormatRows] for a details sheet (phone map, web
/// planner). TAP (or long-press) a row copies its value, the copy icon at the
/// top copies them all; the row (or the icon) shows "Copied" for a moment —
/// in the sheet itself, which a snackbar beneath it would be hidden by. With
/// [area], the first line says what the searched text covers (the precision
/// its notation suggests).
class PositionFormats extends StatefulWidget {
  final double lat, lon;
  final GeoArea? area;
  final bool dayMode;

  const PositionFormats({super.key, required this.lat, required this.lon, this.area, required this.dayMode});

  /// The label of [_all] in the copied state.
  static const allKey = '*';

  @override
  State<PositionFormats> createState() => _PositionFormatsState();
}

class _PositionFormatsState extends State<PositionFormats> {
  String? _copied; // the row label just copied ([PositionFormats.allKey]: all)
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _copy(String key, String text) {
    Clipboard.setData(ClipboardData(text: text));
    HapticFeedback.lightImpact();
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = null);
    });
    setState(() => _copied = key);
  }

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(widget.dayMode);
    final rows = positionFormatRows(widget.lat, widget.lon);
    final a = widget.area;
    final allDone = _copied == PositionFormats.allKey;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      Row(children: [
        Expanded(
          child: Text(a == null ? 'POSITION' : 'AREA · ${areaSummary(a)}'.toUpperCase(),
              key: const ValueKey('positionAreaLine'),
              maxLines: 2,
              style: TextStyle(fontSize: 10, color: pal.textDim, letterSpacing: 1.5, fontWeight: FontWeight.w700)),
        ),
        TextButton.icon(
          key: const ValueKey('positionCopyAll'),
          onPressed: () =>
              _copy(PositionFormats.allKey, positionFormatsText(widget.lat, widget.lon, area: a)),
          icon: Icon(allDone ? Icons.check : Icons.content_copy, size: 16, color: pal.textSecondary),
          label: Text(allDone ? 'Copied' : 'Copy all', style: TextStyle(fontSize: 12, color: pal.textSecondary)),
        ),
      ]),
      for (final r in rows)
        InkWell(
          key: ValueKey('positionRow_${r.label}'),
          onTap: () => _copy(r.label, r.value),
          onLongPress: () => _copy(r.label, r.value),
          // ≥ 44 dp per row: the rows sit stacked, a near-miss must not copy
          // the neighbour.
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
              SizedBox(
                width: 96,
                child: Text(r.label, style: TextStyle(fontSize: 12, color: pal.textDim)),
              ),
              Expanded(
                child: Text(r.value,
                    style: TextStyle(
                        fontSize: 14,
                        color: pal.textPrimary,
                        fontFeatures: const [FontFeature.tabularFigures()])),
              ),
              if (_copied == r.label) ...[
                Icon(Icons.check, size: 14, color: pal.textSecondary),
                const SizedBox(width: 4),
                Text('Copied', style: TextStyle(fontSize: 12, color: pal.textSecondary)),
              ] else
                Icon(Icons.content_copy, size: 14, color: pal.textFaint),
            ]),
          ),
          ),
        ),
    ]);
  }
}
