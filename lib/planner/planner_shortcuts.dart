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
/// - Multi-key sequences (vim style): `t` + a program's letter toggles it,
///   `T` + the letter shows only it ([programKeyLetters]).
/// - Screens and dialogs document their own keys here too (doc-only entries
///   from their [KeyBinding] tables), so `?` lists everything and the
///   conflict test sees every key.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show FocusNode, KeyEventResult;

import '../config/tuning.dart';
import '../models/poi_category.dart';
import '../refdata/poi_search.dart' show parseLatLon;
import '../widgets/bandplan_screen.dart' show bandplanKeyBindings;
import '../widgets/keyboard_nav.dart';
import '../widgets/program_guide_screen.dart' show guideKeyBindings, guideListKeyBindings;

export '../widgets/keyboard_nav.dart' show KeyChord, KeyBinding, chordOf;

// ── Program letters ──────────────────────────────────────────────────────────

/// The mnemonic letters after `t` (toggle) and `T` (show only): prefix-free,
/// stable (never derived from the list order). Places share a `u` ("urban")
/// prefix; everything else is one letter.
const programKeyLetters = <PoiCategory, String>{
  PoiCategory.sota: 's',
  PoiCategory.pota: 'p',
  PoiCategory.wwff: 'w',
  PoiCategory.gma: 'g',
  PoiCategory.hema: 'h',
  PoiCategory.iota: 'i',
  PoiCategory.zlota: 'z',
  PoiCategory.llota: 'l', // lakes
  PoiCategory.bota: 'b',
  PoiCategory.tota: 't', // towers
  PoiCategory.wca: 'c', // castles
  PoiCategory.mota: 'm', // mills
  PoiCategory.arlhs: 'a',
  PoiCategory.wlota: 'f', // faro (lighthouse)
  PoiCategory.sbw: 'x', // saXony
  PoiCategory.siota: 'o', // silos
  PoiCategory.gia: 'e', // gErman islands
  PoiCategory.port: 'r', // harbouR
  PoiCategory.playground: 'k', // kids
  PoiCategory.cityLarge: 'um',
  PoiCategory.cityRegional: 'uc',
  PoiCategory.cityLocal: 'ut',
};

/// [c]'s letters as chords after [prefix] (`t` / `T`); empty when it has none.
List<KeyChord> programSequence(String prefix, PoiCategory c) {
  final l = programKeyLetters[c];
  if (l == null) return const [];
  return [KeyChord.char(prefix), for (final ch in l.split('')) KeyChord.char(ch)];
}

