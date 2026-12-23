// Pixel-level night-mode checks shared by the screen tests (CONSTITUTION §4):
// render the real widget tree, read back every pixel of the screen and assert
//   1. pure red: every pixel has green == 0 and blue == 0 (zero tolerance —
//      the engine composites pure-red colours with alpha over black / pure red
//      without ever creating green or blue, so antialiasing cannot excuse a
//      leak; anything non-zero is a real non-red colour somewhere), and
//   2. no glare: only a small fraction of the screen is lit at kN0 level
//      (R > 0xCC, i.e. brighter than kN1). Large bright areas (solid kN0
//      tags, buttons, full-screen fills) are what destroys dark adaptation;
//      bright text and thin outlines stay well under the limit.
//
// Real Roboto + Material Icons are loaded so glyphs have their true ink area
// (the test font draws every glyph as a solid box, which would overstate the
// lit area several times).
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Default ceiling for kN0-level pixels (R > 0xCC) on a normal screen.
const double kNightBrightLimit = 0.03;

Directory? _materialFonts() {
  var dir = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 5; i++) {
    final d = Directory('${dir.path}/material_fonts');
    if (d.existsSync()) return d;
    dir = dir.parent;
  }
  final root = Platform.environment['FLUTTER_ROOT'];
  final d = root == null ? null : Directory('$root/bin/cache/artifacts/material_fonts');
  return d != null && d.existsSync() ? d : null;
}

bool _fontsLoaded = false;

/// Loads Roboto (regular / medium / bold / black) and MaterialIcons once.
Future<void> loadNightTestFonts() async {
  if (_fontsLoaded) return;
  final fonts = _materialFonts();
  if (fonts == null) fail('material_fonts not found next to ${Platform.resolvedExecutable}');
  ByteData read(String f) => ByteData.view(File('${fonts.path}/$f').readAsBytesSync().buffer);
  final roboto = FontLoader('Roboto');
  for (final f in ['regular', 'medium', 'bold', 'black']) {
    roboto.addFont(Future.value(read('roboto-$f.ttf')));
  }
  await roboto.load();
  await (FontLoader('MaterialIcons')..addFont(Future.value(read('materialicons-regular.otf')))).load();
  _fontsLoaded = true;
}

/// Pixel statistics of one captured screen.
class NightPixels {
  final int width, height;

  /// Pixels with a non-zero green or blue channel.
  final int leaks;

  /// Pixels with R > 0xCC (kN0 level).
  final int bright;

  /// Pixels with R >= 0xCC (kN1 level or brighter).
  final int lit;

  /// Up to 8 leaking pixels: "(x,y)=#rrggbb".
  final List<String> samples;

  /// Sum of red over all pixels / (pixels · 255): the mean screen brightness.
  final double meanRed;

  const NightPixels(this.width, this.height, this.leaks, this.bright, this.lit, this.samples, this.meanRed);

  int get total => width * height;
  double get brightFraction => bright / total;
  double get litFraction => lit / total;

  @override
  String toString() => '${width}x$height: leaks=$leaks bright(>CC)=${(brightFraction * 100).toStringAsFixed(2)}% '
      'lit(>=CC)=${(litFraction * 100).toStringAsFixed(2)}% meanRed=${(meanRed * 100).toStringAsFixed(2)}% $samples';
}

/// Reads back the whole screen (every route, dialog, snackbar and overlay).
Future<NightPixels> captureNightPixels(WidgetTester t) async {
  final view = t.binding.renderViews.first;
  final layer = view.debugLayer! as OffsetLayer;
  final size = view.flutterView.physicalSize;
  final w = size.width.round(), h = size.height.round();
  final data = await t.runAsync(() async {
    final img = await layer.toImage(Offset.zero & size);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    return bytes!;
  });
  final px = data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  var leaks = 0, bright = 0, lit = 0, red = 0;
  final samples = <String>[];
  for (var i = 0; i < w * h; i++) {
    final o = i * 4;
    final r = px[o], g = px[o + 1], b = px[o + 2];
    red += r;
    if (g != 0 || b != 0) {
      leaks++;
      if (samples.length < 8) {
        String hx(int v) => v.toRadixString(16).padLeft(2, '0');
        samples.add('(${i % w},${i ~/ w})=#${hx(r)}${hx(g)}${hx(b)}');
      }
    }
    if (r >= 0xCC) {
      lit++;
      if (r > 0xCC) bright++;
    }
  }
  return NightPixels(w, h, leaks, bright, lit, samples, red / (w * h * 255));
}

/// Captures the screen and asserts pure red + the glare limit.
Future<NightPixels> expectNightSafe(WidgetTester t, String what, {double maxBright = kNightBrightLimit}) async {
  final s = await captureNightPixels(t);
  // ignore: avoid_print
  if (Platform.environment['NIGHT_PIXELS_VERBOSE'] != null) print('night pixels [$what] $s');
  expect(s.leaks, 0, reason: '$what: non-red pixels at night $s');
  expect(s.brightFraction, lessThan(maxBright), reason: '$what: too much of the screen lit at kN0 level $s');
  return s;
}
