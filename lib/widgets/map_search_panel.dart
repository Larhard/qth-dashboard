/// The phone map's search results (S20): a scrollable list under the app
/// bar's search field — kind icon, title, subtitle (program · coordinates, or
/// the matching note), distance from the current position when known.
/// Palette colours only (night: pure red).
library;

import 'package:flutter/material.dart';

import '../refdata/poi_search.dart';
import '../theme/palette.dart';
import '../utils/formatting.dart';
import '../utils/geo_utils.dart';

class MapSearchPanel extends StatelessWidget {
  final bool dayMode;

  /// Null while [searching] (or before the first search).
  final List<SearchResult>? results;
  final bool searching;

  /// Current position for the distances; null = no distance column.
  final ({double lat, double lon})? from;
  final SpeedUnit unit;
  final ValueChanged<SearchResult> onPick;

  const MapSearchPanel({
    super.key,
    required this.dayMode,
    required this.results,
    required this.searching,
    required this.from,
    required this.unit,
    required this.onPick,
  });

  static IconData iconOf(SearchKind k) => switch (k) {
        SearchKind.coordinates => Icons.place_outlined,
        SearchKind.locator || SearchKind.mgrs => Icons.grid_on,
        SearchKind.poi => Icons.circle,
      };

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final r = results;
    Widget line(Widget child) => Padding(padding: const EdgeInsets.fromLTRB(16, 14, 16, 14), child: child);
    final Widget body;
    if (searching) {
      body = line(Row(children: [
        SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2, color: p.textDim)),
        const SizedBox(width: 12),
        Text('Searching…', style: TextStyle(color: p.textSecondary, fontSize: 14)),
      ]));
    } else if (r == null) {
      return const SizedBox.shrink();
    } else if (r.isEmpty) {
      body = line(Text('Nothing found in the categories shown on the map',
          style: TextStyle(color: p.textDim, fontSize: 14)));
    } else {
      final f = from;
      body = ListView.separated(
        key: const ValueKey('mapSearchResults'),
        shrinkWrap: true,
        padding: EdgeInsets.zero,
        itemCount: r.length,
        separatorBuilder: (_, __) => Divider(height: 1, color: p.border),
        itemBuilder: (_, i) {
          final s = r[i];
          final color = s.hit != null ? p.poi(s.hit!.category) : p.textSecondary;
          return InkWell(
            onTap: () => onPick(s),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 52), // comfortable touch target
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Row(children: [
                  SizedBox(
                    width: 20,
                    child: Icon(iconOf(s.kind), size: s.kind == SearchKind.poi ? 12 : 18, color: color),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(s.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: p.textPrimary, fontSize: 15)),
                          Text(s.subtitle,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: p.textDim, fontSize: 12)),
                        ]),
                  ),
                  if (f != null) ...[
                    const SizedBox(width: 8),
                    Text(formatDistanceUnit(haversineKm(f.lat, f.lon, s.lat, s.lon), unit),
                        style: TextStyle(color: p.textSecondary, fontSize: 13)),
                  ],
                ]),
              ),
            ),
          );
        },
      );
    }
    return Material(
      color: p.sheetBg.withValues(alpha: 0.97),
      shape: Border(bottom: BorderSide(color: p.border)),
      child: body,
    );
  }
}
