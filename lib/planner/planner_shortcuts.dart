/// The web planner's keyboard (S30): ONE registry of commands — id, label,
/// keys, help group, where it works, when it is available and what it does.
/// The help dialog (`?`), the command palette (`:` / Ctrl+K), the toolbar
/// tooltips and the key dispatcher are all generated from it
/// ([plannerCommands]).
///
/// - Keys work only when no text field has focus (planner_app.dart decides);
///   dialogs, sheets and menus handle their own keys (Esc closes them).
/// - Vim style next to the obvious keys: h j k l next to the arrows, a count
///   prefix ("3j", "2+"), `:` commands with vim aliases (`:q`, `:sota`).
/// - Browser / OS combinations are never bound (Ctrl+L / T / W / R, F5,
///   anything with Alt or Meta); Ctrl+K only while the planner has focus.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show KeyEventResult;

import '../config/tuning.dart';
import '../models/poi_category.dart';
import '../refdata/poi_search.dart' show parseLatLon;

// ── Keys ─────────────────────────────────────────────────────────────────────

/// One key (with modifiers) as the planner matches it.
///
/// Printable keys match by the character typed ([char]: "h", "H" = Shift+h,
/// "?", "+"), so they work on any keyboard layout; the others by key
/// ([key]: Esc, Enter, arrows, optionally with Shift). [ctrl]: Ctrl + a letter.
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

  /// A digit 1–9 / 0 typed (count prefix or layer toggle).
  bool get isDigit => !ctrl && char != null && RegExp(r'^[0-9]$').hasMatch(char!);

  /// As shown in help, the palette and tooltips: "h", "Shift+H", "?",
  /// "Ctrl+K", "Esc", "←", "Shift+←".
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
};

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
  final ch = e.character;
  if (ch == null || ch.runes.length != 1) return null;
  final code = ch.runes.first;
  if (code < 0x20 || code == 0x7f) return null;
  // Some platforms report the unshifted letter with Shift held.
  final c = shift && RegExp(r'^[a-z]$').hasMatch(ch) ? ch.toUpperCase() : ch;
  return KeyChord.char(c);
}

// ── Registry ─────────────────────────────────────────────────────────────────

/// Help dialog sections, in this order.
enum ShortcutGroup {
  general('General'),
  map('Map'),
  screens('Screens'),
  programs('Programs'),
  search('Search');

  final String title;
  const ShortcutGroup(this.title);
}

/// Where a command's keys work.
enum ShortcutScope {
  /// The map and the screens above it (bandplan, program guides).
  anywhere,

  /// The map page only.
  map,

  /// Inside the command palette / the program picker (listed in help; the
  /// dialogs handle these keys themselves).
  palette,
  picker,
}

/// What is in front when a key arrives (planner_app.dart decides).
enum KeyContext { map, screen }

typedef CommandRun = void Function(int count, KeyContext context);

/// One action of the planner.
class PlannerCommand {
  /// Stable id (palette "recent" list, tests).
  final String id;
  final String label;
  final ShortcutGroup group;
  final ShortcutScope scope;
  final List<KeyChord> keys;

  /// Help text for keys handled elsewhere (count prefix, picker keys).
  final String? keysNote;

  /// Extra palette words (vim ex-style: "q", "sota", "night").
  final List<String> aliases;

  /// Takes a count prefix ("3j"); [repeatable]: runs again on key repeat.
  final bool countable, repeatable;

  /// Listed in the palette.
  final bool inPalette;

  /// Null: always available.
  final bool Function()? available;

  /// Null: documentation only (help rows for keys handled by a dialog).
  final CommandRun? run;

  const PlannerCommand({
    required this.id,
    required this.label,
    required this.group,
    this.scope = ShortcutScope.anywhere,
    this.keys = const [],
    this.keysNote,
    this.aliases = const [],
    this.countable = false,
    this.repeatable = false,
    this.inPalette = true,
    this.available,
    this.run,
  });

  bool get isAvailable => run != null && (available?.call() ?? true);

