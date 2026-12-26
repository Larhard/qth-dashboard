/// POI details in the planner: the phone app's own detail sheets
/// ([RefDetailSheet] — points, activation zone, QSOs needed, rules, reference
/// link — and [CityDetailSheet]) in a bottom sheet, plus "Add as waypoint".
library;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart' show Position;

import '../models/poi_hit.dart';
import '../services/activation_zone_service.dart' show ZoneState;
import '../settings/display_settings.dart';
import '../theme/palette.dart';
import '../utils/formatting.dart' show loadSpeedUnit;
import '../widgets/city_detail_sheet.dart';
import '../widgets/keyboard_nav.dart';
import '../widgets/ref_detail_sheet.dart';

/// Shows [hit] in a bottom sheet (max [maxWidth] wide on a desktop window).
/// Completes when the sheet is closed.
Future<void> showPlannerPoiDetails(
  BuildContext context, {
  required PoiHit hit,
  required bool dayMode,
  required VoidCallback onAddWaypoint,
  void Function(List<PoiHit> hits, double radiusM)? onShowPlaygrounds,
  Position? position,
  ValueListenable<ZoneState>? zone,
  Widget? zoneActions,
  double maxWidth = 600,
  ScaffoldState? scaffold,
  double? maxHeight,
  ValueChanged<PersistentBottomSheetController>? onSheet,
}) {
  final p = Palette.of(dayMode);
  // Non-modal (from the search results): a persistent sheet of [scaffold],
  // at most [maxHeight] — the map and the result list above it stay usable,
  // so the next result can be clicked right away (it replaces this sheet).
  if (scaffold != null) {
    late final PersistentBottomSheetController ctrl;
    ctrl = scaffold.showBottomSheet(
      (ctx) => ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: maxHeight ?? double.infinity),
        child: PlannerPoiDetails(
          key: const ValueKey('poi_details_nonmodal'),
          hit: hit,
          dayMode: dayMode,
          position: position,
          zone: zone,
          zoneActions: zoneActions,
          autofocus: false, // the keyboard stays in the search box / on the map
          onAddWaypoint: () {
            ctrl.close();
            onAddWaypoint();
          },
          onShowPlaygrounds: onShowPlaygrounds == null
              ? null
              : (hits, r) {
                  ctrl.close();
                  onShowPlaygrounds(hits, r);
                },
        ),
      ),
      backgroundColor: p.sheetBg,
      constraints: BoxConstraints(maxWidth: maxWidth),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
    );
    onSheet?.call(ctrl);
    return ctrl.closed;
  }
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: p.sheetBg,
    isScrollControlled: true,
    useSafeArea: true, // below a phone's notch / status bar
    constraints: BoxConstraints(maxWidth: maxWidth),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
    builder: (ctx) => PlannerPoiDetails(
      hit: hit,
      dayMode: dayMode,
      position: position,
      zone: zone,
      zoneActions: zoneActions,
      onAddWaypoint: () {
        Navigator.pop(ctx);
        onAddWaypoint();
      },
      onShowPlaygrounds: onShowPlaygrounds == null
          ? null
          : (hits, r) {
              Navigator.pop(ctx);
              onShowPlaygrounds(hits, r);
            },
    ),
  );
}

/// The detail sheet with an "Add as waypoint" button floating at its bottom
/// right; the sheet's content ends with room for it, so the button never covers
/// a row or the sheet's own buttons. Distance-dependent rows show only with
/// [position] ("Use my location" on; [hit] then measured from it).
class PlannerPoiDetails extends StatelessWidget {
  final PoiHit hit;
  final bool dayMode;
  final VoidCallback onAddWaypoint;
  final void Function(List<PoiHit> hits, double radiusM)? onShowPlaygrounds;

  /// The map's zone of the selected POI (shown as "On the map: …").
  final ValueListenable<ZoneState>? zone;

  /// "Pin zone" / "Find overlapping" (ZonePinActions); null: none.
  final Widget? zoneActions;

  /// The browser's position ("Use my location"); null: none.
  final Position? position;

  /// Takes the keyboard when shown (a modal sheet); not a non-modal one.
  final bool autofocus;
  const PlannerPoiDetails(
      {super.key,
      this.autofocus = true,
      required this.hit,
      required this.dayMode,
      required this.onAddWaypoint,
      this.onShowPlaygrounds,
      this.position,
      this.zone,
      this.zoneActions});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final sheet = hit.isRef
        ? RefDetailSheet(
            hit: hit,
            dayMode: dayMode,
            position: position,
            speedUnit: loadSpeedUnit(),
            coordFormat: loadCoordFormat(),
            locatorType: loadLocatorType(),
            bottomInset: RefDetailSheet.floatingActionInset,
            onShowPlaygrounds: onShowPlaygrounds,
            zone: zone,
            zoneActions: zoneActions)
        : CityDetailSheet(
            nc: (city: hit.city!, distKm: hit.distKm, bearingDeg: hit.bearingDeg),
            dayMode: dayMode,
            position: position,
            speedUnit: loadSpeedUnit(),
            coordFormat: loadCoordFormat(),
            locatorType: loadLocatorType(),
            bottomInset: RefDetailSheet.floatingActionInset);
    // Keyboard: a adds it as a waypoint; j k / Tab reach the sheet's buttons
    // (the app shell); Esc / q close.
    return DialogKeys(
      autofocus: autofocus,
      keys: {const KeyChord.char('a'): onAddWaypoint},
      child: Stack(
      children: [
        sheet,
        Positioned(
          right: 16,
          bottom: 16 + MediaQuery.paddingOf(context).bottom,
          child: FilledButton.icon(
            key: const ValueKey('poi_add'),
            style: FilledButton.styleFrom(
              backgroundColor: p.nav.withValues(alpha: 0.25),
              foregroundColor: p.textPrimary,
              side: BorderSide(color: p.nav),
            ),
            onPressed: onAddWaypoint,
            icon: const Icon(Icons.add_location_alt_outlined, size: 18),
            label: keyLabel('a', 'Add as waypoint', dayMode: dayMode),
          ),
        ),
      ],
      ),
    );
  }
}
