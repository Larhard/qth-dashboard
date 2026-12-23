/// Keyboard navigation shared by the web planner and the screens it opens
/// (bandplan, program guides, dialogs): key chords, scroll keys, focus moves,
/// the focus ring, key hints and per-dialog letter keys.
///
/// - Keys never fire while a text field has focus ([textInputFocused]).
/// - Vim keys next to the obvious ones: j / k next to ↓ / ↑, Ctrl+D / Ctrl+U
///   next to PgDn / PgUp, g / G next to Home / End.
/// - Hints ([KeyHint], [KeyHintsBar]) show only while a keyboard or mouse is
///   in use ([FocusHighlightMode.traditional]), so touch screens look as before.
/// - Colours from [Palette] only (night: the red ramp).
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/palette.dart';

// ── Chords ───────────────────────────────────────────────────────────────────

/// One key (with modifiers) as the planner matches it.
///
/// Printable keys match by the character typed ([char]: "h", "H" = Shift+h,
/// "?", "+"), so they work on any keyboard layout; the others by key
/// ([key]: Esc, Enter, arrows, PgUp…, optionally with Shift; Shift+1–9 by
/// key too, as the character differs between layouts). [ctrl]: Ctrl + a letter.
@immutable
class KeyChord {
  final String? char;
  final LogicalKeyboardKey? key;
  final bool ctrl, shift;
  const KeyChord.char(String this.char)
      : key = null,
        ctrl = false,
        shift = false;
  const KeyChord.ctrl(String letter)
      : char = letter,
        key = null,
        ctrl = true,
        shift = false;
  const KeyChord.key(LogicalKeyboardKey this.key, {this.shift = false})
      : char = null,
        ctrl = false;

  static const esc = KeyChord.key(LogicalKeyboardKey.escape);
  static const enter = KeyChord.key(LogicalKeyboardKey.enter);
  static const space = KeyChord.char(' ');
  static const up = KeyChord.key(LogicalKeyboardKey.arrowUp);
  static const down = KeyChord.key(LogicalKeyboardKey.arrowDown);
  static const left = KeyChord.key(LogicalKeyboardKey.arrowLeft);
  static const right = KeyChord.key(LogicalKeyboardKey.arrowRight);
  static const pageUp = KeyChord.key(LogicalKeyboardKey.pageUp);
  static const pageDown = KeyChord.key(LogicalKeyboardKey.pageDown);
  static const home = KeyChord.key(LogicalKeyboardKey.home);
  static const end = KeyChord.key(LogicalKeyboardKey.end);

  /// Shift + digit [n] (1–9), matched by key.
  static KeyChord shiftDigit(int n) => KeyChord.key(_digitKeys[n - 1], shift: true);

  /// A digit 1–9 / 0 typed (count prefix or layer toggle).
  bool get isDigit => !ctrl && char != null && RegExp(r'^[0-9]$').hasMatch(char!);

  /// As shown in help, the palette and tooltips: "h", "Shift+H", "?",
  /// "Ctrl+K", "Esc", "←", "Shift+←", "PgDn", "Shift+1".
  String get label {
    if (ctrl) return 'Ctrl+${char!.toUpperCase()}';
    final c = char;
    if (c != null) {
      if (c == ' ') return 'Space';
      if (RegExp(r'^[A-Z]$').hasMatch(c)) return 'Shift+$c';
      return c;
    }
    final k = switch (key) {
      LogicalKeyboardKey.escape => 'Esc',
      LogicalKeyboardKey.enter => 'Enter',
      LogicalKeyboardKey.arrowLeft => '←',
      LogicalKeyboardKey.arrowRight => '→',
      LogicalKeyboardKey.arrowUp => '↑',
      LogicalKeyboardKey.arrowDown => '↓',
      LogicalKeyboardKey.pageUp => 'PgUp',
      LogicalKeyboardKey.pageDown => 'PgDn',
      LogicalKeyboardKey.home => 'Home',
      LogicalKeyboardKey.end => 'End',
      LogicalKeyboardKey.delete => 'Del',
      LogicalKeyboardKey.contextMenu => 'Menu',
      _ => key?.keyLabel ?? '?',
    };
    return shift ? 'Shift+$k' : k;
  }

