/// UI of pinned activation zones, shared by the phone map and the web
/// planner: the "Pin zone" / "Find overlapping" actions in a reference's
/// detail sheet ([ZonePinActions]), the compact bar over the map
/// ([ZonesBar]), the list of pinned zones ([showPinnedZonesSheet]) and the
/// "Find overlapping" results ([showOverlapResults]). Palette colours only
/// (night: pure red).
library;

import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../config/tuning.dart';
import '../map/activation_zone.dart';
import '../map/zone_geometry.dart';
import '../models/pinned_zone.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../refdata/activation_rules.dart';
import '../services/activation_zone_service.dart';
import '../services/pinned_zones_service.dart';
import '../services/zone_overlap_finder.dart';
import '../theme/material_theme.dart' show paletteActionStyle;
import '../theme/palette.dart';
import '../utils/formatting.dart';
import 'poi_widgets.dart' show PoiTag;

// ── Texts (pure, tested) ─────────────────────────────────────────────────────

/// "850 m²", "0.42 km²", "12.3 km²".
String formatAreaM2(double m2) {
  if (m2 < 10000) return '${(m2 / 10).round() * 10} m²';
  final km2 = m2 / 1e6;
  return km2 < 10 ? '${km2.toStringAsFixed(2)} km²' : '${km2.toStringAsFixed(1)} km²';
}

/// Why [c]'s reference [ref] has no zone to pin (null: it has one).
String? pinUnavailableReason(PoiCategory c, String ref) {
  if (zonePlanFor(c, ref) != null) return null;
  final rule = ruleFor(c, ref);
  if (rule == null) return 'No zone shape for this program';
  return switch (rule.zone) {
    ZoneKind.radius when !rule.zoneFromPoint => "No zone shape — measured from the water's edge",
    ZoneKind.onIsland => 'No zone shape — the zone is the island',
    ZoneKind.unknown => rule.verified
        ? 'No zone shape — the zone varies per reference'
        : 'No zone shape — rules not confirmed',
    _ => 'No zone shape for this program',
  };
}

/// "pinned 12 of 12".
String pinnedCountText(int n) => n >= ZoneTuning.maxPinned ? '$n of ${ZoneTuning.maxPinned} (max)' : '$n';

/// The common-area line: "Common area ≈ 0.42 km² (estimated) · 1.2 km from
/// you", "These zones don't overlap · gap ≈ 120 m", "Computing the common
/// area…"; null with fewer than two zones shown. [distanceM]: from the user
/// (0 = inside), null to omit.
String? commonAreaText(CommonAreaState c, {double? distanceM, SpeedUnit unit = SpeedUnit.metric}) {
  switch (c.status) {
    case CommonStatus.none:
      return null;
    case CommonStatus.computing:
      return 'Computing the common area…';
    case CommonStatus.ready:
      final a = c.area;
      if (a.isEmpty) {
        final gap = a.gapM;
        return "These zones don't overlap"
            '${gap != null && gap.isFinite && gap > 0 ? ' · gap ≈ ${formatDistanceUnit(gap / 1000, unit)}' : ''}';
      }
      final dist = distanceM == null
          ? ''
          : distanceM <= 0
              ? ' · you are inside'
              : ' · ${formatDistanceUnit(distanceM / 1000, unit)} from you';
      return 'Common area ≈ ${formatAreaM2(a.areaM2)}${c.estimated ? ' (estimated)' : ''}$dist';
  }
}

/// The bar's summary.
String zonesBarText(PinnedZones pins, {double? distanceM, SpeedUnit unit = SpeedUnit.metric}) {
  if (!pins.visible) return 'Zones hidden';
  final common = commonAreaText(pins.common, distanceM: distanceM, unit: unit);
  if (common != null) return common;
  final n = pins.pins.length;
  final bad = pins.unavailableCount;
  if (bad > 0 && bad == n) return n == 1 ? 'Zone unavailable' : 'Zones unavailable';
  return n == 1 ? '1 zone pinned — pin another to see the common area' : '$n zones pinned';
}

