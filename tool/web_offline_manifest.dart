// Writes build/web/offline_manifest.json and stamps its version into
// build/web/qth_sw.js — the web planner's offline mode (S22 part B,
// docs/hosting.md §3.2). Run after `flutter build web` (scripts/build_web.*
// and deploy/deploy.* do it):
//
//   dart tool/web_offline_manifest.dart [build/web]
//
// Lists every file the browser may keep offline with its size, SHA-256 and
// download group (lib/models/web_offline_manifest.dart). The version is a
// hash of the listed paths + hashes and of the service worker's code, so it
// changes iff a deploy changes something a browser caches; the stamped
// qth_sw.js then differs byte-wise, which is what makes browsers install the
// new version (and the planner offer "New version — reload").
//
// Idempotent: running it twice on the same build writes the same files.
// Exits non-zero (and writes nothing) when the build is not usable offline:
// no index.html / main.dart.js / flutter_bootstrap.js / qth_offline.js, no
// qth_sw.js with its version line, no POI lists while assets/refs exists.
//
// Runs on a plain Dart VM without `pub get`: only dart: imports plus
// RELATIVE imports of pure-Dart project files.

import 'dart:convert';
import 'dart:io';

import '../lib/models/web_offline_manifest.dart';
import 'src/digest.dart';

/// Builds the manifest of [dir] (a `flutter build web` output). Pure apart
/// from reading [dir]; does not write.
WebOfflineManifest buildWebOfflineManifest(Directory dir) {
  final root = dir.absolute.path.replaceAll('\\', '/');
  final boot = File('${dir.path}/flutter_bootstrap.js');
  final bootJs = boot.existsSync() ? boot.readAsStringSync() : '';
  var renderers = renderersOfBootstrap(bootJs);
  if (renderers.isEmpty) renderers = {'canvaskit'};
  // A default build (no --no-web-resources-cdn) loads the renderer from
  // www.gstatic.com: the local copies are never fetched, so not listed (the
  // page caches the CDN files it actually loaded, see web/qth_offline.js).
  final cdn = bootJs.contains('"engineRevision"') && !bootJs.contains('"useLocalCanvasKit":true');
  if (cdn) renderers = const {};

  final files = <WebOfflineFile>[];
  final entries = dir.listSync(recursive: true, followLinks: false).whereType<File>().toList();
  for (final f in entries) {
    final abs = f.absolute.path.replaceAll('\\', '/');
    final rel = abs.substring(root.length).replaceFirst(RegExp('^/+'), '');
    final c = classifyOfflinePath(rel, renderers: renderers);
    if (c == null) continue;
    final bytes = f.readAsBytesSync();
    files.add(WebOfflineFile(path: rel, group: c.group, size: bytes.length, sha256: sha256Hex(bytes), variant: c.variant));
  }
  files.sort((a, b) => a.path.compareTo(b.path));
  final sw = File('${dir.path}/qth_sw.js');
  final swCode = sw.existsSync() ? sw.readAsStringSync().replaceAll(swVersionLine, swVersionPlaceholder) : '';
  return WebOfflineManifest(version: offlineVersion(files, swCode), files: files);
}

/// 16 hex digits of a SHA-256 over the sorted `path<TAB>sha256` lines and
/// the service worker's code with its version line reset to the placeholder.
String offlineVersion(List<WebOfflineFile> files, String swCode) {
  final sorted = [...files]..sort((a, b) => a.path.compareTo(b.path));
  final b = StringBuffer();
  for (final f in sorted) {
    b.write('${f.path}\t${f.sha256}\n');
  }
  b.write('qth_sw.js\t${sha256Hex(utf8.encode(swCode))}\n');
  return sha256Hex(utf8.encode(b.toString())).substring(0, 16);
}

/// What makes a build unusable offline (empty = fine).
List<String> validateWebOfflineManifest(WebOfflineManifest m, Directory dir) {
  final errors = <String>[];
  final app = {for (final f in m.files) if (f.group == OfflineGroup.app) f.path};
  for (final need in ['index.html', 'main.dart.js', 'flutter_bootstrap.js', 'qth_offline.js']) {
    if (!app.contains(need)) errors.add('$need is missing from the build');
  }
  final sw = File('${dir.path}/qth_sw.js');
  if (!sw.existsSync()) {
    errors.add('qth_sw.js is missing from the build (web/qth_sw.js)');
  } else if (!swVersionLine.hasMatch(sw.readAsStringSync())) {
    errors.add("qth_sw.js has no `const QTH_OFFLINE_VERSION = '…';` line");
  }
  if (Directory('${dir.path}/assets/assets/refs').existsSync() && m.countOf(OfflineGroup.poi) == 0) {
    errors.add('assets/assets/refs exists but no POI list (*.tsv) was found');
  }
  return errors;
}

/// Writes offline_manifest.json and stamps qth_sw.js (both via a temporary
/// file + rename). Returns the manifest; throws [StateError] on validation
/// errors without writing anything.
WebOfflineManifest writeWebOfflineManifest(Directory dir) {
  final m = buildWebOfflineManifest(dir);
  final errors = validateWebOfflineManifest(m, dir);
  if (errors.isNotEmpty) throw StateError(errors.join('\n'));
  final sw = File('${dir.path}/qth_sw.js');
  final stamped = sw.readAsStringSync().replaceAll(swVersionLine, "const QTH_OFFLINE_VERSION = '${m.version}';");
  _atomicWrite(sw, stamped);
  _atomicWrite(File('${dir.path}/${WebOfflineManifest.fileName}'), m.encode());
  return m;
}

void _atomicWrite(File f, String text) {
  final tmp = File('${f.path}.tmp');
  tmp.writeAsStringSync(text, flush: true);
  tmp.renameSync(f.path);
}

String _mb(int b) => (b / 1048576).toStringAsFixed(1);

void main(List<String> args) {
  if (args.contains('-h') || args.contains('--help')) {
    stdout.writeln('Usage: dart tool/web_offline_manifest.dart [build/web]');
    return;
  }
  final dir = Directory(args.isEmpty ? 'build/web' : args.first);
  if (!File('${dir.path}/index.html').existsSync()) {
    stderr.writeln('No web build at ${dir.path} (run flutter build web / scripts/build_web.* first).');
    exitCode = 1;
    return;
  }
  final prevFile = File('${dir.path}/${WebOfflineManifest.fileName}');
  final prev = prevFile.existsSync() ? WebOfflineManifest.tryParse(prevFile.readAsStringSync()) : null;
  final WebOfflineManifest m;
  try {
    m = writeWebOfflineManifest(dir);
  } on StateError catch (e) {
    stderr.writeln('Offline manifest NOT written:\n${e.message}');
    exitCode = 1;
    return;
  }
  stdout.writeln('Offline manifest: ${dir.path}/${WebOfflineManifest.fileName}  version ${m.version}'
      '${prev == null ? '' : prev.version == m.version ? ' (unchanged)' : ' (was ${prev.version})'}');
  for (final g in OfflineGroup.values) {
    final n = m.countOf(g);
    if (n == 0) continue;
    final before = prev == null ? '' : '  (was ${_mb(prev.sizeOf(g))} MB)';
    stdout.writeln('  ${g.name.padRight(12)} ${n.toString().padLeft(5)} files  ${_mb(m.sizeOf(g)).padLeft(7)} MB$before');
  }
}
