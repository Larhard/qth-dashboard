import 'package:flutter/material.dart';

import '../models/activation_log.dart';
import '../models/poi_category.dart';
import '../models/poi_user_data.dart';
import '../services/activation_service.dart';
import '../theme/palette.dart';

/// The phone's "Show: …" activation-filter chip (map screen and Nearby POI
/// list): always labelled "Show: <filter>", opens a menu with a check mark on
/// the current filter. The choice is persisted and shared
/// ([ActivationService.setFilter]); callers rebuild on
/// [ActivationService.revision].
class ActivationFilterChip extends StatelessWidget {
  final bool dayMode;

  /// Defaults to [ActivationService.instance].
  final ActivationService? service;

  const ActivationFilterChip({super.key, required this.dayMode, this.service});

  /// The chip's text for [f].
  static String labelFor(ActivationFilter f) => 'Show: ${f.label}';

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final svc = service ?? ActivationService.instance;
    final f = svc.filter;
    final on = f != ActivationFilter.all;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: PopupMenuButton<ActivationFilter>(
        tooltip: 'Show POIs by activation',
        initialValue: f,
        color: p.sheetBg,
        onSelected: svc.setFilter, // revision → callers rebuild
        itemBuilder: (_) => [
          for (final v in ActivationFilter.values)
            PopupMenuItem(
              value: v,
              child: Row(children: [
                SizedBox(
                  width: 28,
                  child: v == f
                      ? Icon(Icons.check, size: 18, color: p.textPrimary, semanticLabel: 'Current')
                      : null,
                ),
                Flexible(
                  child: Text(v.label,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 14,
                          fontWeight: v == f ? FontWeight.w700 : FontWeight.w400,
                          color: v == f ? p.textPrimary : p.textSecondary)),
                ),
              ]),
            ),
        ],
        child: Chip(
          avatar: Icon(Icons.filter_alt_outlined, size: 16, color: on ? p.textSecondary : p.textDim),
          label: Text(labelFor(f),
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700,
                  color: on ? p.textSecondary : p.textDim)),
          backgroundColor: p.tileBg,
          side: BorderSide(color: on ? p.textSecondary : p.divider),
        ),
      ),
    );
  }
}

/// Icon of a rating-filter mode (chip, planner button, menu).
IconData ratingFilterIcon(PoiRatingFilter f) => switch (f) {
      PoiRatingFilter.all => Icons.visibility_outlined,
      PoiRatingFilter.normal => Icons.star_border,
      PoiRatingFilter.favourites => Icons.star,
    };

/// Tooltip of the rating filter button in mode [f].
String ratingFilterTooltip(PoiRatingFilter f) => switch (f) {
      PoiRatingFilter.all => 'Showing all POIs, avoided ones dimmed — tap to change',
      PoiRatingFilter.normal => 'Default: avoided POIs hidden — tap to change',
      PoiRatingFilter.favourites => 'Showing favourites only — tap to change',
    };

/// The three rating-filter entries (check mark on [current]); shared by the
/// phone chip and the planner button.
List<PopupMenuEntry<PoiRatingFilter>> ratingFilterMenuItems(Palette p, PoiRatingFilter current) => [
      for (final v in PoiRatingFilter.values)
        PopupMenuItem(
          key: ValueKey('ratingFilter_${v.id}'),
          value: v,
          child: Row(children: [
            SizedBox(
              width: 28,
              child: v == current ? Icon(Icons.check, size: 18, color: p.textPrimary, semanticLabel: 'Current') : null,
            ),
            Icon(ratingFilterIcon(v), size: 18, color: v == current ? p.textPrimary : p.textSecondary),
            const SizedBox(width: 8),
            Flexible(
              child: Text(v.menuLabel,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 14,
                      fontWeight: v == current ? FontWeight.w700 : FontWeight.w400,
                      color: v == current ? p.textPrimary : p.textSecondary)),
            ),
          ]),
        ),
    ];

/// The phone's rating filter chip, next to [ActivationFilterChip] (map
/// screen and Nearby list): opens a menu — All (avoided POIs shown, dimmed),
/// Default (avoided hidden) or Favourites (only favourites); combined with
/// the "Show" filter. The icon shows the mode (dim in the default mode).
/// Persisted and shared ([ActivationService.setRatingFilter]); callers
/// rebuild on [ActivationService.revision].
class RatingFilterChip extends StatelessWidget {
  final bool dayMode;

  /// Defaults to [ActivationService.instance].
  final ActivationService? service;

