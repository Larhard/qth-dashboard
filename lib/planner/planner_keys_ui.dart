/// The planner's keyboard UI (S30): the `?` help dialog, the `:` / Ctrl+K
/// command palette, the `p` program picker and the pending-count hint. All
/// generated from the command registry (planner_shortcuts.dart); colours from
/// [Palette] only (night: pure red).
library;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/poi_category.dart';
import '../theme/palette.dart';
import 'planner_controller.dart';
import 'planner_shortcuts.dart';

// ── Help ─────────────────────────────────────────────────────────────────────

/// The `?` dialog: every shortcut by group (generated from [commands]).
Future<void> showShortcutHelp(BuildContext context, {required bool dayMode, required List<PlannerCommand> commands}) =>
    showDialog<void>(
      context: context,
      builder: (_) => ShortcutHelp(dayMode: dayMode, commands: commands),
    );

class ShortcutHelp extends StatelessWidget {
  final bool dayMode;
  final List<PlannerCommand> commands;
  const ShortcutHelp({super.key, required this.dayMode, required this.commands});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    // A phone-width window: a narrower keys column, so the descriptions keep
    // room for whole words.
    final keysW = MediaQuery.sizeOf(context).width < 600 ? 112.0 : 200.0;
    final groups = <Widget>[];
    for (final g in ShortcutGroup.values) {
      final rows = [
        for (final c in commands)
          if (c.group == g && (c.keys.isNotEmpty || c.keysNote != null)) c,
      ];
      if (rows.isEmpty) continue;
      groups.add(Padding(
        padding: const EdgeInsets.only(top: 12, bottom: 4),
        child: Text(g.title, style: TextStyle(color: p.textPrimary, fontSize: 15, fontWeight: FontWeight.w600)),
      ));
      for (final c in rows) {
        groups.add(Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(
              width: keysW,
              child: c.keys.isEmpty
                  ? Text(c.keysNote!, style: TextStyle(color: p.textSecondary, fontSize: 12))
                  : Wrap(spacing: 4, runSpacing: 4, children: [
                      for (final (i, k) in c.keys.indexed)
                        KeyCap(key: ValueKey('help_${c.id}_$i'), label: k.label, dayMode: dayMode),
                    ]),
            ),
            const SizedBox(width: 12),
            Expanded(child: Text(c.label, style: TextStyle(color: p.textSecondary, fontSize: 13))),
          ]),
        ));
      }
    }
    return AlertDialog(
      key: const ValueKey('planner_help'),
      scrollable: true,
      title: const Text('Keyboard shortcuts'),
      content: SizedBox(
        width: 560,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text('Keys work when no text field has focus (Esc leaves a field). '
              'Vim keys work next to the arrows; a count repeats a move or zoom (3j, 2+).',
              style: TextStyle(color: p.textDim, fontSize: 12)),
          ...groups,
        ]),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
    );
  }
}

/// A key drawn as a key cap ("Ctrl+K", "h", "←").
class KeyCap extends StatelessWidget {
  final String label;
  final bool dayMode;
  const KeyCap({super.key, required this.label, required this.dayMode});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: BorderRadius.circular(4)),
      child: Text(label, style: TextStyle(color: p.textPrimary, fontSize: 12, fontFamily: 'monospace')),
    );
  }
}

// ── Shared list keys (palette / picker) ──────────────────────────────────────

/// ↓ / Ctrl+N / Ctrl+J → 1, ↑ / Ctrl+P / Ctrl+K → -1, else 0.
int _listMove(KeyChord? k) {
  if (k == null) return 0;
  if (k == const KeyChord.key(LogicalKeyboardKey.arrowDown) ||
      k == const KeyChord.ctrl('n') ||
      k == const KeyChord.ctrl('j')) {
    return 1;
  }
  if (k == const KeyChord.key(LogicalKeyboardKey.arrowUp) ||
      k == const KeyChord.ctrl('p') ||
      k == const KeyChord.ctrl('k')) {
    return -1;
  }
  return 0;
}

bool _isPress(KeyEvent e) => e is KeyDownEvent || e is KeyRepeatEvent;

Widget _row(Palette p, {required bool selected, required Widget child, required VoidCallback onTap, Key? key}) =>
    Material(
      key: key,
      color: selected ? p.rippleMuted.withValues(alpha: 0.22) : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7), child: child),
      ),
    );

Widget _filterField(Palette p,
        {required TextEditingController controller,
        required FocusNode focusNode,
        required String hint,
        required Key key,
        ValueChanged<String>? onChanged,
        ValueChanged<String>? onSubmitted}) =>
    TextField(
      key: key,
      controller: controller,
      focusNode: focusNode,
      autofocus: true,
      style: TextStyle(color: p.textPrimary, fontSize: 15),
      cursorColor: p.textPrimary,
      decoration: InputDecoration(
        hintText: hint,
        prefixIcon: Icon(Icons.keyboard_command_key, color: p.textDim, size: 18),
      ),
      onChanged: onChanged,
      onSubmitted: onSubmitted,
    );