/// Status line of one pin in the list.
String pinStatusText(ZoneState s) => switch (s.status) {
      ZoneStatus.loading => 'Loading…',
      ZoneStatus.shown => switch (s.shape?.source) {
          ZoneSource.circle => 'Zone shown — ${s.plan?.radiusM.round()} m around the point',
          ZoneSource.summit => 'Zone shown — from elevation data (estimated)',
          ZoneSource.park => 'Zone shown — OSM boundary${s.fromCache ? ' (saved)' : ''}',
          null => 'Zone shown',
        },
      ZoneStatus.unavailable => switch (s.reason) {
          ZoneUnavailable.offline => 'Boundary unavailable — offline',
          ZoneUnavailable.busy => 'Boundary unavailable — lookup service busy',
          ZoneUnavailable.notSaved => 'Boundary unavailable — not saved on this device',
          _ => s.plan?.source == ZoneSource.summit ? 'No zone data for this summit' : 'Boundary not found',
        },
      ZoneStatus.none => 'No zone',
    };

// ── Detail-sheet actions ─────────────────────────────────────────────────────

/// "Pin zone" / "Unpin zone" and "Find overlapping" for a reference's sheet.
/// Disabled with the reason when the program has no zone shape, the zone is
/// not available, or [ZoneTuning.maxPinned] zones are pinned.
class ZonePinActions extends StatelessWidget {
  final PoiHit hit;
  final bool dayMode;
  final PinnedZones pins;

  /// The sheet's zone (the map's selection), reused when pinning.
  final ValueListenable<ZoneState>? zone;

  /// "Find overlapping" with this POI's zone; null hides the button.
  final void Function(ActivationZoneShape shape)? onFindOverlapping;

  const ZonePinActions(
      {super.key, required this.hit, required this.dayMode, required this.pins, this.zone, this.onFindOverlapping});

  bool _same(ZoneState s) =>
      s.hit != null && s.hit!.isRef && PinnedZoneRef.keyOfHit(s.hit!) == PinnedZoneRef.keyOfHit(hit);

  @override
  Widget build(BuildContext context) {
    final listenables = <Listenable>[pins, if (zone != null) zone!];
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    final pal = Palette.of(dayMode);
    final ref = hit.ref!;
    final key = PinnedZoneRef.keyOfHit(hit);
    final noZone = pinUnavailableReason(hit.category, ref.ref);
    if (noZone != null) {
      return Padding(
        key: const ValueKey('zonePinUnavailable'),
        padding: const EdgeInsets.only(top: 6),
        child: Text('Pin zone: $noZone', style: TextStyle(fontSize: 12, color: pal.textDim)),
      );
    }
    final pinned = pins.isPinnedKey(key);
    final sel = zone?.value;
    final selState = sel != null && _same(sel) ? sel : null;
    final state = pinned ? pins.stateOf(key) : (selState ?? ZoneState.idle);
    final notFound = state.status == ZoneStatus.unavailable && state.reason == ZoneUnavailable.notFound;

    String? pinNote;
    VoidCallback? onPin;
    if (pinned) {
      onPin = () => pins.unpin(key);
    } else if (notFound) {
      pinNote = pinStatusText(state);
    } else if (pins.isFull) {
      pinNote = '${ZoneTuning.maxPinned} zones pinned (the maximum) — unpin one first';
    } else {
      onPin = () => pins.pin(hit, current: selState);
    }

    final shape = state.shape;
    String? findNote;
    VoidCallback? onFind;
    if (onFindOverlapping != null) {
      if (shape != null) {
        onFind = () => onFindOverlapping!(shape);
      } else if (state.status == ZoneStatus.loading) {
        findNote = 'Find overlapping: waiting for the zone…';
      } else if (!notFound) {
        findNote = 'Find overlapping: ${pinStatusText(state).toLowerCase()}';
      }
    }

    Widget button(Key k, IconData icon, String text, VoidCallback? onTap, {bool strong = false}) =>
        OutlinedButton.icon(
          key: k,
          onPressed: onTap,
          icon: Icon(icon, size: 18, color: onTap == null ? pal.textFaint : (strong ? pal.mapZonePin : pal.textSecondary)),
          label: Text(text, style: TextStyle(color: onTap == null ? pal.textFaint : pal.textSecondary)),
          style: OutlinedButton.styleFrom(
            side: BorderSide(color: strong ? pal.mapZonePin : pal.border),
            overlayColor: pal.rippleMuted,
          ),
        );

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 10, runSpacing: 8, children: [
          button(const ValueKey('zonePinButton'), pinned ? Icons.push_pin : Icons.push_pin_outlined,
              pinned ? 'Unpin zone' : 'Pin zone', onPin,
              strong: pinned),
          if (onFindOverlapping != null)
            button(const ValueKey('zoneFindOverlapping'), Icons.join_inner, 'Find overlapping', onFind),
        ]),
        for (final note in [pinNote, findNote])
          if (note != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(note, style: TextStyle(fontSize: 12, color: pal.textDim)),
            ),
        if (pinned)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('Pinned — the zone stays on the map after this sheet closes.',
                style: TextStyle(fontSize: 12, color: pal.textDim)),
          ),
      ]),
    );
  }
}