  /// Works in [c] (map: map + anywhere commands; screens: anywhere ones).
  bool worksIn(KeyContext c) =>
      scope == ShortcutScope.anywhere || (scope == ShortcutScope.map && c == KeyContext.map);

  /// "b" / "← / h" / [keysNote].
  String get keysLabel => keys.isEmpty ? (keysNote ?? '') : keys.map((k) => k.label).join(' / ');

  /// A tooltip / menu text with the first key: "Bandplan (b)".
  String tip([String? text]) => keys.isEmpty ? (text ?? label) : '${text ?? label} (${keys.first.label})';
}

/// What the commands act on (the planner screen; tests use a fake).
abstract interface class PlannerCommandHost {
  void showHelp();
  void openPalette(KeyContext from);

  /// Esc / `:q`: closes the screen (via the router) or, on the map, cancels
  /// add mode / clears the search / the selection.
  void escape(KeyContext from);

  bool get dayMode;
  void toggleNight();
  void toggleBandplan();
  void toggleGuides();

  /// Pans by [fx] / [fy] of the map's width / height, [count] times.
  void pan(double fx, double fy, int count);
  void zoomBy(double delta);
  void goTo(double lat, double lon);
  void zoomTo(double zoom);

  void focusSearch();
  bool get hasSearchResults;
  void searchStep(int delta);
  bool get hasSearchSelection;
  void openSearchSelection();

  /// The layers in the order the chips show them.
  List<PoiCategory> get layers;
  bool isLayerOn(PoiCategory c);
  void setLayer(PoiCategory c, bool on);
  void openProgramPicker();

  bool get canOffline;
  void openOffline();
  bool get canTileCache;
  void openTileCache();
  void toggleWaypoints();
  void showLicences();

  /// "Use my location" (browser geolocation, optional): [canLocate] — the
  /// browser offers it (secure page); [toggleMyLocation] turns it on / off (a
  /// user action: the browser may prompt); [goToMyLocation] centres the map.
  bool get canLocate;
  void toggleMyLocation();
  void goToMyLocation();
}

const _left = KeyChord.key(LogicalKeyboardKey.arrowLeft);
const _right = KeyChord.key(LogicalKeyboardKey.arrowRight);
const _up = KeyChord.key(LogicalKeyboardKey.arrowUp);
const _down = KeyChord.key(LogicalKeyboardKey.arrowDown);

/// Ids of the fixed commands (tooltips and tests look them up).
abstract final class Cmd {
  static const help = 'help',
      palette = 'palette',
      close = 'close',
      night = 'night',
      bandplan = 'bandplan',
      guides = 'guides',
      search = 'search',
      next = 'search_next',
      prev = 'search_prev',
      openResult = 'search_open',
      picker = 'programs',
      offline = 'offline',
      tileCache = 'tile_cache',
      waypoints = 'waypoints',
      licences = 'licences',
      myLocation = 'my_location',
      goToMyLocation = 'go_my_location';

  static String layer(PoiCategory c) => 'layer_${c.id}';
}