  @override
  bool operator ==(Object other) =>
      other is KeyChord && other.char == char && other.key == key && other.ctrl == ctrl && other.shift == shift;
  @override
  int get hashCode => Object.hash(char, key, ctrl, shift);

  @override
  String toString() => label;
}

/// Keys matched by [KeyChord.key] (no character).
final _namedKeys = {
  LogicalKeyboardKey.escape,
  LogicalKeyboardKey.enter,
  LogicalKeyboardKey.numpadEnter,
  LogicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight,
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.pageUp,
  LogicalKeyboardKey.pageDown,
  LogicalKeyboardKey.home,
  LogicalKeyboardKey.end,
  LogicalKeyboardKey.delete,
  LogicalKeyboardKey.f10,
  LogicalKeyboardKey.contextMenu,
};

const _digitKeys = [
  LogicalKeyboardKey.digit1,
  LogicalKeyboardKey.digit2,
  LogicalKeyboardKey.digit3,
  LogicalKeyboardKey.digit4,
  LogicalKeyboardKey.digit5,
  LogicalKeyboardKey.digit6,
  LogicalKeyboardKey.digit7,
  LogicalKeyboardKey.digit8,
  LogicalKeyboardKey.digit9,
];

/// The chord of a key event; null for keys the planner never binds (Alt /
/// Meta combinations, Ctrl + non-letters, function keys…). Modifiers default
/// to the hardware keyboard's state.
KeyChord? chordOf(KeyEvent e, {bool? ctrl, bool? alt, bool? meta, bool? shift}) {
  final hk = HardwareKeyboard.instance;
  ctrl ??= hk.isControlPressed;
  alt ??= hk.isAltPressed;
  meta ??= hk.isMetaPressed;
  shift ??= hk.isShiftPressed;
  if (alt || meta) return null; // browser / OS (and AltGr characters: text only)
  final k = e.logicalKey;
  if (ctrl) {
    final l = k.keyLabel.toLowerCase();
    return RegExp(r'^[a-z]$').hasMatch(l) ? KeyChord.ctrl(l) : null;
  }
  if (_namedKeys.contains(k)) {
    return KeyChord.key(k == LogicalKeyboardKey.numpadEnter ? LogicalKeyboardKey.enter : k, shift: shift);
  }
  if (shift && _digitKeys.contains(k)) return KeyChord.key(k, shift: true);
  final ch = e.character;
  if (ch == null || ch.runes.length != 1) return null;
  final code = ch.runes.first;
  if (code < 0x20 || code == 0x7f) return null;
  // Some platforms report the unshifted letter with Shift held.
  final c = shift && RegExp(r'^[a-z]$').hasMatch(ch) ? ch.toUpperCase() : ch;
  return KeyChord.char(c);
}

/// A key press or repeat (not a release).
bool isKeyPress(KeyEvent e) => e is KeyDownEvent || e is KeyRepeatEvent;

/// A text field has the keyboard (letters are text then, not commands).
bool textInputFocused() =>
    FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>() != null;

/// ↓ / j / Ctrl+N / Ctrl+J → 1, ↑ / k / Ctrl+P / Ctrl+K → -1, else 0.
/// [vim]: also j / k (off where letters are typed).
int listMoveOf(KeyChord? k, {bool vim = true}) {
  if (k == null) return 0;
  if (k == KeyChord.down || k == const KeyChord.ctrl('n') || k == const KeyChord.ctrl('j')) return 1;
  if (k == KeyChord.up || k == const KeyChord.ctrl('p') || k == const KeyChord.ctrl('k')) return -1;
  if (vim && k == const KeyChord.char('j')) return 1;
  if (vim && k == const KeyChord.char('k')) return -1;
  return 0;
}

// ── Key tables (documented in the planner's help) ───────────────────────────

/// A key binding of a screen or dialog: what [keys] do ([label]); [id]
/// names the action in the handler and the help.
@immutable
class KeyBinding {
  final String id;
  final String label;
  final List<KeyChord> keys;
  const KeyBinding(this.id, this.label, this.keys);
}

/// The binding of [table] that [chord] triggers, or null.
KeyBinding? bindingOf(List<KeyBinding> table, KeyChord? chord) {
  if (chord == null) return null;
  for (final b in table) {
    if (b.keys.contains(chord)) return b;
  }
  return null;
}