// ── The bar over the map ─────────────────────────────────────────────────────

/// Compact overlay shown while zones are pinned: count + common area / state,
/// hide-show all, centre. Tap opens the list ([onOpen]). One line, never
/// scrolls; the text ellipsizes on narrow screens.
class ZonesBar extends StatelessWidget {
  final PinnedZones pins;
  final bool dayMode;

  /// Distance from the user to the common area (m, 0 = inside); null: omit.
  final double? distanceM;
  final SpeedUnit unit;
  final VoidCallback onOpen;

  /// Centre the map on the common area (or on the pinned zones); null hides
  /// the button.
  final VoidCallback? onCentre;

  const ZonesBar({
    super.key,
    required this.pins,
    required this.dayMode,
    required this.onOpen,
    this.distanceM,
    this.unit = SpeedUnit.metric,
    this.onCentre,
  });

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(dayMode);
    final n = pins.pins.length;
    final text = zonesBarText(pins, distanceM: distanceM, unit: unit);
    final commonShown = pins.visible && pins.common.status == CommonStatus.ready && !pins.common.area.isEmpty;
    return Material(
      key: const ValueKey('zonesBar'),
      color: pal.sheetBg.withValues(alpha: 0.92),
      shape: StadiumBorder(side: BorderSide(color: commonShown ? pal.mapZoneCommon : pal.border)),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        height: 40,
        child: Row(children: [
          Expanded(
            child: InkWell(
              key: const ValueKey('zonesBarOpen'),
              onTap: onOpen,
              child: Padding(
                padding: const EdgeInsets.only(left: 12, right: 4),
                child: Row(children: [
                  Icon(Icons.push_pin, size: 18, color: pal.mapZonePin),
                  const SizedBox(width: 4),
                  Text(pinnedCountText(n),
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: pal.textPrimary)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: commonShown ? pal.mapZoneCommon : pal.textSecondary)),
                  ),
                ]),
              ),
            ),
          ),
          IconButton(
            key: const ValueKey('zonesBarVisibility'),
            tooltip: pins.visible ? 'Hide pinned zones' : 'Show pinned zones',
            visualDensity: VisualDensity.compact,
            icon: Icon(pins.visible ? Icons.visibility : Icons.visibility_off, size: 20, color: pal.textSecondary),
            onPressed: () => pins.setVisible(!pins.visible),
          ),
          if (onCentre != null)
            IconButton(
              key: const ValueKey('zonesBarCentre'),
              tooltip: commonShown ? 'Show the common area' : 'Show the pinned zones',
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.center_focus_strong, size: 20, color: pal.textSecondary),
              onPressed: onCentre,
            ),
          const SizedBox(width: 4),
        ]),
      ),
    );
  }
}

