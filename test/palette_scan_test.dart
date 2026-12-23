import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Static guard for CONSTITUTION §4 "no raw colour literals outside
// lib/theme/palette.dart": scans the source of lib/ so a colour that bypasses
// the Palette (and so can leak green / blue light at night) fails the build.

/// Source files under lib/ with comments stripped (a comment may name a colour).
Map<String, List<String>> _sources() {
  final out = <String, List<String>>{};
  for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
    if (!f.path.endsWith('.dart')) continue;
    final path = f.path.replaceAll('\\', '/');
    out[path] = [
      for (final line in f.readAsLinesSync())
        line.contains('//') && !line.contains("'//") && !line.contains('"//') && !line.contains('://')
            ? line.substring(0, line.indexOf('//'))
            : line,
    ];
  }
  return out;
}

List<String> _hits(RegExp re, {Set<String> allow = const {}}) => [
      for (final MapEntry(key: path, value: lines) in _sources().entries)
        if (path != 'lib/theme/palette.dart' && !allow.contains(path))
          for (final (i, l) in lines.indexed)
            if (re.hasMatch(l)) '$path:${i + 1}: ${l.trim()}',
    ];

void main() {
  test('no Color(0x…) literal outside palette.dart', () {
    expect(_hits(RegExp(r'\bColor\(\s*0x')), isEmpty);
  });

  test('no Color.fromARGB / fromRGBO outside palette.dart (except colour-matrix maths)', () {
    // map_tiles.dart applies a 4×5 matrix to a colour (night tile filter maths).
    expect(_hits(RegExp(r'\bColor\.from(ARGB|RGBO)\('), allow: {'lib/map/map_tiles.dart'}), isEmpty);
  });

  test('Colors.* only black (any alpha) or transparent', () {
    // Colors.black54 etc. are pure black with alpha (barriers): G = B = 0.
    final bad = _hits(RegExp(r'\bColors\.(?!black\d*\b|transparent\b)\w+'));
    expect(bad, isEmpty, reason: 'use a Palette role / kD*/kN* constant instead');
  });

  test('no ThemeData.dark()/light() or ColorScheme.dark()/light()/fromSeed()', () {
    // Their white / grey / purple defaults leak at night: build on paletteTheme.
    expect(_hits(RegExp(r'\b(ThemeData\.(dark|light)\(|ColorScheme\.(dark|light|fromSeed)\()')), isEmpty);
  });

  test('every DropdownButton sets its underline and arrow colours', () {
    // DropdownButton hard-codes a grey underline (#BDBDBD) and a white70 arrow
    // that no theme overrides — both leak grey at night unless set.
    final missing = <String>[];
    for (final MapEntry(key: path, value: lines) in _sources().entries) {
      for (final (i, l) in lines.indexed) {
        if (!RegExp(r'\bDropdownButton(<[^>]*>)?\(').hasMatch(l)) continue;
        final call = lines.skip(i).take(20).join('\n');
        if (!call.contains('underline:') || !call.contains('iconEnabledColor:')) missing.add('$path:${i + 1}');
      }
    }
    expect(missing, isEmpty);
  });
}
