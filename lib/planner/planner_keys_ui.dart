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

/// The keys of a program list ([pickerKeyBindings]), one set whether the
/// filter field or the list has the keyboard: letters filter at once (typed
/// into the field; from the list they move the keyboard there), ↑ ↓ /
/// Ctrl+N Ctrl+P / Ctrl+J Ctrl+K move, Home / End first / last, Space
/// toggles, Ctrl+O only this, Ctrl+A / Ctrl+D all listed on / off, 1–9
/// toggle like on the map, Enter closes, Esc clears the filter, then
/// closes. The owner rebuilds on [changed] and lays rows out [rowExtent]
/// tall in [scroll].
class ProgramListKeys {
  ProgramListKeys({
    required this.controller,
    required this.scroll,
    required this.rowExtent,
    required this.changed,
    required this.close,
    required this.filter,
    this.filterField,
    this.reveal,
    this.onBarChanged,
  });

  /// Brings row [i] into view (default: rows exactly [rowExtent] tall).
  final void Function(int i)? reveal;

  /// [cat] was pinned / unpinned / moved: a list in bar order keeps it
  /// selected (the owner sets [sel] to its new row).
  final void Function(PoiCategory cat)? onBarChanged;

  final PlannerController controller;
  final ScrollController scroll;
  final double rowExtent;
  final VoidCallback changed, close;

  /// The filter text.
  final TextEditingController filter;

  /// The filter field's node (null: no field — few programs); a letter typed
  /// in the list goes there.
  final FocusNode? filterField;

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

  /// A key in the list or its filter field.
  KeyEventResult onKey(KeyEvent e, List<PoiCategory> shown) {
    if (!isKeyPress(e)) return KeyEventResult.ignored;
    // Alt+↑ ↓ (or Shift+↑ ↓): the highlighted pinned program one place up /
    // down the bar (its digit changes). chordOf drops Alt chords, so first.
    final hk = HardwareKeyboard.instance;
    final arrow = e.logicalKey == LogicalKeyboardKey.arrowUp
        ? -1
        : e.logicalKey == LogicalKeyboardKey.arrowDown
            ? 1
            : 0;
    if (arrow != 0 && (hk.isAltPressed || hk.isShiftPressed) && !hk.isControlPressed && !hk.isMetaPressed) {
      if (_selected(shown) case final cat? when c.isPinned(cat)) {
        c.movePinned(cat, arrow);
        used = true;
        onBarChanged?.call(cat);
        changed();
      }
      return KeyEventResult.handled;
    }
    final k = chordOf(e);
    if (k == null) return KeyEventResult.ignored;
    final d = listMoveOf(k, vim: false);
    if (d != 0) {
      // Touch showed no selection: the first key shows the first row.
      _move(used ? sel + d : 0, shown.length);
      return KeyEventResult.handled;
    }
    if (k == KeyChord.home || k == KeyChord.end) {
      _move(k == KeyChord.home ? 0 : shown.length - 1, shown.length);
      return KeyEventResult.handled;
    }
    final b = bindingOf(pickerKeyBindings, k);
    if (b != null) {
      if (e is KeyRepeatEvent) return KeyEventResult.handled;
      used = true;
      switch (b.id) {
        case 'toggle':
          if (_selected(shown) case final cat?) c.setEnabled(cat, !c.isEnabled(cat));
        case 'solo':
          if (_selected(shown) case final cat?) c.setEnabledSet({cat});
        case 'all':
          c.setEnabledSet({...c.enabledSet, ...shown});
        case 'none':
          c.setEnabledSet(c.enabledSet.difference(shown.toSet()));
        case 'pin':
          if (_selected(shown) case final cat?) {
            c.setPinned(cat, !c.isPinned(cat));
            onBarChanged?.call(cat);
          }
        case 'close':
          if (k == KeyChord.esc && filter.text.isNotEmpty) {
            filter.clear();
            sel = 0;
          } else {
            close();
          }
      }
      changed();
      return KeyEventResult.handled;
    }
    // 1–9 toggle like on the map (program names have no digits).
    if (k.isDigit && k.char != '0') {
      if (e is KeyDownEvent) {
        final i = int.parse(k.char!) - 1, bar = c.pinnedCategories;
        if (i < bar.length) c.setEnabled(bar[i], !c.isEnabled(bar[i]));
      }
      return KeyEventResult.handled;
    }
    // A letter typed in the list: into the filter (the field gets the
    // keyboard); in the field it is text already.
    final f = filterField;
    if (f != null && !f.hasFocus && !k.ctrl && k.char != null && e is KeyDownEvent) {
      final t = filter.text + k.char!;
      filter.value = TextEditingValue(text: t, selection: TextSelection.collapsed(offset: t.length));
      sel = 0;
      used = true;
      f.requestFocus();
      changed();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }
}

/// The program list's footer: its keys.
const programListKeysHint =
    'Type to filter · ↑ ↓ move · Space toggle · Ctrl+O only · Ctrl+A all on · Ctrl+D all off · 1–9 · '
    'Ctrl+B pin to the bar · Alt+↑ ↓ bar order · Enter close · Esc clear / close';

/// A program's keys as shown in its row: "2 · s" (digit, `t` letter).
String programKeysText(List<PoiCategory> all, PoiCategory cat) {
  final n = all.indexOf(cat);
  final l = programKeyLetters[cat];
  return [if (n >= 0 && n < 9) '${n + 1}', if (l != null) l].join(' ');
}

/// The "pinned to the bar" pin of a program row (picker, Programs sheet):
/// a tap pins the program (at the end of the pinned ones) or unpins it.
class BarPinButton extends StatelessWidget {
  final PlannerController controller;
  final PoiCategory category;
  final double size;
  const BarPinButton({super.key, required this.controller, required this.category, this.size = 18});

