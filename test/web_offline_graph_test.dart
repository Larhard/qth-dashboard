import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// S22 part B: the offline mode's JS interop (lib/services/web_offline_web.dart)
/// must reach ONLY the web planner, and the planner must reach it; the phone
/// app takes the io stub. Same compiler-like walk as
/// web_table_cache_graph_test.dart.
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

  test('web planner: reaches the offline bridge (web branch) and its dialog', () {
    final g = walk('lib/main_planner.dart',
        io: false, bad: (t) => t == 'dart:ffi' || t == 'dart:isolate' || t.startsWith('package:sqlite3'));
    expect(g.files.any((p) => p.endsWith('lib/services/web_offline_web.dart')), isTrue);
    expect(g.files.any((p) => p.endsWith('lib/services/web_offline_io.dart')), isFalse);
    expect(g.files.any((p) => p.endsWith('lib/planner/planner_offline.dart')), isTrue);
    expect(g.offenders, isEmpty);
    expect(File('lib/services/web_offline_web.dart').readAsStringSync().contains("'dart:io'"), isFalse);
  });

  test('phone app: no offline bridge web code, no JS interop', () {
    final g = walk('lib/main.dart', io: true, bad: jsInterop);
    expect(g.files.any((p) => p.endsWith('lib/services/web_offline_web.dart')), isFalse);
    expect(g.offenders, isEmpty);
  });

  test('the manifest model and the bridge interface stay pure Dart (the build tool imports them)', () {
    for (final f in ['lib/models/web_offline_manifest.dart', 'lib/services/offline_bridge.dart']) {
      final src = File(f).readAsStringSync();
      expect(RegExp(r"import 'package:flutter").hasMatch(src), isFalse, reason: f);
      expect(src.contains('dart:js'), isFalse, reason: f);
    }
  });
}