  const RatingFilterChip({super.key, required this.dayMode, this.service});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final svc = service ?? ActivationService.instance;
    final f = svc.ratingFilter;
    final on = f != PoiRatingFilter.normal;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: PopupMenuButton<PoiRatingFilter>(
        key: const ValueKey('ratingFilterChip'),
        tooltip: ratingFilterTooltip(f),
        initialValue: f,
        color: p.sheetBg,
        onSelected: svc.setRatingFilter, // revision → callers rebuild
        itemBuilder: (_) => ratingFilterMenuItems(p, f),
        // Icon only (the chip row scrolls sideways; keep it short).
        child: Chip(
          label: Icon(ratingFilterIcon(f),
              size: 18, color: on ? p.textPrimary : p.textDim, semanticLabel: 'Rating filter: ${f.label}'),
          labelPadding: const EdgeInsets.symmetric(horizontal: 2),
          backgroundColor: p.tileBg,
          side: BorderSide(color: on ? p.textSecondary : p.divider),
        ),
      ),
    );
  }
}

/// The phone's "private playgrounds" toggle chip (map screen and Nearby list,
/// shown when playgrounds are available): on = playgrounds with restricted
/// access (private, customers or residents only…) are shown too. Hidden by
/// default; persisted and shared ([ActivationService.setShowRestricted]);
/// callers rebuild on [ActivationService.revision].
class RestrictedPlaygroundsChip extends StatelessWidget {
  final bool dayMode;

  /// Defaults to [ActivationService.instance].
  final ActivationService? service;

  const RestrictedPlaygroundsChip({super.key, required this.dayMode, this.service});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final svc = service ?? ActivationService.instance;
    final on = svc.showRestricted;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Tooltip(
        message: on ? 'Showing private playgrounds too' : 'Private playgrounds hidden — tap to show',
        child: FilterChip(
          key: const ValueKey('restrictedPlaygroundsChip'),
          avatar: Icon(on ? Icons.lock_open : Icons.lock_outline,
              size: 16, color: on ? p.textPrimary : p.textDim, semanticLabel: 'Private playgrounds'),
          label: Text('Private',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: on ? p.textPrimary : p.textDim)),
          labelPadding: const EdgeInsets.only(right: 2),
          selected: on,
          showCheckmark: false,
          onSelected: svc.setShowRestricted, // revision → callers rebuild
          selectedColor: p.tileBg,
          backgroundColor: p.tileBg,
          side: BorderSide(color: on ? p.textSecondary : p.divider),
        ),
      ),
    );
  }
}

/// The same "private playgrounds" setting as [RestrictedPlaygroundsChip], as a
/// Settings switch row (under the dashboard's Playgrounds category): on =
/// playgrounds with restricted access are shown too — on the dashboard, the
/// map, the Nearby list and the planner ([ActivationService.showRestricted]).
/// Rebuilds itself on [ActivationService.revision].
class RestrictedPlaygroundsSwitchTile extends StatelessWidget {
  final bool dayMode;

  /// Defaults to [ActivationService.instance].
  final ActivationService? service;

  const RestrictedPlaygroundsSwitchTile({super.key, required this.dayMode, this.service});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final svc = service ?? ActivationService.instance;
    return ValueListenableBuilder<int>(
      valueListenable: svc.revision,
      builder: (context, _, __) {
        final on = svc.showRestricted;
        return SwitchListTile(
          key: const ValueKey('restrictedPlaygroundsSwitch'),
          contentPadding: const EdgeInsets.only(left: 44, right: 16),
          secondary: Icon(on ? Icons.lock_open : Icons.lock_outline, size: 18, color: on ? p.textPrimary : p.textDim),
          title: Text('Private playgrounds', style: TextStyle(fontSize: 14, color: p.textPrimary)),
          subtitle: Text(
              on
                  ? 'Shown too (private, customers or residents only…)'
                  : 'Hidden — playgrounds with restricted access are skipped',
              style: TextStyle(fontSize: 12, color: p.textDim)),
          value: on,
          onChanged: svc.setShowRestricted,
          // Pinned to the palette — Material's grey defaults would leak
          // non-red light in night mode.
          thumbColor: WidgetStateProperty.resolveWith(
              (s) => s.contains(WidgetState.selected) ? p.textPrimary : p.textFaint),
          trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected)
              ? p.poi(PoiCategory.playground).withValues(alpha: 0.5)
              : p.tileBg),
          trackOutlineColor: WidgetStateProperty.all(p.border),
        );
      },
    );
  }
}