/// Bounding box of what the bar's "centre" shows: the common area when there
/// is one, else all pinned zones (else the pinned points); null when empty.
({double south, double west, double north, double east})? pinnedFocusBounds(PinnedZones pins) {
  final c = pins.common;
  if (c.status == CommonStatus.ready && !c.area.isEmpty) return c.area.bounds;
  final shapes = pins.shapes;
  if (shapes.isNotEmpty) return regionBounds([for (final s in shapes) ...regionOfShape(s)]);
  if (pins.pins.isEmpty) return null;
  return regionBounds([
    for (final p in pins.pins)
      [
        // A small box around the point.
        Float64List.fromList([p.lat - 0.005, p.lon - 0.005, p.lat + 0.005, p.lon + 0.005]),
      ],
  ]);
}

// ── Lists ─────────────────────────────────────────────────────────────────

/// "Clear all pinned zones?" — true when confirmed.
Future<bool> confirmClearPins(BuildContext context, {required bool dayMode, required int count}) async {
  final pal = Palette.of(dayMode);
  final ok = await showDialog<bool>(
    context: context,
    builder: (d) => AlertDialog(
      backgroundColor: pal.sheetBg,
      surfaceTintColor: pal.sheetBg,
      scrollable: true,
      title: Text('Clear all pinned zones?', style: TextStyle(color: pal.textPrimary)),
      content: Text('$count pinned zone${count == 1 ? '' : 's'} will be removed from the map.',
          style: TextStyle(color: pal.textSecondary)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(d, false),
          child: Text('Cancel', style: TextStyle(color: pal.textDim)),
        ),
        TextButton(
          key: const ValueKey('zonesClearConfirm'),
          onPressed: () => Navigator.pop(d, true),
          child: Text('Clear all', style: TextStyle(color: pal.emergency)),
        ),
      ],
    ),
  );
  return ok == true;
}

/// The pinned zones: the common area (with "Navigate" on the phone / "Show on
/// map"), each pin (tap: show it; Retry for an unavailable boundary; unpin),
/// hide / show all and clear all (confirmed).
Future<void> showPinnedZonesSheet(
  BuildContext context, {
  required PinnedZones pins,
  required bool dayMode,
  required void Function(({double south, double west, double north, double east}) bounds) onShow,
  void Function(double lat, double lon)? onNavigate,
  double? Function()? distanceM,
  SpeedUnit unit = SpeedUnit.metric,
}) {
  final pal = Palette.of(dayMode);
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: pal.sheetBg,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 600),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
    builder: (ctx) => ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.8),
      child: SafeArea(
        child: ListenableBuilder(
          listenable: pins,
          builder: (ctx, _) => _PinnedList(
            pins: pins,
            dayMode: dayMode,
            unit: unit,
            distanceM: distanceM?.call(),
            onShow: (b) {
              Navigator.pop(ctx);
              onShow(b);
            },
            onNavigate: onNavigate == null
                ? null
                : (lat, lon) {
                    Navigator.pop(ctx);
                    onNavigate(lat, lon);
                  },
            onEmpty: () => Navigator.pop(ctx),
          ),
        ),
      ),
    ),
  );
}

class _PinnedList extends StatelessWidget {
  final PinnedZones pins;
  final bool dayMode;
  final SpeedUnit unit;
  final double? distanceM;
  final void Function(({double south, double west, double north, double east}) bounds) onShow;
  final void Function(double lat, double lon)? onNavigate;
  final VoidCallback onEmpty;

  const _PinnedList({
    required this.pins,
    required this.dayMode,
    required this.unit,
    required this.distanceM,
    required this.onShow,
    required this.onNavigate,
    required this.onEmpty,
  });

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(dayMode);
    final list = pins.pins;
    final common = pins.common;
    final area = common.area;
    final commonText = commonAreaText(common, distanceM: distanceM, unit: unit);
    final bad = pins.unavailableCount;