/// The programs matching [query] (fuzzy over tag, label, id and letters),
/// best first; all of [cats] in their order for an empty query.
List<PoiCategory> filterPrograms(List<PoiCategory> cats, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return cats;
  final scored = <(PoiCategory, int)>[];
  for (final cat in cats) {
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

// ── Keys of the planner's dialogs (handled there, listed in help) ───────────

/// The `?` help dialog (scrolls like every long view).
const helpKeyBindings = [
  ...scrollKeyBindings,
  KeyBinding('close', 'Close the help', [KeyChord.esc, KeyChord.char('q')]),
];

/// The `:` palette.
const paletteKeyBindings = [
  KeyBinding('move', 'Move the selection (the list follows)',
      [KeyChord.down, KeyChord.up, KeyChord.ctrl('n'), KeyChord.ctrl('p'), KeyChord.ctrl('j'), KeyChord.ctrl('k')]),
  KeyBinding('run', 'Run the selected command', [KeyChord.enter]),
  KeyBinding('close', 'Close the palette', [KeyChord.esc]),
];

/// The `p` program picker (and the phone's Programs sheet). Letters filter
/// at once (no `/`), so the list's own keys use Ctrl (handled in
/// planner_keys_ui.dart; also Home / End first / last, 1–9 toggle).
const pickerKeyBindings = [
  KeyBinding('move', 'Move (type to filter)',
      [KeyChord.down, KeyChord.up, KeyChord.ctrl('n'), KeyChord.ctrl('p'), KeyChord.ctrl('j'), KeyChord.ctrl('k')]),
  KeyBinding('toggle', 'Toggle the selected program', [KeyChord.space]),
  KeyBinding('solo', 'Only the selected program', [KeyChord.ctrl('o')]),
  KeyBinding('all', 'All listed on', [KeyChord.ctrl('a')]),
  KeyBinding('none', 'All listed off', [KeyChord.ctrl('d')]),
  KeyBinding('pin', 'Pin to / unpin from the top bar (digits 1–9 follow the pinned order; Alt+↑ ↓ reorder it)',
      [KeyChord.ctrl('b')]),
  KeyBinding('close', 'Close (Esc: clears the filter first)', [KeyChord.enter, KeyChord.esc]),
];

/// A focused waypoint in the side panel.
const waypointKeyBindings = [
  KeyBinding('move', 'Next / previous waypoint', [KeyChord.char('j'), KeyChord.char('k'), KeyChord.down, KeyChord.up]),
  KeyBinding('fly', 'Centre the map on it', [KeyChord.enter, KeyChord.space]),
  KeyBinding('target', 'Navigation target on / off', [KeyChord.char('f')]),
  KeyBinding('rename', 'Rename', [KeyChord.char('r')]),
  KeyBinding('coords', 'Edit coordinates', [KeyChord.char('e')]),
  KeyBinding('delete', 'Delete (asks first)', [KeyChord.char('x'), KeyChord.key(LogicalKeyboardKey.delete)]),
  KeyBinding('down', 'Move it down / up the list', [KeyChord.char('J'), KeyChord.char('K')]),
  KeyBinding('leave', 'Back to the map', [KeyChord.esc]),
];

// ── Registry ─────────────────────────────────────────────────────────────────

/// Help dialog sections, in this order.
enum ShortcutGroup {
  general('General'),
  map('Map'),
  programs('Programs'),
  search('Search'),
  waypoints('Waypoints'),
  screens('Bandplan and program guides'),
  lists('Help, palette, picker, dialogs');

  final String title;
  const ShortcutGroup(this.title);
}

/// Where a command's keys work.
enum ShortcutScope {
  /// The map and the screens above it (bandplan, program guides).
  anywhere,

  /// The map page only.
  map,

  /// The screens above the map only (bandplan, program guides).
  screen,

  /// Keys a screen / dialog handles itself (listed in help; doc-only
  /// entries). [bandplan], [guides], [guideList] shadow the planner's
  /// screen keys, so they must not reuse them (conflict test).
  palette,
  picker,
  help,
  dialog,
  waypoint,
  bandplan,
  guides,
  guideList,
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

  /// Multi-key bindings ("t s"): every chord in turn.
  final List<List<KeyChord>> sequences;

  /// Help text for keys handled elsewhere (count prefix, picker keys).
  final String? keysNote;

  /// Listed in the `?` help (false: palette / keys only, e.g. the 22 "show
  /// only" commands, documented by one row).
  final bool inHelp;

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
    this.sequences = const [],
    this.keysNote,
    this.inHelp = true,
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
      scope == ShortcutScope.anywhere ||
      (scope == ShortcutScope.map && c == KeyContext.map) ||
      (scope == ShortcutScope.screen && c == KeyContext.screen);

  /// "b" / "← / h" / "2 / t s" / [keysNote].
  String get keysLabel {
    final all = [
      for (final k in keys) k.label,
      for (final s in sequences) s.map((k) => k.label).join(' '),
    ];
    return all.isEmpty ? (keysNote ?? '') : all.join(' / ');
  }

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

  /// A short note (a snack bar): "already on" and the like.
  void showHint(String text);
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

  /// Every layer (program), in the planner's order.
  List<PoiCategory> get layers;

  /// The programs pinned to the top bar, in bar order: digits 1–9 (and
  /// Shift+digit) are the first nine.
  List<PoiCategory> get barLayers;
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

  /// `T` + letter / Shift+digit: shows only [c]; the same again restores the
  /// set from before.
  void soloLayer(PoiCategory c);

  /// `0`: all award programs on, or back to the set from before.
  void toggleAllPrograms();

  /// Add mode (`a`); Enter then places a waypoint at the map centre.
  bool get addMode;
  void toggleAddMode();
  void addAtCentre();

  /// The ⋮ menu (`M`).
  void openMenu();

  /// The waypoint list gets the keyboard (`W`; opens the panel).
  void focusWaypoints();

  void openGpx();
  void saveGpx();
  void importActivationLog();
  void exportActivationLog();
}

const _left = KeyChord.left;
const _right = KeyChord.right;
const _up = KeyChord.up;
const _down = KeyChord.down;

/// Ids of the fixed commands (tooltips and tests look them up).
abstract final class Cmd {
  static const help = 'help',
      palette = 'palette',
      close = 'close',
      closeScreen = 'close_screen',
      night = 'night',
      day = 'day',
      bandplan = 'bandplan',
      guides = 'guides',
      search = 'search',
      next = 'search_next',
      prev = 'search_prev',
      openResult = 'search_open',
      picker = 'programs',
      allPrograms = 'all_programs',
      offline = 'offline',
      tileCache = 'tile_cache',
      waypoints = 'waypoints',
      focusWaypoints = 'focus_waypoints',
      addMode = 'add_mode',
      menu = 'menu',
      openGpx = 'open_gpx',
      saveGpx = 'save_gpx',
      importActivations = 'import_activations',
      exportActivations = 'export_activations',
      licences = 'licences',
      myLocation = 'my_location',
      goToMyLocation = 'go_my_location';

  static String layer(PoiCategory c) => 'layer_${c.id}';
  static String solo(PoiCategory c) => 'solo_${c.id}';
}

/// Doc-only help rows for a screen's / dialog's own key table.
Iterable<PlannerCommand> _documented(
        String prefix, List<KeyBinding> table, ShortcutGroup group, ShortcutScope scope) =>
    table.map((b) => PlannerCommand(
        id: '${prefix}_${b.id}', label: b.label, group: group, scope: scope, keys: b.keys, inPalette: false));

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
  final bar = h.barLayers;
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
        id: Cmd.closeScreen,
        label: 'Close the bandplan / guide (back)',
        group: ShortcutGroup.general,
        scope: ShortcutScope.screen,
        keys: const [KeyChord.char('q')],
        inPalette: false,
        run: (_, c) => h.escape(c)),
    PlannerCommand(
        // Not a toggle (a stray d must not light the screen up at night):
        // d turns night on, Shift+D turns it off; the toolbar button toggles.
        id: Cmd.night,
        label: 'Night mode (pure red) on',
        group: ShortcutGroup.general,
        keys: const [KeyChord.char('d')],
        aliases: const ['night', 'dark', 'red'],
        run: (_, __) => h.dayMode ? h.toggleNight() : h.showHint('Night mode is already on — Shift+D for day')),
    PlannerCommand(
        id: Cmd.day,
        label: 'Day mode (night mode off)',
        group: ShortcutGroup.general,
        keys: const [KeyChord.char('D')],
        aliases: const ['day', 'light'],
        run: (_, __) => h.dayMode ? h.showHint('Day mode is already on') : h.toggleNight()),
    PlannerCommand(
        id: Cmd.menu,
        label: 'Menu (⋮)',
        group: ShortcutGroup.general,
        scope: ShortcutScope.map,
        // m for menu; F10 / the Menu key as in desktop apps.
        keys: const [
          KeyChord.char('m'),
          KeyChord.key(LogicalKeyboardKey.f10),
          KeyChord.key(LogicalKeyboardKey.contextMenu),
        ],
        aliases: const ['menu', 'more'],
        run: (_, __) => h.openMenu()),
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
        id: Cmd.importActivations,
        label: 'Import activations (ADIF / backup)…',
        group: ShortcutGroup.general,
        scope: ShortcutScope.map,
        aliases: const ['import', 'adif'],
        run: (_, __) => h.importActivationLog()),
    PlannerCommand(
        id: Cmd.exportActivations,
        label: 'Export activations…',
        group: ShortcutGroup.general,
        scope: ShortcutScope.map,
        aliases: const ['export', 'backup'],
        run: (_, __) => h.exportActivationLog()),
    PlannerCommand(
        id: Cmd.licences,
        label: 'Licences & data credits',
        group: ShortcutGroup.general,
        aliases: const ['licences', 'licenses', 'credits'],
        run: (_, __) => h.showLicences()),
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
    const PlannerCommand(
        id: 'controls',
        label: 'Reach the buttons, chips and lists (then arrows / h j k l move between them, Esc back to the map)',
        group: ShortcutGroup.map,
        scope: ShortcutScope.map,
        keysNote: 'Tab · Shift+Tab',
        inPalette: false),
    PlannerCommand(
        id: Cmd.goToMyLocation,
        label: 'Go to my location',
        group: ShortcutGroup.map,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('.')], // "here"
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
    // Programs
    PlannerCommand(
        id: Cmd.picker,
        label: 'Choose programs / layers…',
        group: ShortcutGroup.programs,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('p')],
        aliases: const ['programs', 'layers'],
        run: (_, __) => h.openProgramPicker()),
    for (final cat in layers)
      if (bar.indexOf(cat) case final i)
      PlannerCommand(
          id: Cmd.layer(cat),
          label: 'Toggle ${cat.label} (${cat.tag})',
          group: ShortcutGroup.programs,
          scope: ShortcutScope.map,
          keys: i >= 0 && i < 9 ? [KeyChord.char('${i + 1}')] : const [],
          sequences: [if (programSequence('t', cat) case final s when s.isNotEmpty) s],
          aliases: [cat.id, cat.tag.toLowerCase()],
          run: (_, __) => h.setLayer(cat, !h.isLayerOn(cat))),
    const PlannerCommand(
        id: 'solo_keys',
        label: 'Show only that program (the same again: back to the set from before)',
        group: ShortcutGroup.programs,
        scope: ShortcutScope.map,
        keysNote: 'Shift+1–9 · T + letter',
        inPalette: false),
    for (final cat in layers)
      if (bar.indexOf(cat) case final i)
      PlannerCommand(
          id: Cmd.solo(cat),
          label: 'Show only ${cat.tag} (again: back)',
          group: ShortcutGroup.programs,
          scope: ShortcutScope.map,
          keys: i >= 0 && i < 9 ? [KeyChord.shiftDigit(i + 1)] : const [],
          sequences: [if (programSequence('T', cat) case final s when s.isNotEmpty) s],
          aliases: ['only ${cat.id}', 'only ${cat.tag.toLowerCase()}', 'solo ${cat.tag.toLowerCase()}'],
          inHelp: false,
          run: (_, __) => h.soloLayer(cat)),
    PlannerCommand(
        id: Cmd.allPrograms,
        label: 'All award programs on / back to your set',
        group: ShortcutGroup.programs,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('0')],
        aliases: const ['all', 'allprograms'],
        run: (_, __) => h.toggleAllPrograms()),
    ..._documented('picker', pickerKeyBindings, ShortcutGroup.programs, ShortcutScope.picker),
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
        label: 'Next result (centre it); ↓ / ↑ in the search box too',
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
        label: 'Open the result\'s details (in Add mode: place a waypoint at the map centre)',
        group: ShortcutGroup.search,
        scope: ShortcutScope.map,
        keys: const [KeyChord.enter],
        inPalette: false,
        available: () => h.addMode || h.hasSearchSelection,
        run: (_, __) => h.addMode ? h.addAtCentre() : h.openSearchSelection()),
    // Waypoints
    PlannerCommand(
        id: Cmd.waypoints,
        label: 'Show / hide the waypoint panel',
        group: ShortcutGroup.waypoints,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('w')],
        aliases: const ['waypoints', 'panel'],
        run: (_, __) => h.toggleWaypoints()),
    PlannerCommand(
        id: Cmd.focusWaypoints,
        label: 'Go to the waypoint list',
        group: ShortcutGroup.waypoints,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('W')],
        aliases: const ['list'],
        run: (_, __) => h.focusWaypoints()),
    PlannerCommand(
        id: Cmd.addMode,
        label: 'Add mode on / off (Enter places a waypoint at the map centre)',
        group: ShortcutGroup.waypoints,
        scope: ShortcutScope.map,
        keys: const [KeyChord.char('a')],
        aliases: const ['add', 'addwaypoint'],
        run: (_, __) => h.toggleAddMode()),
    PlannerCommand(
        id: Cmd.openGpx,
        label: 'Open GPX (adds its waypoints)…',
        group: ShortcutGroup.waypoints,
        scope: ShortcutScope.map,
        aliases: const ['gpx', 'open', 'e', 'edit'],
        run: (_, __) => h.openGpx()),
    PlannerCommand(
        id: Cmd.saveGpx,
        label: 'Save GPX (download)',
        group: ShortcutGroup.waypoints,
        scope: ShortcutScope.map,
        aliases: const ['w', 'write', 'save'],
        run: (_, __) => h.saveGpx()),
    ..._documented('waypoint', waypointKeyBindings, ShortcutGroup.waypoints, ShortcutScope.waypoint),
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
    ..._documented('bandplan', bandplanKeyBindings, ShortcutGroup.screens, ShortcutScope.bandplan),
    ..._documented('guidelist', guideListKeyBindings, ShortcutGroup.screens, ShortcutScope.guideList),
    ..._documented('guide', guideKeyBindings, ShortcutGroup.screens, ShortcutScope.guides),
    // Help, palette, dialogs
    ..._documented('helpkeys', helpKeyBindings, ShortcutGroup.lists, ShortcutScope.help),
    ..._documented('palettekeys', paletteKeyBindings, ShortcutGroup.lists, ShortcutScope.palette),
    ..._documented('dialog', genericNavKeyBindings, ShortcutGroup.lists, ShortcutScope.dialog),
  ];
}

