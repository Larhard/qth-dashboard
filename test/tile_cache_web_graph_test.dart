import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The web planner must not reach the phone's tile cache (sqlite3 / dart:ffi /
/// isolates / path_provider): walk the import graph of lib/main_planner.dart
/// the way the web compiler does (a conditional import/export takes its
/// default branch).
void main() {
  test('web planner import graph: no phone-only tile-cache code', () {
    final seen = <String>{};
    final offenders = <String>[];
    final directive = RegExp(r'''^\s*(?:import|export)\s+'([^']+)'(\s+if\s*\([^)]*\)\s*'[^']+')*''', multiLine: true);
    void visit(String path) {
      final norm = File(path).absolute.uri.normalizePath().toFilePath();
      if (!seen.add(norm)) return;
      final src = File(norm).readAsStringSync();
      for (final m in directive.allMatches(src)) {
        final target = m.group(1)!;
        if (target.startsWith('package:sqlite3') || target == 'dart:ffi' || target == 'dart:isolate') {
          offenders.add('$norm → $target');
        }
        if (norm.replaceAll('\\', '/').contains('lib/map/') &&
            (target == 'dart:io' || target.startsWith('package:path_provider'))) {
          offenders.add('$norm → $target');
        }
        String? next;
        if (target.startsWith('package:qth_dashboard/')) {
          next = 'lib/${target.substring('package:qth_dashboard/'.length)}';
        } else if (!target.contains(':')) {
          next = File(norm).parent.uri.resolve(target).toFilePath();
        }
        if (next != null && File(next).existsSync()) visit(next);
      }
    }

    visit('lib/main_planner.dart');
    expect(seen.any((p) => p.replaceAll('\\', '/').endsWith('lib/map/qth_map.dart')), isTrue);
    expect(seen.any((p) => p.replaceAll('\\', '/').endsWith('tile_cache/platform_tile_cache_stub.dart')), isTrue);
    expect(seen.any((p) => p.replaceAll('\\', '/').endsWith('tile_cache/tile_cache_io.dart')), isFalse);
    expect(offenders, isEmpty);
  });
}
