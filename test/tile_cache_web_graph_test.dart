import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The tile caches stay on their side of the conditional export
/// (`lib/map/tile_cache/platform_tile_cache.dart`): the web planner reaches
/// the IndexedDB cache and never the phone's (sqlite3 / dart:ffi / isolates /
/// path_provider); the phone app reaches the SQLite cache and no JS interop.
/// Walks the import graphs the way the compilers do: the web build takes the
/// default branch of a conditional import/export, native builds the
/// `if (dart.library.io)` branch.
void main() {
  ({Set<String> files, List<String> offenders}) walk(String entry, {required bool io, required bool Function(String norm, String target) bad}) {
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
        if (bad(norm.replaceAll('\\', '/'), target)) offenders.add('$norm → $target');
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

  test('web planner: reaches the IndexedDB tile cache, no phone-only tile-cache code', () {
    final g = walk('lib/main_planner.dart',
        io: false,
        bad: (norm, t) =>
            t.startsWith('package:sqlite3') ||
            t == 'dart:ffi' ||
            t == 'dart:isolate' ||
            (norm.contains('lib/map/') && (t == 'dart:io' || t.startsWith('package:path_provider'))));
    expect(g.files.any((p) => p.endsWith('lib/map/qth_map.dart')), isTrue);
    expect(g.files.any((p) => p.endsWith('tile_cache/tile_cache_web.dart')), isTrue);
    expect(g.files.any((p) => p.endsWith('tile_cache/web_tile_cache.dart')), isTrue);
    expect(g.files.any((p) => p.endsWith('tile_cache/tile_cache_io.dart')), isFalse);
    expect(g.files.any((p) => p.endsWith('tile_cache/tile_cache_store.dart')), isFalse);
    expect(g.offenders, isEmpty);
  });

  test('phone app: reaches the SQLite tile cache, never the web one or JS interop', () {
    final g = walk('lib/main.dart',
        io: true, bad: (_, t) => t.startsWith('dart:js') || t.startsWith('package:web/') || t == 'dart:html');
    expect(g.files.any((p) => p.endsWith('tile_cache/tile_cache_io.dart')), isTrue);
    expect(g.files.any((p) => p.endsWith('tile_cache/tile_cache_web.dart')), isFalse);
    expect(g.offenders, isEmpty);
  });

  test('the shared cache logic stays pure Dart (VM-testable, no JS interop / Flutter)', () {
    final src = File('lib/map/tile_cache/web_tile_cache.dart').readAsStringSync();
    expect(RegExp(r"import '(package:flutter|package:web|dart:js|dart:io)").hasMatch(src), isFalse);
  });
}
