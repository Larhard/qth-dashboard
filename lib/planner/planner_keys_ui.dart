/// The planner's keyboard UI (S30): the `?` help dialog, the `:` / Ctrl+K
/// command palette, the `p` program picker (+ the program-list keys the
/// phone's Programs sheet shares) and the pending-count hint. All
/// generated from the command registry (planner_shortcuts.dart); colours from
/// [Palette] only (night: pure red).
library;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/poi_category.dart';
import '../theme/palette.dart';
import 'planner_controller.dart';
import '../widgets/keyboard_nav.dart';
import 'planner_shortcuts.dart';

// ── Help ─────────────────────────────────────────────────────────────────────

/// The `?` dialog: every shortcut by group (generated from [commands]).
Future<void> showShortcutHelp(BuildContext context, {required bool dayMode, required List<PlannerCommand> commands}) =>
    showDialog<void>(
      context: context,
      builder: (_) => ShortcutHelp(dayMode: dayMode, commands: commands),
    );

/// Scrolls with j / k / ↓ / ↑, Ctrl+D / Ctrl+U / PgDn / PgUp, g / G /
/// Home / End ([helpKeyBindings]); Esc or q closes.
class ShortcutHelp extends StatefulWidget {
  final bool dayMode;
  final List<PlannerCommand> commands;
  const ShortcutHelp({super.key, required this.dayMode, required this.commands});

  @override
  State<ShortcutHelp> createState() => _ShortcutHelpState();
}

class _ShortcutHelpState extends State<ShortcutHelp> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (!isKeyPress(e)) return KeyEventResult.ignored;
    final k = chordOf(e);
    if (k == const KeyChord.char('q')) {
      if (e is KeyDownEvent) Navigator.maybePop(context);
      return KeyEventResult.handled;
    }
    return scrollForKey(_scroll.hasClients ? _scroll.position : null, k)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final dayMode = widget.dayMode;
    final p = Palette.of(dayMode);
    // A phone-width window: a narrower keys column, so the descriptions keep
    // room for whole words.
    final keysW = MediaQuery.sizeOf(context).width < 600 ? 112.0 : 200.0;
    final groups = <Widget>[];
    for (final g in ShortcutGroup.values) {
      final rows = [
        for (final c in widget.commands)
          if (c.group == g && c.inHelp && (c.keys.isNotEmpty || c.sequences.isNotEmpty || c.keysNote != null)) c,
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
              child: c.keys.isEmpty && c.sequences.isEmpty
                  ? Text(c.keysNote!, style: TextStyle(color: p.textSecondary, fontSize: 12))
                  : Wrap(spacing: 4, runSpacing: 4, children: [
                      for (final (i, k) in c.keys.indexed)
                        KeyCap(key: ValueKey('help_${c.id}_$i'), label: k.label, dayMode: dayMode),
                      for (final (i, s) in c.sequences.indexed)
                        KeyCap(
                            key: ValueKey('help_${c.id}_s$i'),
                            label: s.map((k) => k.char ?? k.label).join(' '),
                            dayMode: dayMode),
                    ]),
            ),
            const SizedBox(width: 12),
            Expanded(child: Text(c.label, style: TextStyle(color: p.textSecondary, fontSize: 13))),
          ]),
        ));
      }
    }
    return Focus(
      autofocus: true,
      skipTraversal: true,
      onKeyEvent: _onKey,
      child: AlertDialog(
        key: const ValueKey('planner_help'),
        title: const Text('Keyboard shortcuts'),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            key: const ValueKey('planner_help_scroll'),
            controller: _scroll,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(
                  'Keys work when no text field has focus (Esc leaves a field). Vim keys work next to the '
                  'arrows; a count repeats a move or zoom (3j, 2+). Here: j k / ↓ ↑ scroll, Ctrl+D Ctrl+U '
                  '(PgDn PgUp) half a page, g G (Home End) top / bottom, Esc or q closes.',
                  style: TextStyle(color: p.textDim, fontSize: 12)),
              ...groups,
            ]),
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
      ),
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

