/// Activation import / export in the web planner (toolbar "More" menu): the
/// same formats and rules as the phone's Settings → Activations — import an
/// ADIF log or a JSON backup (preview, then merge: only adds dates), export the
/// JSON backup as a browser download.
///
/// Web-safe: file_selector for open / save, [checkImportAgainstTables] over
/// the bundled reference lists. On web the scan and the table check run on
/// the main thread, so a spinner dialog is painted before they start.
library;

import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;

import '../models/activation_import.dart';
import '../services/activation_service.dart';
import '../services/activation_transfer.dart';
import '../theme/palette.dart';
import 'planner_gpx.dart' show saveTextFile;

const _importTypes = [
  XTypeGroup(
    label: 'ADIF log / activations backup',
    extensions: ['adi', 'adif', 'json'],
    mimeTypes: ['application/json', 'text/plain'],
  ),
];

const _jsonTypes = [
  XTypeGroup(label: 'JSON', extensions: ['json'], mimeTypes: ['application/json']),
];

/// Lets the user pick an ADIF / JSON file; its text, or null if cancelled.
Future<({String name, String text})?> pickActivationFile() async {
  final f = await openFile(acceptedTypeGroups: _importTypes);
  if (f == null) return null;
  return (name: f.name, text: utf8.decode(await f.readAsBytes(), allowMalformed: true));
}

/// Saves the backup [json] as [name] (download on web). False if cancelled.
Future<bool> saveActivationFile(String json, String name) =>
    saveTextFile(json, name, mimeType: 'application/json', typeGroups: _jsonTypes);

/// Texts longer than this are scanned via [compute] (a background isolate on
/// desktop; on web it still runs on the main thread, behind the spinner).
const _computeChars = 200000;

ActivationImportScan _scan((String, DateTime) a) => scanActivationImport(a.$1, today: a.$2);

/// File access, reference check and clock — replaceable in tests.
class PlannerActivationIo {
  final Future<({String name, String text})?> Function() pick;
  final Future<bool> Function(String json, String fileName) save;
  final Future<ActivationImportResult> Function(ActivationImportScan scan) checkRefs;
  final DateTime Function() now;

  const PlannerActivationIo({
    this.pick = pickActivationFile,
    this.save = saveActivationFile,
    this.checkRefs = checkImportAgainstTables,
    this.now = DateTime.now,
  });
}

/// Pick → scan + check (spinner) → preview → merge into [ActivationService].
Future<void> importActivations(
  BuildContext context, {
  required bool dayMode,
  required PlannerActivationIo io,
  required void Function(String message) snack,
}) async {
  final ({String name, String text})? file;
  try {
    file = await io.pick();
  } catch (e) {
    snack('Could not read file: $e');
    return;
  }
  if (file == null || !context.mounted) return;

  final p = Palette.of(dayMode);
  final nav = Navigator.of(context);
  final busy = RawDialogRoute<void>(
    barrierDismissible: false,
    barrierColor: Colors.black54,
    transitionDuration: Duration.zero, // visible in its first frame
    pageBuilder: (_, __, ___) => _BusyDialog(text: 'Reading ${file!.name}…', palette: p),
  );
  nav.push(busy);
  ActivationImportResult r;
  try {
    // Let the spinner paint before the (main-thread on web) work starts.
    await SchedulerBinding.instance.endOfFrame;
    final today = io.now();
    final scan = file.text.length > _computeChars
        ? await compute(_scan, (file.text, today))
        : scanActivationImport(file.text, today: today);
    if (scan.format == ActivationImportFormat.unknown) {
      snack(scan.warnings.isEmpty ? 'Not an ADIF log or activations backup.' : scan.warnings.first);
      return;
    }
    r = await io.checkRefs(scan);
  } catch (e) {
    snack('Import failed — $e');
    return;
  } finally {
    if (busy.isActive) nav.removeRoute(busy);
  }
  if (!context.mounted) return;

  final ok = await showDialog<bool>(
    context: context,
    builder: (d) => AlertDialog(
      key: const ValueKey('planner_activation_preview'),
      title: Text(r.isEmpty ? 'Nothing to import' : 'Import activations?', style: TextStyle(color: p.textPrimary)),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: SingleChildScrollView(
          child: Text('${file!.name}\n\n${r.summary(current: ActivationService.instance.user)}', style: TextStyle(color: p.textSecondary, height: 1.4)),
        ),
      ),
      actions: [
        TextButton(
            autofocus: r.isEmpty,
            onPressed: () => Navigator.pop(d, false),
            child: Text(r.isEmpty ? 'Close' : 'Cancel', style: TextStyle(color: p.textDim))),
        if (!r.isEmpty)
          TextButton(
              key: const ValueKey('planner_activation_import'),
              autofocus: true, // the additive merge the user asked for
              onPressed: () => Navigator.pop(d, true),
              child: Text('Import', style: TextStyle(color: p.textPrimary))),
      ],
    ),
  );
  if (ok != true) return;
  final added = await ActivationService.instance.merge(r.log);
  final user = r.user == null ? null : await ActivationService.instance.mergeUserData(r.user!);
  snack(importResultText(added, user));
}

/// Saves all stored activations, ratings (favourites, avoided) and notes as the JSON backup
/// (phone-compatible).
Future<void> exportActivations({
  required PlannerActivationIo io,
  required void Function(String message) snack,
}) async {
  final svc = ActivationService.instance;
  final log = svc.log, user = svc.user;
  if (log.isEmpty && user.isEmpty) {
    snack('No activations, ratings or notes to export.');
    return;
  }
  final name = activationExportFileName(io.now());
  try {
    if (await io.save(svc.encodeBackup(), name)) {
      snack('Saved $name (${log.refCount} reference${log.refCount == 1 ? '' : 's'}, '
          '${log.dateCount} date${log.dateCount == 1 ? '' : 's'}'
          '${user.favouriteCount > 0 ? ', ${user.favouriteCount} favourite${user.favouriteCount == 1 ? '' : 's'}' : ''}'
          '${user.avoidedCount > 0 ? ', ${user.avoidedCount} avoided' : ''}'
          '${user.noteCount > 0 ? ', ${user.noteCount} note${user.noteCount == 1 ? '' : 's'}' : ''}'
          ') — import it on the phone in Settings');
    }
  } catch (e) {
    snack('Export failed — $e');
  }
}

class _BusyDialog extends StatelessWidget {
  final String text;
  final Palette palette;
  const _BusyDialog({required this.text, required this.palette});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Material(
        key: const ValueKey('planner_activation_busy'),
        color: palette.sheetBg,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.5, color: palette.textSecondary)),
            const SizedBox(width: 16),
            Text(text, style: TextStyle(color: palette.textSecondary, fontSize: 14)),
          ]),
        ),
      ),
    );
  }
}