/// Every command of the planner, in help order within each group.
List<PlannerCommand> plannerCommands(PlannerCommandHost h) {
  PlannerCommand pan(String id, String label, double fx, double fy, List<KeyChord> keys) => PlannerCommand(
      id: id,
      label: label,
      group: ShortcutGroup.map,
      scope: ShortcutScope.map,
      keys: keys,
      countable: true,
      repeatable: true,
      inPalette: false,
      run: (n, _) => h.pan(fx, fy, n));
  const s = PlannerTuning.keyPanFraction, b = PlannerTuning.keyPanBigFraction;
  final layers = h.layers;
  return [
    // General
    PlannerCommand(
        id: Cmd.help,
        label: 'Keyboard shortcuts',
        group: ShortcutGroup.general,
        keys: const [KeyChord.char('?')],
        aliases: const ['help', 'keys', 'shortcuts'],
        run: (_, __) => h.showHelp()),
    PlannerCommand(
        id: Cmd.palette,
        label: 'Command palette',
        group: ShortcutGroup.general,
        keys: const [KeyChord.char(':'), KeyChord.ctrl('k')],
        inPalette: false,
        run: (_, c) => h.openPalette(c)),
    PlannerCommand(
        id: Cmd.close,
        label: 'Close / back (on the map: clear the search)',
        group: ShortcutGroup.general,
        keys: const [KeyChord.esc],
        aliases: const ['q', 'quit', 'close', 'back'],
        run: (_, c) => h.escape(c)),
    PlannerCommand(
        id: Cmd.night,
        label: 'Day / night mode',
        group: ShortcutGroup.general,
        keys: const [KeyChord.char('d')],
        aliases: const ['night', 'day', 'dark', 'red'],
        run: (_, __) => h.toggleNight()),
    PlannerCommand(
        id: Cmd.offline,
        label: 'Make available offline…',
        group: ShortcutGroup.general,
        aliases: const ['offline'],
        available: () => h.canOffline,
        run: (_, __) => h.openOffline()),
    PlannerCommand(
        id: Cmd.tileCache,
        label: 'Map tile cache…',
        group: ShortcutGroup.general,
        aliases: const ['cache', 'tiles'],
        available: () => h.canTileCache,
        run: (_, __) => h.openTileCache()),
    PlannerCommand(
        id: Cmd.licences,
        label: 'Licences & data credits',
        group: ShortcutGroup.general,
        aliases: const ['licences', 'licenses', 'credits'],
        run: (_, __) => h.showLicences()),
    const PlannerCommand(
        id: 'palette_keys',
        label: 'In the palette: move, run, close',
        group: ShortcutGroup.general,
        scope: ShortcutScope.palette,
        keysNote: '↑ ↓ / Ctrl+N Ctrl+P / Ctrl+J Ctrl+K · Enter · Esc',
        inPalette: false),
    // Map
    pan('pan_left', 'Pan left', -s, 0, const [_left, KeyChord.char('h')]),
    pan('pan_down', 'Pan down', 0, s, const [_down, KeyChord.char('j')]),
    pan('pan_up', 'Pan up', 0, -s, const [_up, KeyChord.char('k')]),
    pan('pan_right', 'Pan right', s, 0, const [_right, KeyChord.char('l')]),
    pan('pan_left_big', 'Pan left (big step)', -b, 0,
        const [KeyChord.key(LogicalKeyboardKey.arrowLeft, shift: true), KeyChord.char('H')]),
    pan('pan_down_big', 'Pan down (big step)', 0, b,
        const [KeyChord.key(LogicalKeyboardKey.arrowDown, shift: true), KeyChord.char('J')]),
    pan('pan_up_big', 'Pan up (big step)', 0, -b,
        const [KeyChord.key(LogicalKeyboardKey.arrowUp, shift: true), KeyChord.char('K')]),
    pan('pan_right_big', 'Pan right (big step)', b, 0,
        const [KeyChord.key(LogicalKeyboardKey.arrowRight, shift: true), KeyChord.char('L')]),
    PlannerCommand(
        id: 'zoom_in',
        label: 'Zoom in',
        group: ShortcutGroup.map,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('+'), KeyChord.char('='), KeyChord.char('i')],
        aliases: const ['zoomin'],
        countable: true,
        repeatable: true,
        run: (n, _) => h.zoomBy(n.toDouble())),
    PlannerCommand(
        id: 'zoom_out',
        label: 'Zoom out',
        group: ShortcutGroup.map,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('-'), KeyChord.char('o')],
        aliases: const ['zoomout'],
        countable: true,
        repeatable: true,
        run: (n, _) => h.zoomBy(-n.toDouble())),
    const PlannerCommand(
        id: 'count',
        label: 'Repeat a move or zoom (e.g. 3j, 2+)',
        group: ShortcutGroup.map,
        scope: ShortcutScope.map,
        keysNote: 'count + key',
        inPalette: false),
    PlannerCommand(
        id: Cmd.waypoints,
        label: 'Show / hide the waypoint panel',
        group: ShortcutGroup.map,
        scope: ShortcutScope.map,
        aliases: const ['waypoints', 'panel'],
        run: (_, __) => h.toggleWaypoints()),
    PlannerCommand(
        id: Cmd.goToMyLocation,
        label: 'Go to my location',
        group: ShortcutGroup.map,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('m')],
        aliases: const ['me', 'here', 'gps', 'myloc'],
        available: () => h.canLocate,
        run: (_, __) => h.goToMyLocation()),
    PlannerCommand(
        id: Cmd.myLocation,
        label: 'Use my location (on / off)',
        group: ShortcutGroup.map,
        scope: ShortcutScope.map,
        aliases: const ['location', 'gps', 'geolocation'],
        available: () => h.canLocate,
        run: (_, __) => h.toggleMyLocation()),
    // Screens
    PlannerCommand(
        id: Cmd.bandplan,
        label: 'Bandplan',
        group: ShortcutGroup.screens,
        keys: const [KeyChord.char('b')],
        aliases: const ['bandplan', 'bp', 'bands'],
        run: (_, __) => h.toggleBandplan()),
    PlannerCommand(
        id: Cmd.guides,
        label: 'Program guides',
        group: ShortcutGroup.screens,
        keys: const [KeyChord.char('g')],
        aliases: const ['guides', 'guide', 'rules'],
        run: (_, __) => h.toggleGuides()),
    // Programs
    PlannerCommand(
        id: Cmd.picker,
        label: 'Choose programs / layers…',
        group: ShortcutGroup.programs,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('p')],
        aliases: const ['programs', 'layers'],
        run: (_, __) => h.openProgramPicker()),
    for (final (i, cat) in layers.indexed)
      PlannerCommand(
          id: Cmd.layer(cat),
          label: 'Toggle ${cat.label} (${cat.tag})',
          group: ShortcutGroup.programs,
          scope: ShortcutScope.map,
          keys: i < 9 ? [KeyChord.char('${i + 1}')] : const [],
          aliases: [cat.id, cat.tag.toLowerCase()],
          run: (_, __) => h.setLayer(cat, !h.isLayerOn(cat))),
    const PlannerCommand(
        id: 'picker_keys',
        label: 'In the picker: toggle (stay) · toggle and close · all on · all off · move',
        group: ShortcutGroup.programs,
        scope: ShortcutScope.picker,
        keysNote: 'Space · Enter · a · x · j k / ↑ ↓',
        inPalette: false),
    // Search
    PlannerCommand(
        id: Cmd.search,
        label: 'Search (reference, name, lat lon, locator)',
        group: ShortcutGroup.search,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('/')],
        aliases: const ['search', 'find'],
        run: (_, __) => h.focusSearch()),
    PlannerCommand(
        id: Cmd.next,
        label: 'Next result (centre it)',
        group: ShortcutGroup.search,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('n')],
        countable: true,
        inPalette: false,
        available: () => h.hasSearchResults,
        run: (n, _) => h.searchStep(n)),
    PlannerCommand(
        id: Cmd.prev,
        label: 'Previous result',
        group: ShortcutGroup.search,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('N')],
        countable: true,
        inPalette: false,
        available: () => h.hasSearchResults,
        run: (n, _) => h.searchStep(-n)),
    PlannerCommand(
        id: Cmd.openResult,
        label: 'Open the result\'s details',
        group: ShortcutGroup.search,
        scope: ShortcutScope.map,
        keys: const [KeyChord.enter],
        inPalette: false,
        available: () => h.hasSearchSelection,
        run: (_, __) => h.openSearchSelection()),
  ];
}