    Widget action(Key k, IconData icon, String text, VoidCallback onTap, {bool filled = false}) => filled
        ? FilledButton.icon(
            key: k,
            style: paletteActionStyle(pal),
            onPressed: onTap,
            icon: Icon(icon, size: 18),
            label: Text(text),
          )
        : OutlinedButton.icon(
            key: k,
            onPressed: onTap,
            icon: Icon(icon, size: 18, color: pal.textSecondary),
            label: Text(text, style: TextStyle(color: pal.textSecondary)),
            style: OutlinedButton.styleFrom(side: BorderSide(color: pal.border), overlayColor: pal.rippleMuted),
          );

    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
      children: [
        Text('Pinned zones (${list.length} of ${ZoneTuning.maxPinned})',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: pal.textPrimary)),
        if (list.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text('No zones pinned. Open a reference and tap "Pin zone".',
                style: TextStyle(color: pal.textSecondary)),
          ),
        if (commonText != null) ...[
          const SizedBox(height: 10),
          Text(commonText,
              key: const ValueKey('zonesCommonText'),
              style: TextStyle(fontSize: 14, color: area.isEmpty ? pal.textSecondary : pal.mapZoneCommon)),
          if (bad > 0)
            Text('Over the ${common.zones} zones shown; $bad unavailable not included.',
                style: TextStyle(fontSize: 12, color: pal.textDim)),
          if (common.estimated && !area.isEmpty)
            Text('Estimated from the drawn zones — check the program rules on site.',
                style: TextStyle(fontSize: 12, color: pal.textDim)),
          if (!area.isEmpty && area.inside != null) ...[
            const SizedBox(height: 8),
            Wrap(spacing: 10, runSpacing: 8, children: [
              if (onNavigate != null)
                action(const ValueKey('zonesNavigateCommon'), Icons.navigation_outlined, 'Navigate to common area',
                    () => onNavigate!(area.inside!.lat, area.inside!.lon),
                    filled: true),
              if (area.bounds != null)
                action(const ValueKey('zonesShowCommon'), Icons.center_focus_strong, 'Show on map',
                    () => onShow(area.bounds!)),
            ]),
          ],
        ],
        const SizedBox(height: 8),
        for (final p in list) _row(context, pal, p),
        if (list.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(spacing: 10, runSpacing: 8, children: [
            action(const ValueKey('zonesToggleAll'), pins.visible ? Icons.visibility_off : Icons.visibility,
                pins.visible ? 'Hide all' : 'Show all', () => pins.setVisible(!pins.visible)),
            OutlinedButton.icon(
              key: const ValueKey('zonesClearAll'),
              onPressed: () async {
                final ok = await confirmClearPins(context, dayMode: dayMode, count: pins.pins.length);
                if (ok) {
                  pins.clear();
                  onEmpty();
                }
              },
              icon: Icon(Icons.delete_sweep_outlined, size: 18, color: pal.emergency),
              label: Text('Clear all', style: TextStyle(color: pal.emergency)),
              style: OutlinedButton.styleFrom(side: BorderSide(color: pal.emergency), overlayColor: pal.rippleMuted),
            ),
          ]),
        ],
      ],
    );
  }

  Widget _row(BuildContext context, Palette pal, PinnedZoneRef p) {
    final s = pins.stateOf(p.key);
    final canRetry = s.status == ZoneStatus.unavailable && s.plan?.source == ZoneSource.park;
    return InkWell(
      key: ValueKey('zonesRow:${p.key}'),
      onTap: () {
        final shape = s.shape;
        final b = shape != null ? regionBounds(regionOfShape(shape)) : null;
        onShow(b ?? (south: p.lat - 0.005, west: p.lon - 0.005, north: p.lat + 0.005, east: p.lon + 0.005));
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          PoiTag(p.category, dayMode: dayMode, fontSize: 11),
          const SizedBox(width: 8),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14, color: pal.textPrimary, fontWeight: FontWeight.w600)),
              Text(pinStatusText(s),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: pal.textDim)),
            ]),
          ),
          if (canRetry)
            TextButton(
              key: ValueKey('zonesRetry:${p.key}'),
              onPressed: () => pins.retry(p.key),
              child: Text('Retry', style: TextStyle(color: pal.textSecondary)),
            ),
          IconButton(
            key: ValueKey('zonesUnpin:${p.key}'),
            tooltip: 'Unpin',
            icon: Icon(Icons.close, color: pal.textDim),
            onPressed: () => pins.unpin(p.key),
          ),
        ]),
      ),
    );
  }
}

