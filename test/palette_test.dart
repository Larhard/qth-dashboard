import 'dart:math' as math;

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

  // User request 2026-12-26: no two categories may look alike (playgrounds
  // read as large cities). Perceptual distance CIEDE2000 between every pair
  // of POI day colours, and against the red map waypoint marker.
  test('POI day colours are perceptually distinct (CIEDE2000) and none is waypoint red', () {
    const p = Palette(true);
    final cats = PoiCategory.values;
    final close = <String>[];
    for (var i = 0; i < cats.length; i++) {
      for (var j = i + 1; j < cats.length; j++) {
        final d = _de2000(p.poi(cats[i]), p.poi(cats[j]));
        if (d < 12) close.add('${cats[i].name}-${cats[j].name} ${d.toStringAsFixed(1)}');
      }
      final w = _de2000(p.poi(cats[i]), p.mapWaypoint);
      if (w < 20) close.add('${cats[i].name}-waypoint ${w.toStringAsFixed(1)}');
    }
    expect(close, isEmpty);
  });

  test('POI day colours keep the black cluster count readable (>= 6:1)', () {
    const p = Palette(true);
    for (final c in PoiCategory.values) {
      final l = p.poi(c).computeLuminance();
      expect((l + 0.05) / 0.05, greaterThanOrEqualTo(6), reason: c.name);
    }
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

/// CIEDE2000 colour difference (sRGB, D65).
double _de2000(Color x, Color y) {
  List<double> lab(Color c) {
    double lin(double v) => v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    final r = lin(c.r), g = lin(c.g), b = lin(c.b);
    final xx = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047;
    final yy = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    final zz = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883;
    double f(double t) => t > 0.008856 ? math.pow(t, 1 / 3).toDouble() : 7.787 * t + 16 / 116;
    return [116 * f(yy) - 16, 500 * (f(xx) - f(yy)), 200 * (f(yy) - f(zz))];
  }

  double rad(double d) => d * math.pi / 180;
  double deg(double r) => r * 180 / math.pi;
  final a = lab(x), b = lab(y);
  final c1 = math.sqrt(a[1] * a[1] + a[2] * a[2]), c2 = math.sqrt(b[1] * b[1] + b[2] * b[2]);
  final cb = (c1 + c2) / 2;
  final cb7 = math.pow(cb, 7);
  final g = 0.5 * (1 - math.sqrt(cb7 / (cb7 + math.pow(25, 7))));
  final a1 = (1 + g) * a[1], a2 = (1 + g) * b[1];
  final c1p = math.sqrt(a1 * a1 + a[2] * a[2]), c2p = math.sqrt(a2 * a2 + b[2] * b[2]);
  final h1 = (deg(math.atan2(a[2], a1)) + 360) % 360, h2 = (deg(math.atan2(b[2], a2)) + 360) % 360;
  final dl = b[0] - a[0], dc = c2p - c1p;
  var dh = h2 - h1;
  if (c1p * c2p == 0) {
    dh = 0;
  } else if (dh > 180) {
    dh -= 360;
  } else if (dh < -180) {
    dh += 360;
  }
  final dH = 2 * math.sqrt(c1p * c2p) * math.sin(rad(dh / 2));
  final lb = (a[0] + b[0]) / 2, cbp = (c1p + c2p) / 2;
  double hb;
  if (c1p * c2p == 0) {
    hb = h1 + h2;
  } else if ((h1 - h2).abs() <= 180) {
    hb = (h1 + h2) / 2;
  } else {
    hb = h1 + h2 < 360 ? (h1 + h2 + 360) / 2 : (h1 + h2 - 360) / 2;
  }
  final t = 1 - 0.17 * math.cos(rad(hb - 30)) + 0.24 * math.cos(rad(2 * hb)) + 0.32 * math.cos(rad(3 * hb + 6)) -
      0.20 * math.cos(rad(4 * hb - 63));
  final dth = 30 * math.exp(-math.pow((hb - 275) / 25, 2));
  final cbp7 = math.pow(cbp, 7);
  final rc = 2 * math.sqrt(cbp7 / (cbp7 + math.pow(25, 7)));
  final sl = 1 + 0.015 * math.pow(lb - 50, 2) / math.sqrt(20 + math.pow(lb - 50, 2));
  final sc = 1 + 0.045 * cbp, sh = 1 + 0.015 * cbp * t;
  final rt = -math.sin(rad(2 * dth)) * rc;
  return math.sqrt(math.pow(dl / sl, 2) + math.pow(dc / sc, 2) + math.pow(dH / sh, 2) + rt * (dc / sc) * (dH / sh));
}
