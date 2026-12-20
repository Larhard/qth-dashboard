import 'package:flutter/material.dart';

import '../models/poi_category.dart';
import '../models/poi_user_data.dart';
import '../services/activation_service.dart';
import '../theme/material_theme.dart';
import '../theme/palette.dart';

/// Icon of the "avoid" rating (detail sheets, Nearby rows) — distinct from
/// the favourite star.
const IconData poiAvoidIcon = Icons.block;

/// Rating control for a detail sheet header (phone + web planner): a star
/// (favourite) and an "avoid" button (verified not attractive / not
/// accessible — hidden by the default rating filter). Three levels: neither
/// (default), favourite, avoid. Tapping a lit button clears it; tapping the
/// other one switches (they exclude each other). No confirmation either way
/// (nothing is deleted; a note stays). Rebuilds on
/// [ActivationService.revision] — no timers.
class PoiRatingControl extends StatelessWidget {
  final PoiCategory category;

  /// POI id ([poiRefId] / [poiPlaceId]; `PoiHit.userId`).
  final String id;
  final bool dayMode;

  /// Defaults to [ActivationService.instance].
  final ActivationService? service;

  const PoiRatingControl(
      {super.key, required this.category, required this.id, required this.dayMode, this.service});

  @override
  Widget build(BuildContext context) {
    final svc = service ?? ActivationService.instance;
    return ValueListenableBuilder<int>(
      valueListenable: svc.revision,
      builder: (context, _, __) {
        final p = Palette.of(dayMode);
        final r = svc.ratingFor(category, id);
        final fav = r == PoiRating.favourite, avoid = r == PoiRating.avoid;
        final style = IconButton.styleFrom(overlayColor: p.rippleMuted);
        return Row(mainAxisSize: MainAxisSize.min, children: [
          IconButton(
            key: const ValueKey('avoidToggle'),
            tooltip: avoid ? 'Rated "avoid" — tap to clear' : 'Avoid (not suitable / not accessible)',
            isSelected: avoid,
            icon: Icon(poiAvoidIcon,
                size: 24, color: avoid ? p.amber : p.textDim, semanticLabel: avoid ? 'Avoided' : 'Not avoided'),
            style: style,
            onPressed: () => svc.setRating(category, id, avoid ? PoiRating.none : PoiRating.avoid),
          ),
          IconButton(
            key: const ValueKey('favToggle'),
            tooltip: fav ? 'Remove from favourites' : 'Add to favourites',
            isSelected: fav,
            icon: Icon(fav ? Icons.star : Icons.star_border,
                size: 26, color: fav ? p.poi(category) : p.textDim, semanticLabel: fav ? 'Favourite' : 'Not favourite'),
            style: style,
            onPressed: () => svc.setRating(category, id, fav ? PoiRating.none : PoiRating.favourite),
          ),
        ]);
      },
    );
  }
}

/// "Note" section of a detail sheet (phone + web planner): the note text, and
/// "Add note" / "Edit" (a multi-line editor dialog) / "Delete" (after a
/// confirmation). Web-safe; rebuilds on [ActivationService.revision].
class PoiNoteBlock extends StatelessWidget {
  final PoiCategory category;

  /// POI id ([poiRefId] / [poiPlaceId]; `PoiHit.userId`).
  final String id;

  /// What the note is about (dialog titles), e.g. "SP/BZ-005" or a city name.
  final String title;
  final bool dayMode;

  /// Defaults to [ActivationService.instance].
  final ActivationService? service;

  const PoiNoteBlock({
    super.key,
    required this.category,
    required this.id,
    required this.title,
    required this.dayMode,
    this.service,
  });

  ActivationService get _svc => service ?? ActivationService.instance;

  Future<void> _edit(BuildContext context) async {
    final cur = _svc.noteFor(category, id);
    final text = await showPoiNoteEditor(context, dayMode: dayMode, title: title, initial: cur ?? '');
    if (text == null || !context.mounted) return;
    if (text.trim().isEmpty) {
      if (cur != null) await _confirmDelete(context); // clearing = deleting: ask first
      return;
    }
    await _svc.setNote(category, id, text);
  }

  Future<void> _confirmDelete(BuildContext context) async {
    final p = Palette.of(dayMode);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.sheetBg,
        surfaceTintColor: Colors.transparent,
        title: Text('Delete note?', style: TextStyle(color: p.textPrimary, fontSize: 18)),
        content: Text('Delete your note on $title? This cannot be undone.',
            style: TextStyle(color: p.textSecondary, fontSize: 14)),
        actions: [
          TextButton(
            key: const ValueKey('noteDeleteCancel'),
            onPressed: () => Navigator.pop(ctx, false),
            style: TextButton.styleFrom(foregroundColor: p.textSecondary, overlayColor: p.rippleMuted),
            child: const Text('Cancel'),
          ),
          TextButton(
            key: const ValueKey('noteDeleteConfirm'),
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: p.emergency, overlayColor: p.rippleMuted),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok == true) await _svc.setNote(category, id, '');
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: _svc.revision,
        builder: (context, _, __) => _build(context),
      );

