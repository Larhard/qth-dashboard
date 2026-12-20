import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/activation_import.dart';
import '../services/activation_service.dart';
import '../services/activation_transfer.dart';
import '../theme/palette.dart';

/// Settings → Activations: what is stored, import (ADIF log / backup JSON),
/// export backup, clear all. Phone only (file picker channel, share sheet).
///
/// Import: pick a file → read it (in a background isolate when big) → check
/// the references against the installed lists → preview → Import merges
/// (adds dates only, never deletes). Nothing touches the network.
class ActivationTransferSection extends StatefulWidget {
  final bool dayMode;

  /// Test seams: file picker (null = cancelled), reference check, share.
  final Future<String?> Function()? pickText;
  final Future<ActivationImportResult> Function(ActivationImportScan scan)? checkRefs;
  final Future<void> Function(String fileName, String content)? share;

  /// Clock for the export file name and the future-date check.
  final DateTime Function()? now;

  const ActivationTransferSection({
    super.key,
    required this.dayMode,
    this.pickText,
    this.checkRefs,
    this.share,
    this.now,
  });

  @override
  State<ActivationTransferSection> createState() => _ActivationTransferSectionState();
}

/// Texts longer than this are scanned in a background isolate.
const _isolateChars = 200000;

class _ActivationTransferSectionState extends State<ActivationTransferSection> {
  Palette get _pal => Palette.of(widget.dayMode);
  final _svc = ActivationService.instance;
  bool _busy = false;

  static const _channel = MethodChannel('qth_helper/file_picker');

  @override
  void initState() {
    super.initState();
    _svc.revision.addListener(_refresh);
  }