/// The palette / picker panel: 560 wide (less on a phone: 8 px margins),
/// clear of the notch and of the on-screen keyboard.
Widget _sheet(Palette p, {required Key key, required List<Widget> children}) => Builder(
    builder: (context) => Padding(
    padding: MediaQuery.paddingOf(context) +
        EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom) +
        const EdgeInsets.all(8),
    child: Align(
      alignment: const Alignment(0, -0.6),
      child: Material(
        key: key,
        color: p.sheetBg,
        shape: RoundedRectangleBorder(side: BorderSide(color: p.border), borderRadius: BorderRadius.circular(6)),
        child: SizedBox(
          width: 560,
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
          ),
        ),
      ),
    ),
    ),
  );

// ── Palette ──────────────────────────────────────────────────────────────────

/// The `:` / Ctrl+K palette; returns the chosen row (the caller runs it once
/// the palette has closed).
Future<PaletteEntry?> showCommandPalette(
  BuildContext context, {
  required bool dayMode,
  required List<PaletteEntry> Function(String query) entries,
}) =>
    showDialog<PaletteEntry>(
      context: context,
      barrierColor: Colors.black54,
      builder: (_) => CommandPalette(dayMode: dayMode, entries: entries),
    );

class CommandPalette extends StatefulWidget {
  final bool dayMode;
  final List<PaletteEntry> Function(String query) entries;
  const CommandPalette({super.key, required this.dayMode, required this.entries});

  @override
  State<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<CommandPalette> {
  final _text = TextEditingController();
  late final _focus = FocusNode(debugLabel: 'palette', onKeyEvent: _onKey);
  late List<PaletteEntry> _rows = widget.entries('');
  int _sel = 0;
  bool _done = false;

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _changed(String q) => setState(() {
        _rows = widget.entries(q);
        _sel = 0;
      });

  void _run([int? i]) {
    final at = i ?? _sel;
    if (_done || at < 0 || at >= _rows.length) return;
    _done = true;
    Navigator.pop(context, _rows[at]);
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (!_isPress(e)) return KeyEventResult.ignored;
    final k = chordOf(e);
    final d = _listMove(k);
    if (d != 0) {
      if (_rows.isNotEmpty) setState(() => _sel = (_sel + d) % _rows.length);
      return KeyEventResult.handled;
    }
    if (k == KeyChord.enter) {
      _run();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(widget.dayMode);
    return _sheet(p, key: const ValueKey('planner_palette'), children: [
      _filterField(p,
          key: const ValueKey('palette_field'),
          controller: _text,
          focusNode: _focus,
          hint: 'Command — bandplan, sota, night, go to 49.5 20.1, zoom 12, q…',
          onChanged: _changed,
          onSubmitted: (_) => _run()),
      const SizedBox(height: 6),
      Flexible(
        child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 380),
        child: _rows.isEmpty
            ? Padding(
                padding: const EdgeInsets.all(12),
                child: Text('No matching command', style: TextStyle(color: p.textDim, fontSize: 13)))
            : ListView.builder(
                shrinkWrap: true,
                itemCount: _rows.length,
                itemBuilder: (_, i) {
                  final r = _rows[i];
                  return _row(p,
                      key: ValueKey('palette_row_$i'),
                      selected: i == _sel,
                      onTap: () => _run(i),
                      child: Row(children: [
                        Expanded(child: Text(r.label, style: TextStyle(color: p.textPrimary, fontSize: 14))),
                        if (r.keysLabel.isNotEmpty)
                          Text(r.keysLabel, style: TextStyle(color: p.textDim, fontSize: 12, fontFamily: 'monospace')),
                      ]));
                },
              ),
        ),
      ),
    ]);
  }
}

// ── Program picker ───────────────────────────────────────────────────────────

/// The `p` picker: type to filter; j / k or the arrows move; Space toggles
/// (stays open); Enter toggles and closes; with an empty filter `a` = all
/// on, `x` = all off and 1–9 toggle like on the map.
Future<void> showProgramPicker(BuildContext context, {required PlannerController controller}) => showDialog<void>(
      context: context,
      barrierColor: Colors.black54,
      builder: (_) => ProgramPicker(controller: controller),
    );

class ProgramPicker extends StatefulWidget {
  final PlannerController controller;
  const ProgramPicker({super.key, required this.controller});

  @override
  State<ProgramPicker> createState() => _ProgramPickerState();
}

class _ProgramPickerState extends State<ProgramPicker> {
  final _text = TextEditingController();
  late final _focus = FocusNode(debugLabel: 'program picker', onKeyEvent: _onKey);
  int _sel = 0;