  Widget _build(BuildContext context) {
    final p = Palette.of(dayMode);
    final note = _svc.noteFor(category, id);
    ButtonStyle outline(Color side) =>
        OutlinedButton.styleFrom(side: BorderSide(color: side), overlayColor: p.rippleMuted);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 16, bottom: 4),
          child: Text('NOTE',
              style: TextStyle(fontSize: 11, color: p.textDim, letterSpacing: 2, fontWeight: FontWeight.w700)),
        ),
        if (note != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: SelectableText(note,
                key: const ValueKey('noteText'), style: TextStyle(fontSize: 14, color: p.textPrimary, height: 1.35)),
          ),
        Wrap(spacing: 10, runSpacing: 8, children: [
          OutlinedButton.icon(
            key: ValueKey(note == null ? 'noteAdd' : 'noteEdit'),
            onPressed: () => _edit(context),
            icon: Icon(note == null ? Icons.note_add_outlined : Icons.edit_note, size: 18, color: p.textSecondary),
            label: Text(note == null ? 'Add note' : 'Edit', style: TextStyle(color: p.textSecondary)),
            style: outline(p.border),
          ),
          if (note != null)
            OutlinedButton.icon(
              key: const ValueKey('noteDelete'),
              onPressed: () => _confirmDelete(context),
              icon: Icon(Icons.delete_outline, size: 18, color: p.textDim),
              label: Text('Delete', style: TextStyle(color: p.textDim)),
              style: outline(p.border),
            ),
        ]),
      ],
    );
  }
}

/// Multi-line note editor (Palette themed; night: pure red on black). Pops
/// the edited text on Save (may be empty), null on Cancel. The whole dialog
/// scrolls (landscape + keyboard: Save stays reachable) and stays above the
/// keyboard. The length limit is [PoiUserData.noteLimitFor] the [initial]
/// text: a longer merged note is shown and saved whole.
Future<String?> showPoiNoteEditor(BuildContext context,
        {required bool dayMode, required String title, String initial = ''}) =>
    showDialog<String>(
      context: context,
      builder: (_) => _NoteEditorDialog(dayMode: dayMode, title: title, initial: initial),
    );

class _NoteEditorDialog extends StatefulWidget {
  final bool dayMode;
  final String title;
  final String initial;
  const _NoteEditorDialog({required this.dayMode, required this.title, required this.initial});

  @override
  State<_NoteEditorDialog> createState() => _NoteEditorDialogState();
}

class _NoteEditorDialogState extends State<_NoteEditorDialog> {
  late final _ctrl = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(widget.dayMode);
    return Theme(
      data: paletteTheme(p, surface: p.sheetBg),
      child: AlertDialog(
        backgroundColor: p.sheetBg,
        surfaceTintColor: Colors.transparent,
        scrollable: true, // landscape + keyboard leaves little height
        title: Text('Note — ${widget.title}',
            maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(color: p.textPrimary, fontSize: 18)),
        content: SizedBox(
          width: 480,
          child: TextField(
            key: const ValueKey('noteField'),
            controller: _ctrl,
            autofocus: true,
            minLines: 4,
            maxLines: 10,
            maxLength: PoiUserData.noteLimitFor(widget.initial),
            keyboardType: TextInputType.multiline,
            textCapitalization: TextCapitalization.sentences,
            style: TextStyle(color: p.textPrimary, fontSize: 15, height: 1.35),
            cursorColor: p.textPrimary,
            decoration: InputDecoration(
              hintText: 'Parking, access, best spot, who to call…',
              hintStyle: TextStyle(color: p.textFaint),
              counterStyle: TextStyle(color: p.textDim, fontSize: 11),
              enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: p.border)),
              focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: p.textSecondary)),
            ),
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('noteCancel'),
            onPressed: () => Navigator.pop(context),
            style: TextButton.styleFrom(foregroundColor: p.textSecondary, overlayColor: p.rippleMuted),
            child: const Text('Cancel'),
          ),
          TextButton(
            key: const ValueKey('noteSave'),
            onPressed: () => Navigator.pop(context, _ctrl.text),
            style: TextButton.styleFrom(foregroundColor: p.textPrimary, overlayColor: p.rippleMuted),
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }
}