// ── Dispatcher ───────────────────────────────────────────────────────────────

/// Turns keys into commands: the count prefix ("3j"), digit layer toggles,
/// key repeat. One one-shot timer for a pending count (no periodic timer).
class PlannerKeyDispatcher {
  PlannerKeyDispatcher(
      {required this.commands,
      this.countTimeout = const Duration(milliseconds: PlannerTuning.keyCountTimeoutMs),
      this.digitDelay = const Duration(milliseconds: PlannerTuning.keyDigitToggleDelayMs)});

  final List<PlannerCommand> commands;
  final Duration countTimeout, digitDelay;

  /// The pending count ("3", "12") for the corner hint; null when none.
  final ValueNotifier<String?> pending = ValueNotifier(null);

  String _count = '';
  Timer? _timer;

  /// The command [chord] runs in [context] (available or not).
  PlannerCommand? lookup(KeyChord chord, KeyContext context) {
    for (final c in commands) {
      if (c.run != null && c.worksIn(context) && c.keys.contains(chord)) return c;
    }
    return null;
  }

  /// A key event in [context]; [repeat]: a key-repeat event.
  KeyEventResult handle(KeyChord? chord, KeyContext context, {bool repeat = false}) {
    if (chord == null) return KeyEventResult.ignored;
    if (context == KeyContext.map && chord.isDigit && (chord.char != '0' || _count.isNotEmpty)) {
      if (repeat) return KeyEventResult.handled;
      if (_count.length < 2) _count += chord.char!;
      _arm();
      return KeyEventResult.handled;
    }
    if (chord == KeyChord.esc && _count.isNotEmpty) {
      _clear();
      return KeyEventResult.handled;
    }
    final cmd = lookup(chord, context);
    if (cmd == null || !cmd.isAvailable) return KeyEventResult.ignored;
    if (repeat && !cmd.repeatable) return KeyEventResult.handled; // held "d" does not flicker
    var n = 1;
    if (_count.isNotEmpty) {
      if (cmd.countable) {
        n = int.parse(_count).clamp(1, PlannerTuning.keyMaxCount);
        _clear();
      } else {
        _flush(); // "2" then "d": layer 2, then night
      }
    }
    cmd.run!(n, context);
    return KeyEventResult.handled;
  }