/// The scroll keys of every long view (help, bandplan, guides…).
const scrollKeyBindings = [
  KeyBinding('down', 'Scroll down', [KeyChord.down, KeyChord.char('j')]),
  KeyBinding('up', 'Scroll up', [KeyChord.up, KeyChord.char('k')]),
  KeyBinding('half_down', 'Half a page down', [KeyChord.ctrl('d'), KeyChord.pageDown]),
  KeyBinding('half_up', 'Half a page up', [KeyChord.ctrl('u'), KeyChord.pageUp]),
  KeyBinding('top', 'Top', [KeyChord.home, KeyChord.char('g')]),
  KeyBinding('bottom', 'Bottom', [KeyChord.end, KeyChord.char('G')]),
];

/// Scrolls [position] for a key of [scrollKeyBindings]; false when [chord]
/// is no scroll key (or [g] is false and the key is g: "g" is taken there).
bool scrollForKey(ScrollPosition? position, KeyChord? chord, {bool g = true}) {
  final b = bindingOf(scrollKeyBindings, chord);
  if (b == null || position == null) return false;
  if (!g && chord == const KeyChord.char('g')) return false;
  final view = position.viewportDimension;
  final line = (view * 0.12).clamp(40.0, 120.0);
  final to = switch (b.id) {
    'down' => position.pixels + line,
    'up' => position.pixels - line,
    'half_down' => position.pixels + view / 2,
    'half_up' => position.pixels - view / 2,
    'top' => position.minScrollExtent,
    _ => position.maxScrollExtent,
  };
  position.jumpTo(to.clamp(position.minScrollExtent, position.maxScrollExtent).toDouble());
  if (b.id == 'bottom') _followEnd(position, 8);
  return true;
}

/// A lazy list only knows its true end once the last rows are built: after
/// the jump, jump again (a few frames at most) until the end stops moving.
void _followEnd(ScrollPosition p, int left) {
  if (left == 0) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!p.hasContentDimensions || p.pixels >= p.maxScrollExtent) return;
    p.jumpTo(p.maxScrollExtent);
    _followEnd(p, left - 1);
  });
  WidgetsBinding.instance.scheduleFrame();
}

/// The vertical scrollable around the focused widget, else the first one
/// found below [within] (a route or a dialog); null when none.
ScrollPosition? scrollableNear(BuildContext? within) {
  final f = FocusManager.instance.primaryFocus?.context;
  if (f != null) {
    final s = Scrollable.maybeOf(f);
    if (s != null && s.position.axis == Axis.vertical && s.position.maxScrollExtent > 0) return s.position;
  }
  if (within == null) return null;
  ScrollPosition? found;
  void visit(Element e) {
    if (found != null) return;
    if (e is StatefulElement && e.state is ScrollableState) {
      final p = (e.state as ScrollableState).position;
      if (p.axis == Axis.vertical && p.hasContentDimensions && p.maxScrollExtent > 0) {
        found = p;
        return;
      }
    }
    e.visitChildElements(visit);
  }

  within.visitChildElements(visit);
  return found;
}

/// Moves the keyboard focus [dir] (1 = down / right, -1 = up / left) to the
/// nearest control in that direction, else to the next / previous one;
/// false when nothing could take it.
bool moveFocus(int dir, {bool horizontal = false}) {
  final f = FocusManager.instance.primaryFocus;
  if (f == null) return false;
  // Nothing focused yet (a scope, or a non-traversable wrapper): first / last.
  if (f is FocusScopeNode || f.skipTraversal || !f.canRequestFocus) {
    return dir > 0 ? f.nextFocus() : f.previousFocus();
  }
  final d = horizontal
      ? (dir > 0 ? TraversalDirection.right : TraversalDirection.left)
      : (dir > 0 ? TraversalDirection.down : TraversalDirection.up);
  if (f.focusInDirection(d)) return true;
  return dir > 0 ? f.nextFocus() : f.previousFocus();
}

