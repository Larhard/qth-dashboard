import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// S22: the table cache's JS interop (package:web / dart:js_interop) must
/// reach ONLY the web planner, and the web planner must reach it — walk the
/// import graphs the way the compilers do: the web build takes the default
/// branch of a conditional import/export, native builds the
/// `if (dart.library.io)` branch.
void main() {
  ({Set<String> files, List<String> offenders}) walk(String entry, {required bool io, required bool Function(String) bad}) {
    final seen = <String>{};
    final offenders = <String>[];
    final directive =
        RegExp(r'''^\s*(?:import|export)\s+'([^']+)'((?:\s+if\s*\([^)]*\)\s*'[^']+')*)''', multiLine: true);
    final ioBranch = RegExp(r"if\s*\(\s*dart\.library\.io\s*\)\s*'([^']+)'");
    void visit(String path) {
      final norm = File(path).absolute.uri.normalizePath().toFilePath();
      if (!seen.add(norm)) return;
      final src = File(norm).readAsStringSync();
      for (final m in directive.allMatches(src)) {
        var target = m.group(1)!;
        if (io) {
          final alt = ioBranch.firstMatch(m.group(2) ?? '');
          if (alt != null) target = alt.group(1)!;
        }
        if (bad(target)) offenders.add('$norm → $target');
        String? next;
        if (target.startsWith('package:qth_dashboard/')) {
          next = 'lib/${target.substring('package:qth_dashboard/'.length)}';
        } else if (!target.contains(':')) {
          next = File(norm).parent.uri.resolve(target).toFilePath();
        }
        if (next != null && File(next).existsSync()) visit(next);
      }
    }

    visit(entry);
    return (files: {for (final f in seen) f.replaceAll('\\', '/')}, offenders: offenders);
  }

  bool jsInterop(String t) => t.startsWith('dart:js') || t.startsWith('package:web/') || t == 'dart:html';

  test('web planner: reaches the browser table cache, no dart:io / isolates in it', () {
    final g = walk('lib/main_planner.dart',
        io: false, bad: (t) => t == 'dart:ffi' || t == 'dart:isolate' || t.startsWith('package:sqlite3'));
    expect(g.files.any((p) => p.endsWith('lib/services/web_table_cache_web.dart')), isTrue);
    expect(g.files.any((p) => p.endsWith('lib/services/web_table_cache_io.dart')), isFalse);
    expect(g.offenders, isEmpty);
    // The cache file itself stays free of native-only libraries.
    final src = File('lib/services/web_table_cache_web.dart').readAsStringSync();
    expect(src.contains("'dart:io'"), isFalse);
  });

  test('phone app: takes the io stub, no JS interop', () {
    final g = walk('lib/main.dart', io: true, bad: jsInterop);
    expect(g.files.any((p) => p.endsWith('lib/services/web_table_cache_io.dart')), isTrue);
    expect(g.files.any((p) => p.endsWith('lib/services/web_table_cache_web.dart')), isFalse);
    expect(g.offenders, isEmpty);
  });
}