  /// Runs [cmd] (from the palette).
  void run(PlannerCommand cmd, KeyContext context, {int count = 1}) {
    _clear();
    if (cmd.isAvailable) cmd.run!(count, context);
  }

  void _arm() {
    _timer?.cancel();
    pending.value = _count;
    _timer = Timer(_count.length == 1 ? digitDelay : countTimeout, _flush);
  }

  /// A lone digit toggles its layer; a longer count is dropped.
  void _flush() {
    final c = _count;
    _clear();
    if (c.length != 1) return;
    final cmd = lookup(KeyChord.char(c), KeyContext.map);
    if (cmd != null && cmd.isAvailable) cmd.run!(1, KeyContext.map);
  }

  void _clear() {
    _timer?.cancel();
    _timer = null;
    _count = '';
    pending.value = null;
  }

  void dispose() {
    _timer?.cancel();
    pending.dispose();
  }
}

// ── Palette ──────────────────────────────────────────────────────────────────

/// One palette row: a command, or a parsed "go to" / "zoom".
class PaletteEntry {
  final String label;
  final String keysLabel;

  /// The command (null for parsed entries).
  final PlannerCommand? command;
  final void Function()? action;
  const PaletteEntry({required this.label, this.keysLabel = '', this.command, this.action});

  String? get id => command?.id;
}

/// Subsequence match of [query] in [text] (both lower case, spaces in the
/// query ignored); higher is better, null when no match. Word starts and runs
/// of consecutive letters score more; a prefix most.
int? fuzzyScore(String query, String text) {
  final q = query.replaceAll(' ', '');
  if (q.isEmpty) return 0;
  var score = 0, ti = 0, prev = -2;
  for (var qi = 0; qi < q.length; qi++) {
    final ch = q[qi];
    var found = -1;
    while (ti < text.length) {
      if (text[ti] == ch) {
        found = ti;
        ti++;
        break;
      }
      ti++;
    }
    if (found < 0) return null;
    score += 1;
    if (found == 0 || !RegExp(r'[a-z0-9]').hasMatch(text[found - 1])) score += 5;
    if (found == prev + 1) score += 3;
    prev = found;
  }
  if (text.startsWith(q)) score += 10;
  if (text == q) score += 50;
  return score;
}