/// The generic keys of a dialog, sheet, menu or page that has none of its
/// own: j k / ↓ ↑ and h l / ← → move between controls, the scroll keys
/// (Ctrl+D / Ctrl+U, PgDn / PgUp, Home / End) scroll, q closes ([close]).
/// Enter / Space activate the focused control (Flutter's own keys).
KeyEventResult genericNavKey(KeyChord? k, {required BuildContext? within, required VoidCallback close}) {
  if (k == null) return KeyEventResult.ignored;
  if (k == const KeyChord.char('q')) {
    close();
    return KeyEventResult.handled;
  }
  final v = listMoveOf(k);
  if (v != 0 && !k.ctrl) {
    moveFocus(v);
    return KeyEventResult.handled;
  }
  if (k == KeyChord.left || k == const KeyChord.char('h')) {
    moveFocus(-1, horizontal: true);
    return KeyEventResult.handled;
  }
  if (k == KeyChord.right || k == const KeyChord.char('l')) {
    moveFocus(1, horizontal: true);
    return KeyEventResult.handled;
  }
  const scrollOnly = [
    KeyChord.ctrl('d'),
    KeyChord.ctrl('u'),
    KeyChord.pageDown,
    KeyChord.pageUp,
    KeyChord.home,
    KeyChord.end,
    KeyChord.char('G'),
  ];
  if (scrollOnly.contains(k)) {
    return scrollForKey(scrollableNear(within), k) ? KeyEventResult.handled : KeyEventResult.ignored;
  }
  return KeyEventResult.ignored;
}

/// Documented in the planner's help (handled by [genericNavKey]).
const genericNavKeyBindings = [
  KeyBinding('move', 'Next / previous control', [KeyChord.char('j'), KeyChord.char('k'), KeyChord.down, KeyChord.up]),
  KeyBinding('move_side', 'Control to the left / right', [KeyChord.char('h'), KeyChord.char('l'), KeyChord.left, KeyChord.right]),
  KeyBinding('scroll', 'Scroll half a page / to the end',
      [KeyChord.ctrl('d'), KeyChord.ctrl('u'), KeyChord.pageDown, KeyChord.pageUp, KeyChord.home, KeyChord.end]),
  KeyBinding('activate', 'Activate the focused control', [KeyChord.enter, KeyChord.space]),
  KeyBinding('close', 'Close the dialog / sheet / page (focus returns where it was)', [KeyChord.esc, KeyChord.char('q')]),
];

// ── Hints ────────────────────────────────────────────────────────────────────

/// Rebuilds when the input changes between touch and keyboard / mouse.
class _HighlightModeBuilder extends StatefulWidget {
  final Widget Function(BuildContext context, bool keyboard) builder;
  const _HighlightModeBuilder({required this.builder});

  @override
  State<_HighlightModeBuilder> createState() => _HighlightModeBuilderState();
}

class _HighlightModeBuilderState extends State<_HighlightModeBuilder> {
  bool get _keyboard => FocusManager.instance.highlightMode == FocusHighlightMode.traditional;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addHighlightModeListener(_onMode);
  }

  void _onMode(FocusHighlightMode _) {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    FocusManager.instance.removeHighlightModeListener(_onMode);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _keyboard);
}

/// A small key cap ("d") before a button's label: only while a keyboard /
/// mouse is in use.
class KeyHint extends StatelessWidget {
  final String keyLabel;
  final bool dayMode;
  const KeyHint(this.keyLabel, {super.key, required this.dayMode});

  @override
  Widget build(BuildContext context) => _HighlightModeBuilder(builder: (context, keyboard) {
        if (!keyboard) return const SizedBox.shrink();
        final p = Palette.of(dayMode);
        return Padding(
          padding: const EdgeInsets.only(right: 6),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            decoration: BoxDecoration(border: Border.all(color: p.border), borderRadius: BorderRadius.circular(3)),
            child: Text(keyLabel, style: TextStyle(color: p.textDim, fontSize: 11, fontFamily: 'monospace')),
          ),
        );
      });
}

/// A button label with its key: "[d] Download".
Widget keyLabel(String key, String text, {required bool dayMode, TextStyle? style}) =>
    Row(mainAxisSize: MainAxisSize.min, children: [KeyHint(key, dayMode: dayMode), Text(text, style: style)]);

/// One dim line of key hints ("h l band · j k scroll · q close"): only
/// while a keyboard / mouse is in use.
class KeyHintsBar extends StatelessWidget {
  final String text;
  final bool dayMode;
  const KeyHintsBar(this.text, {super.key, required this.dayMode});

