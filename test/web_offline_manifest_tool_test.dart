import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';

import '../lib/models/web_offline_manifest.dart';
import '../tool/web_offline_manifest.dart';

/// S22 part B: tool/web_offline_manifest.dart — groups, hashes, a version
/// that is stable for the same content and changes with it, and the
/// validation that keeps an unusable build from shipping.
void main() {
  late Directory dir;

  void put(String path, String text) {
    final f = File('${dir.path}/$path');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(text);
  }

  const sw = "'use strict';\n$swVersionPlaceholder\nimportScripts('qth_offline.js');\n";
  const localBoot = '_flutter.buildConfig = {"engineRevision":"abc","useLocalCanvasKit":true,'
      '"builds":[{"compileTarget":"dart2js","renderer":"canvaskit","mainJsPath":"main.dart.js"},{}]};';

  /// A tiny but complete `flutter build web` output.
  void fixture({String boot = localBoot}) {
    put('index.html', '<html></html>');
    put('main.dart.js', 'main()');
    put('flutter_bootstrap.js', boot);
    put('flutter.js', 'loader');
    put('flutter_service_worker.js', 'stub');
    put('qth_offline.js', 'core');
    put('qth_sw.js', sw);
    put('.last_build_id', 'x');
    put('version.json', '{}');
    put('icons/Icon-192.png', 'png');
    put('canvaskit/canvaskit.js', 'ck');
    put('canvaskit/canvaskit.wasm', 'ckw');
    put('canvaskit/canvaskit.js.symbols', 'sym');
    put('canvaskit/chromium/canvaskit.js', 'ckc');
    put('canvaskit/chromium/canvaskit.wasm', 'ckcw');
    put('canvaskit/skwasm.js', 'sk');
    put('canvaskit/skwasm.wasm', 'skw');
    put('canvaskit/wimp.wasm', 'wimp');
    put('canvaskit/experimental_webparagraph/canvaskit.wasm', 'exp');
    put('assets/AssetManifest.bin.json', '""');
    put('assets/NOTICES', 'n');
    put('assets/fonts/MaterialIcons-Regular.otf', 'font');
    put('assets/assets/refs/manifest.json', '{}');
    put('assets/assets/refs/.gitkeep', '');
    put('assets/assets/refs/sota.tsv', 'sota\n');
    put('assets/assets/refs/pota.tsv', 'pota\n');
    put('assets/assets/refs/playground.tsv', 'pg\n');
    put('assets/assets/cities.tsv', 'c');
    put('assets/assets/cities_precise.tsv', 'cp');
    put('assets/assets/ports.tsv', 'p');
    put('assets/assets/zones/sota-SP.bin', 'z');
    put('assets/assets/basemap/world_10m.bin', 'b');
    put('assets/assets/bandplan/iaru_r1.json', '{}');
    put('assets/assets/guides/program_guides.json', '{}');
  }

  setUp(() => dir = Directory.systemTemp.createTempSync('qth_offline_manifest_'));
  tearDown(() => dir.deleteSync(recursive: true));

  Map<String, WebOfflineFile> byPath(WebOfflineManifest m) => {for (final f in m.files) f.path: f};

  test('groups: app shell, POI lists, playgrounds, cities, zones, basemap, other; nothing else', () {
    fixture();
    final m = buildWebOfflineManifest(dir);
    final f = byPath(m);
    String g(String p) => f[p]!.group.name;
    expect(g('index.html'), 'app');
    expect(g('main.dart.js'), 'app');
    expect(g('qth_offline.js'), 'app');
    expect(g('assets/assets/refs/manifest.json'), 'app'); // read at startup
    expect(g('assets/NOTICES'), 'app');
    expect(g('assets/fonts/MaterialIcons-Regular.otf'), 'app');
    expect(g('assets/assets/refs/sota.tsv'), 'poi');
    expect(g('assets/assets/refs/playground.tsv'), 'playgrounds');
    expect(g('assets/assets/cities_precise.tsv'), 'cities');
    expect(g('assets/assets/ports.tsv'), 'cities');
    expect(g('assets/assets/zones/sota-SP.bin'), 'zones');
    expect(g('assets/assets/basemap/world_10m.bin'), 'basemap');
    expect(g('assets/assets/bandplan/iaru_r1.json'), 'other');
    expect(g('assets/assets/guides/program_guides.json'), 'other');
    // Both CanvasKit variants, tagged; the other renderers are not loaded by this build.
    expect(f['canvaskit/canvaskit.wasm']!.variant, CanvasKitVariant.full);
    expect(f['canvaskit/chromium/canvaskit.wasm']!.variant, CanvasKitVariant.chromium);
    for (final p in [
      'qth_sw.js', 'offline_manifest.json', 'flutter_service_worker.js', '.last_build_id',
      'canvaskit/canvaskit.js.symbols', 'canvaskit/skwasm.wasm', 'canvaskit/wimp.wasm',
      'canvaskit/experimental_webparagraph/canvaskit.wasm', 'assets/assets/refs/.gitkeep',
    ]) {
      expect(f.containsKey(p), isFalse, reason: p);
    }
    expect(m.countOf(OfflineGroup.poi), 2);
    expect(m.sizeOf(OfflineGroup.poi), 'sota\n'.length + 'pota\n'.length);
  });

  test('per file: size and SHA-256 of the bytes', () {
    fixture();
    final f = byPath(buildWebOfflineManifest(dir))['assets/assets/refs/sota.tsv']!;
    expect(f.size, 5);
    expect(f.sha256, crypto.sha256.convert(utf8.encode('sota\n')).toString());
  });

  test('skwasm files are listed when the build config uses that renderer', () {
    fixture(boot: localBoot.replaceFirst('{}]', '{"compileTarget":"dart2wasm","renderer":"skwasm"}]'));
    final f = byPath(buildWebOfflineManifest(dir));
    expect(f.containsKey('canvaskit/skwasm.wasm'), isTrue);
    expect(f.containsKey('canvaskit/wimp.wasm'), isFalse);
  });

  test('a default (CDN) build lists no local CanvasKit: the browser never fetches it', () {
    fixture(boot: localBoot.replaceFirst('"useLocalCanvasKit":true,', ''));
    final m = buildWebOfflineManifest(dir);
    expect(m.files.where((f) => f.path.startsWith('canvaskit/')), isEmpty);
    expect(byPath(m).containsKey('main.dart.js'), isTrue);
  });

  test('version: stable for the same content, changes with any listed file or the worker code', () {
    fixture();
    final v1 = buildWebOfflineManifest(dir).version;
    expect(v1, matches(RegExp(r'^[0-9a-f]{16}$')));
    expect(buildWebOfflineManifest(dir).version, v1);

    // Unlisted files do not count.
    put('canvaskit/skwasm.wasm', 'changed');
    put('.last_build_id', 'y');
    expect(buildWebOfflineManifest(dir).version, v1);

    put('assets/assets/refs/sota.tsv', 'sota2\n');
    final v2 = buildWebOfflineManifest(dir).version;
    expect(v2, isNot(v1));
    put('assets/assets/refs/sota.tsv', 'sota\n');
    expect(buildWebOfflineManifest(dir).version, v1);

    put('qth_sw.js', '$sw// fix\n');
    expect(buildWebOfflineManifest(dir).version, isNot(v1));
  });

  test('write: manifest + stamped worker; idempotent (a second run changes nothing)', () {
    fixture();
    final m = writeWebOfflineManifest(dir);
    final json = File('${dir.path}/offline_manifest.json').readAsStringSync();
    final swText = File('${dir.path}/qth_sw.js').readAsStringSync();
    expect(swText, contains("const QTH_OFFLINE_VERSION = '${m.version}';"));
    expect(swText, isNot(contains('__QTH_OFFLINE_VERSION__')));

    final back = WebOfflineManifest.tryParse(json)!;
    expect(back.version, m.version);
    expect(back.files.length, m.files.length);
    final decoded = jsonDecode(json) as Map;
    expect((decoded['groups'] as Map).keys, containsAll(['app', 'poi', 'playgrounds', 'cities', 'zones', 'basemap', 'other']));
    expect((decoded['groups'] as Map)['poi'], {'files': 2, 'size': 10});

    final m2 = writeWebOfflineManifest(dir);
    expect(m2.version, m.version);
    expect(File('${dir.path}/offline_manifest.json').readAsStringSync(), json);
    expect(File('${dir.path}/qth_sw.js').readAsStringSync(), swText);
    expect(dir.listSync(recursive: true).where((e) => e.path.endsWith('.tmp')), isEmpty);

    // A changed build re-stamps the already stamped worker.
    put('main.dart.js', 'main2()');
    final m3 = writeWebOfflineManifest(dir);
    expect(m3.version, isNot(m.version));
    expect(File('${dir.path}/qth_sw.js').readAsStringSync(), contains("'${m3.version}'"));
  });

  test('validation: an unusable build writes nothing', () {
    fixture();
    File('${dir.path}/qth_sw.js').deleteSync();
    expect(() => writeWebOfflineManifest(dir), throwsA(isA<StateError>()));
    expect(File('${dir.path}/offline_manifest.json').existsSync(), isFalse);

    put('qth_sw.js', 'no version line');
    expect(() => writeWebOfflineManifest(dir), throwsA(isA<StateError>()));

    put('qth_sw.js', sw);
    File('${dir.path}/qth_offline.js').deleteSync();
    expect(validateWebOfflineManifest(buildWebOfflineManifest(dir), dir), [contains('qth_offline.js')]);

    put('qth_offline.js', 'core');
    for (final f in ['sota', 'pota', 'playground']) {
      File('${dir.path}/assets/assets/refs/$f.tsv').deleteSync();
    }
    expect(validateWebOfflineManifest(buildWebOfflineManifest(dir), dir), [contains('POI list')]);
  });

  test('tryParse rejects what is not a manifest', () {
    expect(WebOfflineManifest.tryParse('nope'), isNull);
    expect(WebOfflineManifest.tryParse('{"format":2,"version":"a","files":[]}'), isNull);
    expect(WebOfflineManifest.tryParse('{"format":1,"version":"a","files":[{"path":"x","group":"bogus","size":1,"sha256":"s"}]}'),
        isNull);
    final ok = WebOfflineManifest.tryParse(
        '{"format":1,"version":"a","files":[{"path":"x","group":"app","size":1,"sha256":"s","variant":"full"}]}')!;
    expect(ok.files.single.variant, 'full');
    expect(ok.sizeOf(OfflineGroup.app, variant: 'chromium'), 0);
    expect(ok.sizeOf(OfflineGroup.app, variant: 'full'), 1);
  });

  // Spot-check against the real build when one is there (scripts/build_web.*).
  test('real build/web (when built): invariants hold', () {
    final real = Directory('build/web');
    if (!File('build/web/offline_manifest.json').existsSync()) {
      markTestSkipped('no build/web/offline_manifest.json');
      return;
    }
    final m = WebOfflineManifest.tryParse(File('build/web/offline_manifest.json').readAsStringSync())!;
    expect(validateWebOfflineManifest(m, real), isEmpty);
    expect(m.countOf(OfflineGroup.poi), greaterThan(10));
    expect(m.sizeOf(OfflineGroup.playgrounds), greaterThan(10 << 20));
    expect(File('build/web/qth_sw.js').readAsStringSync(), contains("'${m.version}'"));
  }, tags: 'bench');
}
