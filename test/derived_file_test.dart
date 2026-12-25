// Phone derived files: sections round-trip 8-byte aligned; another key, a
// truncated or foreign file reads as "none"; writes leave no temp files.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/services/derived_file.dart';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('qth_derived'));
  tearDown(() => tmp.deleteSync(recursive: true));

  Uint8List seq(int n, int seed) => Uint8List.fromList([for (var i = 0; i < n; i++) (i * 31 + seed) & 255]);

  test('sections round-trip (odd lengths, several parts, empty); views are 8-byte aligned', () {
    final path = '${tmp.path}/sub/x.qtbl';
    final a = [seq(3, 1), seq(13, 2)], b = <Uint8List>[], c = [seq(64, 3)];
    writeDerivedFile(path, 'key ż 1', [a, b, c]);
    final s = readDerivedFile(path, 'key ż 1')!;
    expect(s.length, 3);
    expect(s[0], [...a[0], ...a[1]]);
    expect(s[1], isEmpty);
    expect(s[2], c[0]);
    for (final v in s) {
      expect(v.offsetInBytes % 8, 0);
    }
    expect(tmp.listSync(recursive: true).whereType<File>().map((f) => f.uri.pathSegments.last), ['x.qtbl']);
  });

  test('another key, a missing, truncated or foreign file → null', () {
    final path = '${tmp.path}/x.qtbl';
    expect(readDerivedFile(path, 'k'), isNull);
    writeDerivedFile(path, 'k', [
      [seq(100, 5)]
    ]);
    expect(readDerivedFile(path, 'k2'), isNull);
    expect(readDerivedFile(path, ''), isNull);
    final full = File(path).readAsBytesSync();
    for (var cut = 0; cut < full.length; cut += 7) {
      File(path).writeAsBytesSync(full.sublist(0, cut));
      expect(readDerivedFile(path, 'k'), isNull, reason: 'cut at $cut');
    }
    File(path).writeAsStringSync('#qth-ref\tsota\t2026-12-20\t1\n');
    expect(readDerivedFile(path, 'k'), isNull);
  });

  test('a rewrite replaces the file', () {
    final path = '${tmp.path}/x.qtbl';
    writeDerivedFile(path, 'a', [
      [seq(10, 1)]
    ]);
    writeDerivedFile(path, 'b', [
      [seq(20, 2)]
    ]);
    expect(readDerivedFile(path, 'a'), isNull);
    expect(readDerivedFile(path, 'b')!.single, seq(20, 2));
  });
}