  @override
  Widget build(BuildContext context) {
    final c = controller, p = Palette.of(c.dayMode), on = c.isPinned(category);
    return IconButton(
      key: ValueKey('bar_pin_${category.id}'),
      tooltip: on ? 'Pinned to the top bar — unpin (Ctrl+B)' : 'Pin to the top bar (Ctrl+B)',
      visualDensity: VisualDensity.compact,
      iconSize: size,
      focusNode: _noFocus, // the list's keys (Ctrl+B) pin; no extra Tab stops
      icon: Icon(on ? Icons.push_pin : Icons.push_pin_outlined, color: on ? p.textPrimary : p.textFaint),
      onPressed: () => c.setPinned(category, !on),
    );
  }

  static final _noFocus = FocusNode(canRequestFocus: false, skipTraversal: true);
}

/// Up / down along the bar for a pinned program (the mouse way of
/// Alt+↑ ↓).
class BarMoveButtons extends StatelessWidget {
  final PlannerController controller;
  final PoiCategory category;
  const BarMoveButtons({super.key, required this.controller, required this.category});

  @override
  Widget build(BuildContext context) {
    final c = controller, p = Palette.of(c.dayMode);
    final pinned = c.pinnedCategories, i = pinned.indexOf(category);
    Widget b(String id, IconData icon, String tip, int d, bool can) => IconButton(
          key: ValueKey('bar_${id}_${category.id}'),
          tooltip: tip,
          visualDensity: VisualDensity.compact,
          iconSize: 16,
          focusNode: BarPinButton._noFocus,
          icon: Icon(icon, color: can ? p.textSecondary : p.textFaint),
          onPressed: can ? () => c.movePinned(category, d) : null,
        );
    return Row(mainAxisSize: MainAxisSize.min, children: [
      b('up', Icons.arrow_upward, 'Earlier on the bar (Alt+↑)', -1, i > 0),
      b('down', Icons.arrow_downward, 'Later on the bar (Alt+↓)', 1, i >= 0 && i < pinned.length - 1),
    ]);
  }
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
  late final _list = FocusNode(debugLabel: 'program picker', skipTraversal: true, onKeyEvent: _onKey);
  final _field = FocusNode(debugLabel: 'program filter');
  late final ProgramListKeys _keys = ProgramListKeys(
    controller: c,
    scroll: _scroll,
    rowExtent: ProgramPicker.rowExtent,
    changed: () => setState(() {}),
    close: () => Navigator.maybePop(context),
    filter: _text,
    filterField: _field,
    // Pinned / moved: the selection follows the program to its new row.
    onBarChanged: (cat) => _keys.sel = _shown.indexOf(cat).clamp(0, 1 << 20),
  );

  PlannerController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    _keys.used = true; // opened from the keyboard (or the palette)
  }

  @override
  void dispose() {
    _text.dispose();
    _scroll.dispose();
    _list.dispose();
    _field.dispose();
    super.dispose();
  }

  /// The bar programs first (bar order: their digits 1, 2, …), then the
  /// rest; a filter ranks by match.
  List<PoiCategory> get _shown {
    final bar = c.barCategories;
    return filterPrograms([...bar, for (final cat in c.categories) if (!bar.contains(cat)) cat], _text.text);
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) => _keys.onKey(e, _shown);

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: _list,
      child: ListenableBuilder(
        listenable: c,
        builder: (context, _) {
          final p = Palette.of(c.dayMode);
          final shown = _shown;
          final sel = shown.isEmpty ? -1 : _keys.sel.clamp(0, shown.length - 1);
          return _sheet(p, key: const ValueKey('planner_program_picker'), children: [
            _filterField(p,
                key: const ValueKey('picker_field'),
                controller: _text,
                focusNode: _field,
                // Letters filter at once (no `/` first).
                autofocus: true,
                icon: Icons.search,
                hint: 'Filter — SOTA, parks, islands…',
                onChanged: (_) => setState(() => _keys.sel = 0)),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
              child: Text(programListKeysHint,
                  key: const ValueKey('picker_keys_hint'), style: TextStyle(color: p.textDim, fontSize: 11)),
            ),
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
                            child: Text(programKeysText(c.pinnedCategories, cat),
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
                        if (c.isPinned(cat) && c.barCustomised) BarMoveButtons(controller: c, category: cat),
                        BarPinButton(controller: c, category: cat),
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