// ── Shared list pieces (palette / picker) ────────────────────────────────────

/// Keeps row [index] (all rows [extent] tall) inside [scroll]'s view.
void revealRow(ScrollController scroll, int index, double extent) {
  if (!scroll.hasClients) return;
  final pos = scroll.position, top = index * extent;
  if (top < pos.pixels) {
    pos.jumpTo(top.clamp(pos.minScrollExtent, pos.maxScrollExtent));
  } else if (top + extent > pos.pixels + pos.viewportDimension) {
    pos.jumpTo((top + extent - pos.viewportDimension).clamp(pos.minScrollExtent, pos.maxScrollExtent));
  }
}

Widget _row(Palette p, {required bool selected, required Widget child, required VoidCallback onTap, Key? key}) =>
    Material(
      key: key,
      color: selected ? p.rippleMuted.withValues(alpha: 0.22) : Colors.transparent,
      child: InkWell(
        canRequestFocus: false, // the list's own keys move the selection
        onTap: onTap,
        child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Align(alignment: Alignment.centerLeft, child: child)),
      ),
    );

Widget _filterField(Palette p,
        {required TextEditingController controller,
        required FocusNode focusNode,
        required String hint,
        required Key key,
        bool autofocus = true,
        IconData icon = Icons.keyboard_command_key,
        ValueChanged<String>? onChanged,
        ValueChanged<String>? onSubmitted}) =>
    TextField(
      key: key,
      controller: controller,
      focusNode: focusNode,
      autofocus: autofocus,
      style: TextStyle(color: p.textPrimary, fontSize: 15),
      cursorColor: p.textPrimary,
      decoration: InputDecoration(
        hintText: hint,
        prefixIcon: Icon(icon, color: p.textDim, size: 18),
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

  /// Every row is this tall (the selection is kept in view by offset).
  static const rowExtent = 36.0;

  @override
  State<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<CommandPalette> {
  final _text = TextEditingController();
  late final _focus = FocusNode(debugLabel: 'palette', onKeyEvent: _onKey);
  final _scroll = ScrollController();
  late List<PaletteEntry> _rows = widget.entries('');
  int _sel = 0;
  bool _done = false;

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _changed(String q) {
    setState(() {
      _rows = widget.entries(q);
      _sel = 0;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _run([int? i]) {
    final at = i ?? _sel;
    if (_done || at < 0 || at >= _rows.length) return;
    _done = true;
    Navigator.pop(context, _rows[at]);
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (!isKeyPress(e)) return KeyEventResult.ignored;
    final k = chordOf(e);
    final d = listMoveOf(k, vim: false);
    if (d != 0) {
      if (_rows.isNotEmpty) {
        setState(() => _sel = (_sel + d) % _rows.length);
        revealRow(_scroll, _sel, CommandPalette.rowExtent);
      }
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
          hint: 'Command — bandplan, sota, only sota, night, go to 49.5 20.1, zoom 12, q…',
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
                key: const ValueKey('palette_list'),
                controller: _scroll,
                shrinkWrap: true,
                itemExtent: CommandPalette.rowExtent,
                itemCount: _rows.length,
                itemBuilder: (_, i) {
                  final r = _rows[i];
                  return _row(p,
                      key: ValueKey('palette_row_$i'),
                      selected: i == _sel,
                      onTap: () => _run(i),
                      child: Row(children: [
                        Expanded(
                            child: Text(r.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: p.textPrimary, fontSize: 14))),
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

// ── Program list keys (picker and the phone's Programs sheet) ────────────────

/// The keys of a program list ([pickerKeyBindings]): list mode (j k move,
/// Space toggles, o only, a / n all on / off, g G ends, / filter, Enter /
/// Esc / q close) and filter mode (letters typed; ↑ ↓ / Ctrl+N Ctrl+P move;
/// Space toggles; Enter / Esc back to the list). The owner rebuilds on
/// [changed] and lays rows out [rowExtent] tall in [scroll].
class ProgramListKeys {
  ProgramListKeys({
    required this.controller,
    required this.scroll,
    required this.rowExtent,
    required this.changed,
    required this.close,
    required this.focusFilter,
    required this.focusList,
    this.reveal,
  });

  /// Brings row [i] into view (default: rows exactly [rowExtent] tall).
  final void Function(int i)? reveal;

  final PlannerController controller;
  final ScrollController scroll;
  final double rowExtent;
  final VoidCallback changed, close, focusFilter, focusList;

  /// The selected row (of the shown ones).
  int sel = 0;

  /// The keyboard was used (touch shows no selection).
  bool used = false;

  PlannerController get c => controller;

  void _move(int to, int n) {
    if (n == 0) return;
    sel = to.clamp(0, n - 1);
    used = true;
    changed();
    reveal != null ? reveal!(sel) : revealRow(scroll, sel, rowExtent);
  }

  PoiCategory? _selected(List<PoiCategory> shown) => shown.isEmpty ? null : shown[sel.clamp(0, shown.length - 1)];

  void _toggle(List<PoiCategory> shown) {
    final cat = _selected(shown);
    if (cat != null) c.setEnabled(cat, !c.isEnabled(cat));
    used = true;
    changed();
  }

  /// A key in list mode.
  KeyEventResult onListKey(KeyEvent e, List<PoiCategory> shown) {
    if (!isKeyPress(e) || textInputFocused()) return KeyEventResult.ignored;
    final k = chordOf(e);
    final d = listMoveOf(k);
    if (d != 0) {
      _move(sel + d, shown.length);
      return KeyEventResult.handled;
    }
    final b = bindingOf(pickerKeyBindings, k);
    if (b == null) {
      // 1–9 toggle like on the map.
      if (k != null && k.isDigit && k.char != '0' && e is KeyDownEvent) {
        final i = int.parse(k.char!) - 1;
        if (i < c.categories.length) c.setEnabled(c.categories[i], !c.isEnabled(c.categories[i]));
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (e is KeyRepeatEvent) return KeyEventResult.handled;
    switch (b.id) {
      case 'top':
        _move(k == const KeyChord.char('g') || k == KeyChord.home ? 0 : shown.length - 1, shown.length);
      case 'toggle':
        _toggle(shown);
      case 'solo':
        if (_selected(shown) case final cat?) c.setEnabledSet({cat});
      case 'all':
        c.setEnabledSet({...c.enabledSet, ...shown});
      case 'none':
        c.setEnabledSet(c.enabledSet.difference(shown.toSet()));
      case 'filter':
        used = true;
        focusFilter();
      case 'close':
        close();
    }
    return KeyEventResult.handled;
  }

  /// A key in the filter field.
  KeyEventResult onFieldKey(KeyEvent e, List<PoiCategory> shown) {
    if (!isKeyPress(e)) return KeyEventResult.ignored;
    final k = chordOf(e);
    final d = listMoveOf(k, vim: false);
    if (d != 0) {
      _move(sel + d, shown.length);
      return KeyEventResult.handled;
    }
    if (e is KeyRepeatEvent) return KeyEventResult.ignored;
    if (k == KeyChord.space) {
      _toggle(shown); // spaces are not needed in the (fuzzy) filter
      return KeyEventResult.handled;
    }
    if (k == KeyChord.enter || k == KeyChord.esc) {
      used = true;
      focusList();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }
}

/// A program's keys as shown in its row: "2 · s" (digit, `t` letter).
String programKeysText(List<PoiCategory> all, PoiCategory cat) {
  final n = all.indexOf(cat);
  final l = programKeyLetters[cat];
  return [if (n >= 0 && n < 9) '${n + 1}', if (l != null) l].join(' ');
}

// ── Program picker ───────────────────────────────────────────────────────────

/// The `p` picker ([pickerKeyBindings]): opens in list mode — j k / ↑ ↓
/// move, Space toggles, o only this, a / n all on / off, `/` filters (type,
/// then Enter / Esc back to the list), Enter / Esc / q close. Each row shows
/// its map keys: the digit and the `t` letter.
Future<void> showProgramPicker(BuildContext context, {required PlannerController controller}) => showDialog<void>(
      context: context,
      barrierColor: Colors.black54,
      builder: (_) => ProgramPicker(controller: controller),
    );

class ProgramPicker extends StatefulWidget {
  final PlannerController controller;
  const ProgramPicker({super.key, required this.controller});

  static const rowExtent = 34.0;

  @override
  State<ProgramPicker> createState() => _ProgramPickerState();
}

class _ProgramPickerState extends State<ProgramPicker> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  late final _list = FocusNode(debugLabel: 'program picker', skipTraversal: true, onKeyEvent: _onListKey);
  late final _field = FocusNode(debugLabel: 'program filter', onKeyEvent: _onFieldKey);
  late final _keys = ProgramListKeys(
    controller: c,
    scroll: _scroll,
    rowExtent: ProgramPicker.rowExtent,
    changed: () => setState(() {}),
    close: () => Navigator.maybePop(context),
    focusFilter: _field.requestFocus,
    focusList: _list.requestFocus,
  );

  PlannerController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    _keys.used = true; // opened from the keyboard (or the palette)
    _field.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _text.dispose();
    _scroll.dispose();
    _list.dispose();
    _field.dispose();
    super.dispose();
  }

  List<PoiCategory> get _shown => filterPrograms(c.categories, _text.text);

  KeyEventResult _onListKey(FocusNode _, KeyEvent e) => _keys.onListKey(e, _shown);
  KeyEventResult _onFieldKey(FocusNode _, KeyEvent e) => _keys.onFieldKey(e, _shown);

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: _list,
      autofocus: true,
      child: ListenableBuilder(
        listenable: c,
        builder: (context, _) {
          final p = Palette.of(c.dayMode);
          final shown = _shown;
          final sel = shown.isEmpty ? -1 : _keys.sel.clamp(0, shown.length - 1);
          final filtering = _field.hasFocus;
          return _sheet(p, key: const ValueKey('planner_program_picker'), children: [
            _filterField(p,
                key: const ValueKey('picker_field'),
                controller: _text,
                focusNode: _field,
                autofocus: false,
                icon: Icons.search,
                hint: filtering
                    ? 'Type to filter · ↑ ↓ move · Space toggle · Enter / Esc back to the list'
                    : '/ filter · j k move · Space toggle · o only · a all · n none · Enter close',
                onChanged: (_) => setState(() => _keys.sel = 0)),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 2),
              child: Text('Map keys: digit, or t + letter (toggle) · Shift+digit or T + letter (only this)',
                  key: const ValueKey('picker_letters_note'), style: TextStyle(color: p.textDim, fontSize: 11)),
            ),
            Flexible(
              child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 420),
              child: ListView.builder(
                key: const ValueKey('picker_list'),
                controller: _scroll,
                shrinkWrap: true,
                itemExtent: ProgramPicker.rowExtent,
                itemCount: shown.length,
                itemBuilder: (_, i) {
                  final cat = shown[i];
                  final on = c.isEnabled(cat);
                  return _row(p,
                      key: ValueKey('picker_row_${cat.id}'),
                      selected: i == sel,
                      onTap: () {
                        setState(() => _keys.sel = i);
                        c.setEnabled(cat, !on);
                      },
                      child: Row(children: [
                        SizedBox(
                            width: 44,
                            child: Text(programKeysText(c.categories, cat),
                                key: ValueKey('picker_keys_${cat.id}'),
                                style: TextStyle(color: p.textDim, fontSize: 12, fontFamily: 'monospace'))),
                        Icon(on ? Icons.check_box : Icons.check_box_outline_blank,
                            size: 18, color: on ? p.poi(cat) : p.textDim),
                        const SizedBox(width: 8),
                        SizedBox(
                            width: 56,
                            child: Text(cat.tag, style: TextStyle(color: on ? p.textPrimary : p.textDim, fontSize: 13))),
                        Expanded(
                            child: Text(cat.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: on ? p.textPrimary : p.textSecondary, fontSize: 13))),
                      ]));
                },
              ),
            ),
            ),
          ]);
        },
      ),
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
