import 'package:flutter/foundation.dart' show ValueListenable, immutable;
import 'package:flutter/widgets.dart';
import 'package:flutter/material.dart' show Colors;
import 'package:geolocator/geolocator.dart';
import '../models/poi_hit.dart';
import '../settings/display_settings.dart';
import '../utils/formatting.dart' show SpeedUnit;
import 'compass_painters.dart' show BearingMarker;

/// What the dashboard sections need to render and what they can do.
///
/// [DashboardVm] is an immutable snapshot of the display state, rebuilt by
/// `_HomeScreenState.build()` each frame. [DashboardActions] bundles the action
/// callbacks (stable). Section widgets take `(vm, actions)` instead of a dozen
/// individual parameters, so the screen↔section boundary is one clear contract.
///
/// Sections derive their own *trivial* palette colours from `vm.dayMode`; the VM
/// carries only the colours that need screen-side logic (heading source, POI category).

/// The dashboard's 1 Hz tick as seen by the widgets that show time: [seq]
/// changes every tick (the clock row, MOB elapsed time), [staleSec] is the
/// seconds since the last GPS fix. Driving those rows through a listenable
/// rebuilds them alone each second instead of the whole dashboard.
typedef DashTick = ({int seq, int staleSec});

/// Which card a hold-to-clear gesture targets (MOB vs nav waypoint).
enum WptHoldTarget { emergency, nav }

@immutable
class DashboardActions {
  final VoidCallback toggleHeadingArrowMode;
  final VoidCallback toggleHeadingSource;
  final VoidCallback toggleCoordFormat;
  final VoidCallback toggleLocatorType;
  final VoidCallback toggleTimeZone;
  final VoidCallback cycleSpeedUnit;
  /// Long-press on the POI section: next active category.
  final VoidCallback cyclePoi;
  /// Long-press on the second POI row: its next category.
  final VoidCallback cycleSecondPoi;
  final VoidCallback toggleGpsLock;
  final VoidCallback togglePocketLock;
  final VoidCallback openWaypoints;
  final VoidCallback addMob;
  final void Function(String text) copy;
  final void Function(PoiHit hit) showPoiDetails;
  final void Function(WptHoldTarget target) startClear;
  final VoidCallback cancelClear;

  const DashboardActions({
    required this.toggleHeadingArrowMode,
    required this.toggleHeadingSource,
    required this.toggleCoordFormat,
    required this.toggleLocatorType,
    required this.toggleTimeZone,
    required this.cycleSpeedUnit,
    required this.cyclePoi,
    this.cycleSecondPoi = _noop,
    required this.toggleGpsLock,
    required this.togglePocketLock,
    required this.openWaypoints,
    required this.addMob,
    required this.copy,
    required this.showPoiDetails,
    required this.startClear,
    required this.cancelClear,
  });

  static void _noop() {}
}

@immutable
class DashboardVm {
  // Display modes / settings.
  final bool dayMode;
  final bool timeUtc;
  final SpeedUnit speedUnit;
  final LocatorType locatorType;
  final CoordFormat coordFormat;
  final bool gpsOnLock;
  final bool pocketLockEnabled;

  // Hold-to-clear gesture state (MOB / nav waypoint cards).
  final WptHoldTarget? holdTarget;
  final double clearProgress;

  // Position + heading.
  final Position position;
  final double heading; // primary heading value (already source-resolved)
  final Color headingColor; // colour for the primary source
  final Color secondaryHeadingColor;
  final String sourceLabel; // 'GPS' / 'TRK' / 'MAG'
  final bool headingValid; // false → show '---'
  final bool windRose; // heading arrow mode
  final bool sourceAuto; // heading source mode == auto
  final double? trackBearing;
  final double? lastValidGpsHeading;
  final ValueListenable<double> compassNotifier;
  final List<BearingMarker> markers; // compass-ring targets (shape per type)

  // Nearest point of interest of the current category (city, port, or ham
  // reference); null while nothing is active or a reference table is loading.
  final PoiHit? nearestPoi;
  final Color poiColor;
  final Color poiSubColor;

  // The optional second POI row (Settings → Dashboard): nearest POI of another
  // category, shown smaller below the first; null when off or loading.
  final PoiHit? secondPoi;
  final Color poi2Color;
  final Color poi2SubColor;

  // Coordinate / locator / clock display caches.
  final String latStr;
  final String lonStr;
  final String locStr;
  final double altMeters;
  final double accuracyMeters;
  final Duration gpsClockOffset;
  final int gpsStaleSeconds;

  /// The primary heading, updated at compass rate without rebuilding the
  /// dashboard: the dial, the degree readout and every bearing arrow listen to
  /// it. Null (tests, previews): [heading] is used as is.
  final ValueListenable<double>? headingListenable;

  /// The 1 Hz tick ([DashTick]); null: the clock / stale rows use the snapshot
  /// ([gpsStaleSeconds], `DateTime.now()` at build).
  final ValueListenable<DashTick>? tick;

  /// When the MOB point was taken from a stale fix and no fresh fix has
  /// replaced it yet: when that fix was received (the card shows its age).
  final DateTime? mobStaleSince;

  const DashboardVm({
    required this.dayMode,
    required this.timeUtc,
    required this.speedUnit,
    required this.locatorType,
    required this.coordFormat,
    required this.gpsOnLock,
    required this.pocketLockEnabled,
    required this.holdTarget,
    required this.clearProgress,
    required this.position,
    required this.heading,
    required this.headingColor,
    required this.secondaryHeadingColor,
    required this.sourceLabel,
    required this.headingValid,
    required this.windRose,
    required this.sourceAuto,
    required this.trackBearing,
    required this.lastValidGpsHeading,
    required this.compassNotifier,
    required this.markers,
    required this.nearestPoi,
    required this.poiColor,
    required this.poiSubColor,
    this.secondPoi,
    this.poi2Color = Colors.transparent, // set whenever [secondPoi] is
    this.poi2SubColor = Colors.transparent,
    required this.latStr,
    required this.lonStr,
    required this.locStr,
    required this.altMeters,
    required this.accuracyMeters,
    required this.gpsClockOffset,
    required this.gpsStaleSeconds,
    this.headingListenable,
    this.tick,
    this.mobStaleSince,
  });
}

extension DashboardVmLive on DashboardVm {
  /// [builder] with the live primary heading: rebuilt alone on compass ticks
  /// when [DashboardVm.headingListenable] is set.
  Widget withHeading(Widget Function(double heading) builder) {
    final l = headingListenable;
    return l == null
        ? builder(heading)
        : ValueListenableBuilder<double>(valueListenable: l, builder: (_, h, __) => builder(h));
  }

  /// [builder] with the current tick: rebuilt alone every second when
  /// [DashboardVm.tick] is set.
  Widget withTick(Widget Function(int staleSec) builder) {
    final t = tick;
    return t == null
        ? builder(gpsStaleSeconds)
        : ValueListenableBuilder<DashTick>(valueListenable: t, builder: (_, v, __) => builder(v.staleSec));
  }
}
