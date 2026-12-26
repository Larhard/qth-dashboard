import 'package:flutter/material.dart';
import '../theme/palette.dart';
import '../utils/formatting.dart';
import 'arrow_widget.dart';
import 'compass_painters.dart';
import 'dashboard_vm.dart';

/// The heading block: bearing arrow + relative POI ring (arrow or wind-rose mode),
/// the large degree readout, speed, and the GPS-lock / pocket-lock indicator row.
/// Long-press gestures cycle arrow mode, heading source, and speed unit.
/// Presentational — all data + callbacks come from [DashboardVm]/[DashboardActions].
///
/// Glance-and-go (S26): a larger, thicker dial ([dialSize]); heading and speed
/// in bold primary figures; [driving] makes the speed larger still. The lock
/// row and TRK line stay small and quiet.
class HeadingSection extends StatelessWidget {
  final DashboardVm vm;
  final DashboardActions actions;
  final bool landscape;
  final bool driving;

  const HeadingSection({
    super.key,
    required this.vm,
    required this.actions,
    required this.landscape,
    this.driving = false,
  });

  /// Compass dial size (dp).
  static double dialSize({required bool landscape}) => landscape ? 84 : 96;

  /// Speed font size (dp).
  static double speedFontSize({required bool landscape, required bool driving}) =>
      landscape ? (driving ? 28 : 24) : (driving ? 36 : 30);

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(vm.dayMode);
    final degFont = landscape ? 52.0 : 64.0;
    final speedFont = speedFontSize(landscape: landscape, driving: driving);
    final lockFont = landscape ? 12.0 : 14.0;

    // The readout follows the live heading on its own (compass ticks rebuild
    // this Text, not the dashboard); its own layer keeps the repaint small.
    final degStyle = TextStyle(
        fontSize: degFont, fontWeight: FontWeight.w900, color: vm.headingColor, height: 1.0);
    final degrees = GestureDetector(
      onLongPress: actions.toggleHeadingSource,
      behavior: HitTestBehavior.opaque,
      child: RepaintBoundary(
        child: vm.headingValid
            ? vm.withHeading((h) => Text('${h.round()}°',
                key: const ValueKey('dashHeading'), textAlign: TextAlign.start, style: degStyle))
            : Text('---', key: const ValueKey('dashHeading'), textAlign: TextAlign.start, style: degStyle),
      ),
    );

