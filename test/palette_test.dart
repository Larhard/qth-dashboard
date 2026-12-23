import 'package:flutter/material.dart' show Color, Colors;
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/theme/palette.dart';

/// Returns true when a colour is "pure red or black": green and blue channels
/// are both zero (it lies on the line #000000 → #FF0000).
bool _pureRedOrBlack(Color c) {
  final argb = c.toARGB32();
  final green = (argb >> 8) & 0xFF;
  final blue = argb & 0xFF;
  return green == 0 && blue == 0;
}

void main() {
  // The single most important UI invariant (constitution §4): night mode emits
  // ONLY long-wavelength red light, so it never destroys night-adapted vision.
  // Any green/blue leak is a safety bug — this test fails the build if one appears.
  group('night palette is STRICT pure red (g=0, b=0)', () {
    const nightConstants = <String, Color>{
      'kN0': kN0, 'kN1': kN1, 'kN2': kN2, 'kN3': kN3, 'kN4': kN4,
      'kNBg': kNBg, 'kNDiv': kNDiv, 'kNSheet': kNSheet,
      'kNEmgRing': kNEmgRing, 'kNEmgRingDim': kNEmgRingDim, 'kNEmgArc': kNEmgArc,
      'kNMapAccuracy': kNMapAccuracy,
    };
    nightConstants.forEach((name, c) {
      test('$name has no green/blue channel', () {
        expect(_pureRedOrBlack(c), isTrue,
            reason: '$name = ${c.toARGB32().toRadixString(16)} leaks green/blue light');
      });
    });

    test('every Palette night-mode role resolves to pure red or black', () {
      const p = Palette(false); // night
      final roles = <String, Color>{
        'textPrimary': p.textPrimary, 'textSecondary': p.textSecondary,
        'textTertiary': p.textTertiary, 'textDim': p.textDim, 'textFaint': p.textFaint,
        'gps': p.gps, 'gpsLabel': p.gpsLabel, 'trk': p.trk, 'emergency': p.emergency,
        'nav': p.nav, 'navLabel': p.navLabel, 'stale': p.stale,
        'amber': p.amber, 'amberLabel': p.amberLabel, 'port': p.port, 'portLabel': p.portLabel,
        'tileBg': p.tileBg, 'cardBg': p.cardBg, 'sheetBg': p.sheetBg, 'snackBg': p.snackBg,
        'divider': p.divider, 'border': p.border, 'focus': p.focus,
        'rippleMuted': p.rippleMuted,
        'emergencyTagFill': p.emergencyTagFill, 'emergencyTagText': p.emergencyTagText,
        'emergencyTagBorder': p.emergencyTagBorder,
        'actionFill': p.actionFill, 'actionText': p.actionText, 'actionBorder': p.actionBorder,
        for (final lit in [true, false]) ...{
          'alarmBg($lit)': p.alarmBg(lit), 'alarmFg($lit)': p.alarmFg(lit), 'alarmHint($lit)': p.alarmHint(lit),
        },
        'bandSegment(bcn)': p.bandSegment('bcn'),
        'mapZoneCommon': p.mapZoneCommon, 'mapZonePin': p.mapZonePin, 'mapZoneInside': p.mapZoneInside,
        'inZoneOnBadge': p.inZoneOnBadge, 'dialRing': p.dialRing, 'dialNorth': p.dialNorth,
        'ringIdle': p.ringIdle, 'ringActive': p.ringActive, 'ringArc': p.ringArc,
        // Map roles (basemap, overlays, attribution).
        'mapWater': p.mapWater, 'mapLand': p.mapLand, 'mapLake': p.mapLake,
        'mapRiver': p.mapRiver, 'mapCoast': p.mapCoast, 'mapBorder': p.mapBorder,
        'mapPosition': p.mapPosition, 'mapAccuracy': p.mapAccuracy,
        'mapRoute': p.mapRoute, 'mapWaypoint': p.mapWaypoint, 'mapAnchor': p.mapAnchor,
        'mapLabel': p.mapLabel, 'mapLabelHalo': p.mapLabelHalo, 'mapClusterText': p.mapClusterText,
        'mapAttributionBg': p.mapAttributionBg, 'mapAttributionText': p.mapAttributionText,
        // Nearby-POI category colours (every city tier and ham program).
        for (final c in PoiCategory.values) ...{
          'poi(${c.id})': p.poi(c),
          'poiSub(${c.id})': p.poiSub(c),
        },
      };
      final leaks = roles.entries
          .where((e) => !_pureRedOrBlack(e.value))
          .map((e) => e.key)
          .toList();
      expect(leaks, isEmpty,
          reason: 'these night roles leak green/blue light: $leaks');
    });
  });

  // Night brightness rule: prominence from bright text / thin outlines, never
  // from a large area filled with kN0 / kN1 (night_pixels_test checks pixels).
  test('night: fills behind emergency tags, actions and the alarm are dim', () {
    const p = Palette(false);
    final lit = [kN0, kN1];
    expect(lit.contains(p.emergencyTagFill), isFalse);
    expect(lit.contains(p.actionFill), isFalse);
    expect(lit.contains(p.alarmBg(true)) || lit.contains(p.alarmBg(false)), isFalse,
        reason: 'the alarm strobe never fills the screen with kN0 / kN1');
    // …while the emergency text stays the brightest thing on screen.
    expect(p.emergencyTagText, kN0);
    expect(p.emergencyTagBorder, kN0);
    expect(p.alarmFg(true), kN0);
    expect(p.alarmFg(false), kN0);
    // Hint text stays readable on both strobe phases (not equal to the fill).
    expect(p.alarmHint(false), isNot(p.alarmBg(false)));
  });

  test('day: EMCOM tag and action button keep the inverted solid style', () {
    const p = Palette(true);
    expect(p.emergencyTagFill, kDEmg);
    expect(p.emergencyTagText, Colors.black);
    expect(p.actionFill, kDNav);
    expect(p.actionText, Colors.black);
    // Day alarm strobe unchanged: white ↔ kDEmg at 90 %.
    expect(p.alarmBg(true), kDFg0);
    expect(p.alarmBg(false).toARGB32(), kDEmg.withValues(alpha: 0.9).toARGB32());
    expect(p.alarmHint(true).toARGB32(), kDEmg.withValues(alpha: 0.55).toARGB32());
    expect(p.alarmHint(false).toARGB32(), Colors.white38.toARGB32());
  });

  test('day map: land, water and line colours are distinguishable', () {
    const p = Palette(true);
    final c = {p.mapWater, p.mapLand, p.mapRiver, p.mapCoast, p.mapBorder};
    expect(c.length, 5);
  });

  test('night map: land is distinguishable from water', () {
    const p = Palette(false);
    expect(p.mapLand, isNot(p.mapWater));
  });

  test('every POI category has a distinct day colour', () {
    const p = Palette(true);
    final colours = {for (final c in PoiCategory.values) p.poi(c).toARGB32()};
    expect(colours.length, PoiCategory.values.length);
  });

  group('Palette resolver behaviour', () {
    test('Palette.of selects the right mode', () {
      expect(Palette.of(true).day, isTrue);
      expect(Palette.of(false).day, isFalse);
    });

    test('Palette.of is allocation-free (returns const singletons)', () {
      expect(identical(Palette.of(true), Palette.of(true)), isTrue);
      expect(identical(Palette.of(false), Palette.of(false)), isTrue);
    });

    test('pick() returns the day colour in day mode, night colour at night', () {
      expect(Palette.of(true).pick(kDGps, kN1), kDGps);
      expect(Palette.of(false).pick(kDGps, kN1), kN1);
    });

    test('day-mode roles use the semantic day palette', () {
      const p = Palette(true);
      expect(p.emergency, kDEmg);
      expect(p.gps, kDGps);
      expect(p.tileBg, Colors.black);
    });
  });
}