// ── Dispatcher ───────────────────────────────────────────────────────────────

/// Turns keys into commands: the count prefix ("3j"), digit layer toggles,
/// multi-key sequences ("t s"), key repeat. One one-shot timer for a pending
/// count or sequence (no periodic timer).
class PlannerKeyDispatcher {
  PlannerKeyDispatcher(
      {required this.commands,
      this.countTimeout = const Duration(milliseconds: PlannerTuning.keyCountTimeoutMs),
      this.digitDelay = const Duration(milliseconds: PlannerTuning.keyDigitToggleDelayMs)});

  /// Replaced when the bar programs change (the digits follow them).
  List<PlannerCommand> commands;
  final Duration countTimeout, digitDelay;

  /// The pending count ("3", "12") or sequence ("t", "tu") for the corner
  /// hint; null when none.
  final ValueNotifier<String?> pending = ValueNotifier(null);

  String _count = '';
  List<KeyChord> _seq = const [];
  Timer? _timer;

  static bool _startsWith(List<KeyChord> s, List<KeyChord> prefix) {
    if (prefix.length > s.length) return false;
    for (var i = 0; i < prefix.length; i++) {
      if (s[i] != prefix[i]) return false;
    }
    return true;
  }

  /// The command whose sequence is exactly [s] in [context].
  PlannerCommand? lookupSequence(List<KeyChord> s, KeyContext context) {
    for (final c in commands) {
      if (c.run == null || !c.worksIn(context)) continue;
      for (final q in c.sequences) {
        if (q.length == s.length && _startsWith(q, s)) return c;
      }
    }
    return null;
  }