  @override
  void dispose() {
    _svc.revision.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  DateTime _now() => (widget.now ?? DateTime.now)();

  void _snack(String msg) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(msg, style: TextStyle(color: _pal.textSecondary, fontSize: 13)),
        backgroundColor: _pal.snackBg,
        behavior: SnackBarBehavior.floating,
      ));

  static Future<String?> _pickWithChannel() =>
      _channel.invokeMethod<String>('pickTextFile', {'anyType': true});

  static Future<void> _shareFile(String fileName, String content) async {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/$fileName');
    await file.writeAsString(content);
    await Share.shareXFiles([XFile(file.path, mimeType: 'application/json')],
        subject: 'QTH Dashboard activations');
  }

  Future<void> _import() async {
    final String? text;
    try {
      text = await (widget.pickText ?? _pickWithChannel)();
    } on PlatformException catch (e) {
      _snack('Could not read file: ${e.message}');
      return;
    }
    if (text == null || !mounted) return;
    setState(() => _busy = true);
    ActivationImportResult r;
    try {
      final today = _now();
      final scan = text.length > _isolateChars
          ? await compute(_scanIsolate, (text, today))
          : scanActivationImport(text, today: today);
      if (scan.format == ActivationImportFormat.unknown) {
        if (mounted) _snack(scan.warnings.first);
        return;
      }
      r = await (widget.checkRefs ?? checkImportAgainstTables)(scan);
    } catch (e) {
      if (mounted) _snack('Import failed — $e');
      return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: _pal.sheetBg,
        title: Text(r.isEmpty ? 'Nothing to import' : 'Import activations?',
            style: TextStyle(color: _pal.textPrimary)),
        content: SingleChildScrollView(
          child: Text(r.summary(current: _svc.user), style: TextStyle(color: _pal.textSecondary, height: 1.4)),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(r.isEmpty ? 'Close' : 'Cancel', style: TextStyle(color: _pal.textDim))),
          if (!r.isEmpty)
            TextButton(
                onPressed: () => Navigator.pop(d, true),
                child: Text('Import', style: TextStyle(color: _pal.textPrimary))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final added = await _svc.merge(r.log);
    final user = r.user == null ? null : await _svc.mergeUserData(r.user!);
    if (mounted) _snack(importResultText(added, user));
  }

  Future<void> _export() async {
    if (_svc.log.isEmpty && _svc.user.isEmpty) {
      _snack('No activations, ratings or notes to export.');
      return;
    }
    try {
      await (widget.share ?? _shareFile)(activationExportFileName(_now()), _svc.encodeBackup());
    } catch (e) {
      if (mounted) _snack('Export failed — $e');
    }
  }

  Future<void> _confirmClear() async {
    final log = _svc.log;
    var sure = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, setD) => AlertDialog(
          backgroundColor: _pal.sheetBg,
          title: Text('Delete all activations?', style: TextStyle(color: _pal.emergency)),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
                'Deletes ${log.dateCount} activation dates of ${log.refCount} references from this phone. '
                'This cannot be undone — export a backup first.',
                style: TextStyle(color: _pal.textSecondary, height: 1.4)),
            const SizedBox(height: 8),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: sure,
              onChanged: (v) => setD(() => sure = v == true),
              activeColor: _pal.emergency,
              checkColor: Colors.black,
              side: BorderSide(color: _pal.textDim),
              title: Text('Yes, delete everything', style: TextStyle(color: _pal.textSecondary, fontSize: 14)),
            ),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(d, false),
                child: Text('Cancel', style: TextStyle(color: _pal.textDim))),
            TextButton(
                onPressed: sure ? () => Navigator.pop(d, true) : null,
                child: Text('Delete all', style: TextStyle(color: sure ? _pal.emergency : _pal.textFaint))),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    await _svc.clearAll();
    if (mounted) _snack('All activations deleted.');
  }

  /// e.g. "3 references · 5 activation dates · 2 favourites · 1 avoided ·
  /// 1 note stored".
  static String _storedSummary(int refs, int dates, int favs, int avoided, int notes) {
    String n(int c, String w) => '$c $w${c == 1 ? '' : 's'}';
    final parts = [
      if (refs > 0) ...[n(refs, 'reference'), n(dates, 'activation date')],
      if (favs > 0) n(favs, 'favourite'),
      if (avoided > 0) '$avoided avoided',
      if (notes > 0) n(notes, 'note'),
    ];
    return parts.isEmpty ? 'None stored yet.' : '${parts.join(' · ')} stored';
  }

  @override
  Widget build(BuildContext context) {
    final log = _svc.log;
    final sub = TextStyle(fontSize: 12, color: _pal.textDim, height: 1.35);
    return Column(mainAxisSize: MainAxisSize.min, children: [
      ListTile(
        leading: Icon(Icons.file_download_outlined, color: _pal.textSecondary),
        title: Text('Import (ADIF / backup)…', style: TextStyle(color: _pal.textPrimary)),
        subtitle: _busy
            ? Padding(
                padding: const EdgeInsets.only(top: 6),
                child: LinearProgressIndicator(color: _pal.textDim, backgroundColor: _pal.divider),
              )
            : Text(
                _storedSummary(log.refCount, log.dateCount, _svc.user.favouriteCount, _svc.user.avoidedCount,
                    _svc.user.noteCount),
                style: sub),
        onTap: _busy ? null : _import,
      ),
      ListTile(
        leading: Icon(Icons.ios_share, color: _pal.textSecondary),
        title: Text('Export backup…', style: TextStyle(color: _pal.textPrimary)),
        subtitle: Text('JSON file with activations, ratings and notes — import it on another phone '
            'or in the web planner.', style: sub),
        onTap: _export,
      ),
      if (!log.isEmpty)
        ListTile(
          leading: Icon(Icons.delete_forever_outlined, color: _pal.emergency),
          title: Text('Clear all activations…', style: TextStyle(color: _pal.textSecondary)),
          onTap: _busy ? null : _confirmClear,
        ),
    ]);
  }
}

ActivationImportScan _scanIsolate((String, DateTime) a) => scanActivationImport(a.$1, today: a.$2);