/// Results of "Find overlapping" for [base]: each overlapping reference
/// (program, code, name, "overlaps" / "overlaps (estimated)", distance) with
/// a one-tap pin, then the parks that could not be checked.
Future<void> showOverlapResults(
  BuildContext context, {
  required PoiHit base,
  required OverlapSearch search,
  required PinnedZones pins,
  required bool dayMode,
  SpeedUnit unit = SpeedUnit.metric,
}) {
  final pal = Palette.of(dayMode);
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: pal.sheetBg,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 600),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
    builder: (ctx) => ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.8),
      child: SafeArea(
        child: ListenableBuilder(
          listenable: pins,
          builder: (ctx, _) {
            final over = search.overlapping, unknown = search.unknown;
            final cats = search.categories.map((c) => c.tag).join(', ');
            Widget row(OverlapResult r) {
              final pinned = pins.isPinned(r.hit);
              final sub = r.overlaps == true
                  ? 'Overlaps${r.estimated ? ' (estimated)' : ''} · ${formatDistanceUnit(r.hit.distKm, unit)} away'
                  : '${pinStatusText(r.zone)} — overlap unknown';
              return Padding(
                key: ValueKey('overlapRow:${PinnedZoneRef.keyOfHit(r.hit)}'),
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(children: [
                  PoiTag(r.hit.category, dayMode: dayMode, fontSize: 11),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(r.hit.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 14, color: pal.textPrimary, fontWeight: FontWeight.w600)),
                      Text(sub, style: TextStyle(fontSize: 12, color: pal.textDim)),
                    ]),
                  ),
                  IconButton(
                    key: ValueKey('overlapPin:${PinnedZoneRef.keyOfHit(r.hit)}'),
                    tooltip: pinned ? 'Unpin zone' : 'Pin zone',
                    icon: Icon(pinned ? Icons.push_pin : Icons.push_pin_outlined,
                        color: pinned ? pal.mapZonePin : (pins.isFull ? pal.textFaint : pal.textSecondary)),
                    onPressed: pinned
                        ? () => pins.unpin(PinnedZoneRef.keyOfHit(r.hit))
                        : pins.isFull
                            ? null
                            : () => pins.pin(r.hit, current: r.zone),
                  ),
                ]),
              );
            }

            return ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
              children: [
                Text('Zones overlapping ${base.ref!.ref}',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: pal.textPrimary)),
                const SizedBox(height: 4),
                Text(
                    'Checked ${search.checked} reference${search.checked == 1 ? '' : 's'} near the zone'
                    '${cats.isEmpty ? '' : ' ($cats — programs shown on the map)'}.'
                    '${search.offline ? ' Offline: parks only from saved boundaries.' : ''}',
                    style: TextStyle(fontSize: 12, color: pal.textDim)),
                if (pins.isFull)
                  Text('${ZoneTuning.maxPinned} zones pinned (the maximum).',
                      style: TextStyle(fontSize: 12, color: pal.textDim)),
                const SizedBox(height: 8),
                if (over.isEmpty)
                  Padding(
                    key: const ValueKey('overlapNone'),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text('No overlapping zones found.', style: TextStyle(color: pal.textSecondary)),
                  ),
                for (final r in over) row(r),
                if (unknown.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text('NOT CHECKED',
                      style: TextStyle(fontSize: 11, color: pal.textDim, letterSpacing: 2, fontWeight: FontWeight.w700)),
                  for (final r in unknown) row(r),
                ],
              ],
            );
          },
        ),
      ),
    ),
  );
}