  /// [s] starts a longer sequence in [context].
  bool isSequencePrefix(List<KeyChord> s, KeyContext context) => commands.any((c) =>
      c.run != null && c.worksIn(context) && c.sequences.any((q) => q.length > s.length && _startsWith(q, s)));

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
    if (_seq.isNotEmpty) {
      if (repeat) return KeyEventResult.handled;
      final s = [..._seq, chord];
      _clear();
      if (chord == KeyChord.esc) return KeyEventResult.handled;
      final cmd = lookupSequence(s, context);
      if (cmd != null) {
        if (cmd.isAvailable) cmd.run!(1, context);
      } else if (isSequencePrefix(s, context)) {
        _seq = s;
        _armSequence();
      }
      return KeyEventResult.handled; // an unknown sequence is dropped (as in vim)
    }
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
    if (cmd == null && !repeat && isSequencePrefix([chord], context)) {
      if (_count.isNotEmpty) _flush(); // "2" then "t": layer 2, then the sequence
      _seq = [chord];
      _armSequence();
      return KeyEventResult.handled;
    }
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

  void _armSequence() {
    _timer?.cancel();
    pending.value = _seq.map((k) => k.char ?? k.label).join();
    _timer = Timer(countTimeout, _clear);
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
    _seq = const [];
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

  /// The map's keyboard focus: while another control of the map page has
  /// the keyboard (Tab), arrows / h j k l move between controls instead.
  FocusNode? mapFocus;
}