    final speed = GestureDetector(
      onLongPress: actions.cycleSpeedUnit,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text(formatSpeed(vm.position.speed, vm.speedUnit),
            key: const ValueKey('dashSpeed'),
            maxLines: 1,
            style: TextStyle(
                fontSize: speedFont, fontWeight: FontWeight.w800,
                color: driving ? pal.textPrimary : pal.textSecondary, height: 1.15,
                fontFeatures: const [FontFeature.tabularFigures()])),
      ),
    );

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        _compass(dialSize(landscape: landscape)),
        SizedBox(width: landscape ? 12 : 18),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: landscape ? MainAxisSize.min : MainAxisSize.max,
            children: [
              // Landscape pins the degrees to a fixed width so the row doesn't
              // shift as the digit count changes (9° → 10° → 359°).
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: landscape ? SizedBox(width: 120, child: degrees) : degrees,
              ),
              speed,
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: _lockMode(pal, sourceFontSize: lockFont, trkFontSize: lockFont),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // Bearing arrow + relative POI ring. Identical in both orientations.
  // Its own layer (RepaintBoundary): compass ticks repaint the dial only.
  Widget _compass(double dial) {
    final arrow = BearingRingPainter.arrowSize(dial);
    final live = vm.headingListenable;
    return GestureDetector(
      onLongPress: actions.toggleHeadingArrowMode,
      behavior: HitTestBehavior.opaque,
      child: RepaintBoundary(child: SizedBox(
        key: const ValueKey('dashDial'),
        width: dial,
        height: dial,
        child: Stack(alignment: Alignment.center, children: [
          // Wind-rose: the ring rotates with the primary heading and carries the
          // secondary (MAG) dash, so it listens to both live values.
          // Arrow mode: north-up static ring (repaints only when markers change).
          if (vm.windRose)
            Positioned.fill(child: ListenableBuilder(
              listenable: live == null ? vm.compassNotifier : Listenable.merge([vm.compassNotifier, live]),
              builder: (_, __) {
                final compassBearing = vm.compassNotifier.value;
                final sec = vm.sourceAuto
                    ? compassBearing
                    : (vm.trackBearing ?? vm.lastValidGpsHeading);
                return CustomPaint(
                  painter: BearingRingPainter(
                    primaryHeading: live?.value ?? vm.heading, markers: vm.markers, dayMode: vm.dayMode,
                    windRoseMode: true, secondaryBearing: sec,
                    secondaryColor: vm.secondaryHeadingColor,
                  ),
                );
              },
            ))
          else
            Positioned.fill(child: CustomPaint(
              painter: BearingRingPainter(
                  primaryHeading: vm.heading, markers: vm.markers, dayMode: vm.dayMode, paintMarkers: false),
            )),
          // Arrow mode only — both arrows. Wind-rose shows no arrows.
          if (!vm.windRose) ...[
            ValueListenableBuilder<double>(
              valueListenable: vm.compassNotifier,
              builder: (_, compassBearing, __) {
                final sb = vm.sourceAuto
                    ? compassBearing
                    : (vm.trackBearing ?? vm.lastValidGpsHeading);
                if (sb == null) return const SizedBox.shrink();
                // Always dim the secondary arrow so it's distinguishable from the
                // primary, including in night mode.
                return Opacity(opacity: 0.38,
                    child: ArrowWidget(bearingDeg: sb, color: vm.secondaryHeadingColor, size: arrow));
              },
            ),
            vm.withHeading((h) => ArrowWidget(bearingDeg: h, color: vm.headingColor, size: arrow)),
            // Markers above the arrows: one moved inward is not hidden.
            Positioned.fill(child: IgnorePointer(child: CustomPaint(
              painter: BearingRingPainter(
                  primaryHeading: vm.heading, markers: vm.markers, dayMode: vm.dayMode, paintDial: false),
            ))),
          ],
        ]),
      )),
    );
  }

  // GPS-lock + pocket-lock indicators (long-press each to toggle) and TRK row.
  Widget _lockMode(Palette pal, {required double sourceFontSize, required double trkFontSize}) {
    final cText2 = pal.textSecondary;
    final cText3 = pal.pick(kDFg2, kN3);
    final live = pal.port;
    final save = pal.pick(kDAmb, kN3);
    final modeColor = vm.gpsOnLock ? live : save;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(mainAxisSize: MainAxisSize.min, children: [
          GestureDetector(
            onLongPress: actions.toggleGpsLock,
            behavior: HitTestBehavior.opaque,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text(vm.sourceLabel,
                  style: TextStyle(fontSize: sourceFontSize, color: cText2, letterSpacing: 2.5)),
              const SizedBox(width: 6),
              Icon(vm.gpsOnLock ? Icons.gps_fixed : Icons.gps_off,
                  size: sourceFontSize - 1, color: modeColor),
              Text('@', style: TextStyle(fontSize: sourceFontSize - 2, color: modeColor, height: 1.0)),
              Icon(Icons.lock, size: sourceFontSize - 1, color: modeColor),
            ]),
          ),
          const SizedBox(width: 8),
          GestureDetector(
            onLongPress: actions.togglePocketLock,
            behavior: HitTestBehavior.opaque,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.smartphone, size: sourceFontSize,
                  color: vm.pocketLockEnabled ? live : cText3),
              Icon(vm.pocketLockEnabled ? Icons.lock : Icons.lock_open,
                  size: sourceFontSize - 1, color: vm.pocketLockEnabled ? live : cText3),
              Text('@', style: TextStyle(
                  fontSize: sourceFontSize - 2,
                  color: vm.pocketLockEnabled ? live : cText3, height: 1.0)),
              Icon(Icons.sensors, size: sourceFontSize - 1,
                  color: vm.pocketLockEnabled ? live : cText3),
            ]),
          ),
        ]),
        Text(
          vm.trackBearing != null ? 'TRK ${vm.trackBearing!.round()}°' : 'TRK ---',
          style: TextStyle(fontSize: trkFontSize, color: cText3, letterSpacing: 1.5),
        ),
      ],
    );
  }
}