final _goto = RegExp(r'^(?:go\s*to|goto|go|g)\s+(.+)$');
final _zoom = RegExp(r'^z(?:oom)?\s*(\d{1,2}(?:\.\d+)?)$');

/// The palette rows for [query] in [context]: parsed "go to" / "zoom" first,
/// then the commands — exact alias ("q", "sota") first, then recently used
/// ([recent], most recent first), then by match quality, then registry order.
List<PaletteEntry> paletteEntries(String query, List<PlannerCommand> commands,
    {required PlannerCommandHost host, required KeyContext context, List<String> recent = const []}) {
  var q = query.trim().toLowerCase();
  if (q.startsWith(':')) q = q.substring(1).trim();
  final out = <PaletteEntry>[];
  if (context == KeyContext.map && q.isNotEmpty) {
    final g = _goto.firstMatch(q);
    final ll = parseLatLon(g?.group(1) ?? q);
    if (ll != null) {
      out.add(PaletteEntry(
          label: 'Go to ${ll.lat.toStringAsFixed(5)}, ${ll.lon.toStringAsFixed(5)}',
          action: () => host.goTo(ll.lat, ll.lon)));
    }
    final z = _zoom.firstMatch(q);
    if (z != null) {
      final v = double.parse(z.group(1)!).clamp(MapTuning.minZoom, MapTuning.maxZoom).toDouble();
      out.add(PaletteEntry(label: 'Zoom to ${_num(v)}', action: () => host.zoomTo(v)));
    }
  }
  final cands = [
    for (final c in commands)
      if (c.inPalette && c.worksIn(context) && c.isAvailable) c,
  ];
  int rank(PlannerCommand c) {
    final i = recent.indexOf(c.id);
    return i < 0 ? 1 << 20 : i;
  }

  final List<PlannerCommand> sorted;
  if (q.isEmpty) {
    sorted = [...cands]..sort((a, b) {
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : cands.indexOf(a).compareTo(cands.indexOf(b));
      });
  } else {
    final scored = <(PlannerCommand, int, bool)>[];
    for (final c in cands) {
      final exact = c.aliases.contains(q) || c.id == q;
      int? best;
      for (final t in [c.label.toLowerCase(), c.id, ...c.aliases]) {
        final s = fuzzyScore(q, t);
        if (s != null && (best == null || s > best)) best = s;
      }
      if (best != null || exact) scored.add((c, best ?? 0, exact));
    }
    scored.sort((a, b) {
      if (a.$3 != b.$3) return a.$3 ? -1 : 1;
      final r = rank(a.$1).compareTo(rank(b.$1));
      if (r != 0) return r;
      final s = b.$2.compareTo(a.$2);
      return s != 0 ? s : cands.indexOf(a.$1).compareTo(cands.indexOf(b.$1));
    });
    sorted = [for (final s in scored) s.$1];
  }
  for (final c in sorted) {
    out.add(PaletteEntry(label: c.label, keysLabel: c.keysLabel, command: c));
  }
  return out;
}

String _num(double v) => v == v.roundToDouble() ? v.toInt().toString() : v.toString();

/// Recently used palette commands (most recent first), persisted by the
/// given read / write (GetStorage in the planner).
class PaletteRecents {
  PaletteRecents({required List<String>? Function() read, required void Function(List<String>) write})
      : _write = write,
        _ids = [...?read()];
  final void Function(List<String>) _write;
  final List<String> _ids;

  List<String> get ids => List.unmodifiable(_ids);

  void use(String id) {
    _ids
      ..remove(id)
      ..insert(0, id);
    if (_ids.length > PlannerTuning.paletteRecentMax) _ids.removeRange(PlannerTuning.paletteRecentMax, _ids.length);
    _write(List.of(_ids));
  }
}

/// Where the app shell's key handler (planner_app.dart) finds the map
/// screen's dispatcher (set while the screen is alive).
class PlannerKeys {
  PlannerKeyDispatcher? dispatcher;
}