  PlannerController get c => widget.controller;

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  List<PoiCategory> get _shown {
    final q = _text.text.trim().toLowerCase();
    if (q.isEmpty) return c.categories;
    final scored = <(PoiCategory, int)>[];
    for (final cat in c.categories) {
      int? best;
      for (final t in [cat.label.toLowerCase(), cat.tag.toLowerCase(), cat.id]) {
        final s = fuzzyScore(q, t);
        if (s != null && (best == null || s > best)) best = s;
      }
      if (best != null) scored.add((cat, best));
    }
    scored.sort((a, b) => b.$2.compareTo(a.$2));
    return [for (final s in scored) s.$1];
  }

  void _toggle(PoiCategory cat) => c.setEnabled(cat, !c.isEnabled(cat));

  void _all(bool on) {
    for (final cat in c.categories) {
      c.setEnabled(cat, on);
    }
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (!_isPress(e)) return KeyEventResult.ignored;
    final k = chordOf(e);
    final empty = _text.text.isEmpty;
    final shown = _shown;
    var d = _listMove(k);
    if (empty && k == const KeyChord.char('j')) d = 1;
    if (empty && k == const KeyChord.char('k')) d = -1;
    if (d != 0) {
      if (shown.isNotEmpty) setState(() => _sel = (_sel + d) % shown.length);
      return KeyEventResult.handled;
    }
    if (e is KeyRepeatEvent) return KeyEventResult.ignored;
    final sel = shown.isEmpty ? null : shown[_sel.clamp(0, shown.length - 1)];
    if (k == const KeyChord.char(' ')) {
      if (sel != null) _toggle(sel);
      return KeyEventResult.handled;
    }
    if (k == KeyChord.enter) {
      if (sel != null) _toggle(sel);
      Navigator.pop(context);
      return KeyEventResult.handled;
    }
    if (empty && k != null && k.char != null && !k.ctrl) {
      switch (k.char!) {
        case 'a':
          _all(true);
          return KeyEventResult.handled;
        case 'x':
          _all(false);
          return KeyEventResult.handled;
        case final ch when k.isDigit && ch != '0':
          final i = int.parse(ch) - 1;
          if (i < c.categories.length) _toggle(c.categories[i]);
          return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final p = Palette.of(c.dayMode);
        final shown = _shown;
        final sel = shown.isEmpty ? -1 : _sel.clamp(0, shown.length - 1);
        return _sheet(p, key: const ValueKey('planner_program_picker'), children: [
          _filterField(p,
              key: const ValueKey('picker_field'),
              controller: _text,
              focusNode: _focus,
              hint: 'Programs — type to filter · Space toggle · Enter toggle + close · a all · x none',
              onChanged: (_) => setState(() => _sel = 0)),
          const SizedBox(height: 6),
          Flexible(
            child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 420),
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: shown.length,
              itemBuilder: (_, i) {
                final cat = shown[i];
                final on = c.isEnabled(cat);
                final n = c.categories.indexOf(cat);
                return _row(p,
                    key: ValueKey('picker_row_${cat.id}'),
                    selected: i == sel,
                    onTap: () {
                      setState(() => _sel = i);
                      _toggle(cat);
                    },
                    child: Row(children: [
                      SizedBox(
                          width: 18,
                          child: Text(n < 9 ? '${n + 1}' : '',
                              style: TextStyle(color: p.textDim, fontSize: 12, fontFamily: 'monospace'))),
                      Icon(on ? Icons.check_box : Icons.check_box_outline_blank,
                          size: 18, color: on ? p.poi(cat) : p.textDim),
                      const SizedBox(width: 8),
                      SizedBox(
                          width: 56,
                          child: Text(cat.tag, style: TextStyle(color: on ? p.textPrimary : p.textDim, fontSize: 13))),
                      Expanded(
                          child: Text(cat.label,
                              style: TextStyle(color: on ? p.textPrimary : p.textSecondary, fontSize: 13))),
                    ]));
              },
            ),
          ),
          ),
        ]);
      },
    );
  }
}

// ── Count hint ───────────────────────────────────────────────────────────────

/// The pending vim count ("3") in a small corner box; nothing otherwise.
class KeyCountHint extends StatelessWidget {
  final ValueListenable<String?> pending;
  final bool dayMode;
  const KeyCountHint({super.key, required this.pending, required this.dayMode});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String?>(
      valueListenable: pending,
      builder: (_, v, __) {
        if (v == null) return const SizedBox.shrink();
        final p = Palette.of(dayMode);
        return IgnorePointer(
          child: Container(
            key: const ValueKey('planner_count_hint'),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: p.sheetBg.withValues(alpha: 0.92),
              border: Border.all(color: p.border),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(v, style: TextStyle(color: p.textPrimary, fontSize: 13, fontFamily: 'monospace')),
          ),
        );
      },
    );
  }
}