  @override
  Widget build(BuildContext context) => _HighlightModeBuilder(builder: (context, keyboard) {
        if (!keyboard) return const SizedBox.shrink();
        final p = Palette.of(dayMode);
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(text,
              key: const ValueKey('keyHints'),
              style: TextStyle(color: p.textDim, fontSize: 11, fontFamily: 'monospace', height: 1.3)),
        );
      });
}

// ── Dialog letter keys ───────────────────────────────────────────────────────

/// Letter keys of a dialog or sheet ("d" = Download): run while no text field
/// has focus (a key repeat runs nothing). [autofocus]: the dialog has no
/// control of its own with autofocus, so the keys work at once.
class DialogKeys extends StatelessWidget {
  final Map<KeyChord, VoidCallback?> keys;
  final bool autofocus;
  final Widget child;
  const DialogKeys({super.key, required this.keys, required this.child, this.autofocus = false});

  @override
  Widget build(BuildContext context) => Focus(
        autofocus: autofocus,
        skipTraversal: true,
        debugLabel: 'dialog keys',
        onKeyEvent: (_, e) {
          if (!isKeyPress(e) || textInputFocused()) return KeyEventResult.ignored;
          final k = chordOf(e);
          if (k == null || !keys.containsKey(k)) return KeyEventResult.ignored;
          final run = keys[k];
          if (e is KeyDownEvent && run != null) run();
          return KeyEventResult.handled;
        },
        child: child,
      );
}

// ── Focus ring ───────────────────────────────────────────────────────────────

/// Draws a clear ring around the focused control while a keyboard / mouse is
/// in use, above everything (dialogs and sheets included). Skips text fields
/// (their border shows focus), scopes, non-traversable wrappers and anything
/// as big as the page (the map). Event-driven: refreshed on focus changes
/// and scrolls, plus once when a dialog / sheet transition has settled.
class FocusRing extends StatefulWidget {
  final Color color;
  final Widget child;
  const FocusRing({super.key, required this.color, required this.child});

  @override
  State<FocusRing> createState() => _FocusRingState();
}

class _FocusRingState extends State<FocusRing> {
  final _box = GlobalKey();
  Rect? _rect;
  Timer? _settle;
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_changed);
    FocusManager.instance.addHighlightModeListener(_modeChanged);
  }

  @override
  void dispose() {
    _settle?.cancel();
    FocusManager.instance.removeListener(_changed);
    FocusManager.instance.removeHighlightModeListener(_modeChanged);
    super.dispose();
  }

  void _modeChanged(FocusHighlightMode _) => _schedule();

  void _changed() {
    _schedule();
    // Once more after a dialog / sheet has animated in.
    _settle?.cancel();
    _settle = Timer(const Duration(milliseconds: 320), _schedule);
  }

  void _schedule() {
    if (_scheduled || !mounted) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted) return;
      final r = _compute();
      if (r != _rect) setState(() => _rect = r);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Rect? _compute() {
    if (FocusManager.instance.highlightMode != FocusHighlightMode.traditional) return null;
    final f = FocusManager.instance.primaryFocus;
    final ctx = f?.context;
    if (f == null || ctx == null || f is FocusScopeNode || f.skipTraversal) return null;
    if (ctx.findAncestorStateOfType<EditableTextState>() != null) return null;
    final box = _box.currentContext?.findRenderObject() as RenderBox?;
    final ro = ctx.findRenderObject();
    if (box == null || ro is! RenderBox || !ro.attached || !ro.hasSize) return null;
    final topLeft = box.globalToLocal(ro.localToGlobal(Offset.zero));
    final r = topLeft & ro.size;
    final area = box.size.width * box.size.height;
    if (area <= 0 || r.width * r.height > area * 0.5) return null;
    return r.inflate(2);
  }

  @override
  Widget build(BuildContext context) {
    final r = _rect;
    return NotificationListener<ScrollNotification>(
      onNotification: (_) {
        if (_rect != null) _schedule();
        return false;
      },
      child: Stack(key: _box, textDirection: TextDirection.ltr, children: [
        widget.child,
        if (r != null)
          Positioned.fromRect(
            rect: r,
            child: IgnorePointer(
              child: DecoratedBox(
                key: const ValueKey('focus_ring'),
                decoration: BoxDecoration(
                  border: Border.all(color: widget.color, width: 2),
                  borderRadius: BorderRadius.circular(6),
                ),
              ),
            ),
          ),
      ]),
    );
  }
}
