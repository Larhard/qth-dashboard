import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show KeyEventResult;
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_shortcuts.dart';

/// Records what the commands ask for.
class FakeHost implements PlannerCommandHost {
  final calls = <String>[];
  final on = <PoiCategory>{};
  bool results = false, selection = false, offline = true, tileCache = false;

  FakeHost({List<PoiCategory>? layers})
      : layers = layers ??
            [
              PoiCategory.cityLarge,
              PoiCategory.sota,
              PoiCategory.pota,
              PoiCategory.wwff,
              PoiCategory.gma,
            ];

  @override
  final List<PoiCategory> layers;

  /// Null: the bar is every layer (the default).
  List<PoiCategory>? bar;
  @override
  List<PoiCategory> get barLayers => bar ?? layers;

  @override
  bool dayMode = true;
  @override
  void showHelp() => calls.add('help');
  @override
  void openPalette(KeyContext from) => calls.add('palette ${from.name}');
  @override
  void escape(KeyContext from) => calls.add('esc ${from.name}');
  @override
  void toggleNight() {
    calls.add('night');
    dayMode = !dayMode;
  }

  @override
  void showHint(String text) => calls.add('hint');
  @override
  void toggleBandplan() => calls.add('bandplan');
  @override
  void toggleGuides() => calls.add('guides');
  @override
  void pan(double fx, double fy, int count) => calls.add('pan $fx $fy x$count');
  @override
  void zoomBy(double delta) => calls.add('zoom $delta');
  @override
  void goTo(double lat, double lon) => calls.add('goto $lat $lon');
  @override
  void zoomTo(double zoom) => calls.add('zoomTo $zoom');
  @override
  void focusSearch() => calls.add('search');
  @override
  bool get hasSearchResults => results;
  @override
  void searchStep(int delta) => calls.add('step $delta');
  @override
  bool get hasSearchSelection => selection;
  @override
  void openSearchSelection() => calls.add('open');
  @override
  bool isLayerOn(PoiCategory c) => on.contains(c);
  @override
  void setLayer(PoiCategory c, bool v) {
    v ? on.add(c) : on.remove(c);
    calls.add('layer ${c.id} $v');
  }

  @override
  void openProgramPicker() => calls.add('picker');
  @override
  bool get canOffline => offline;
  @override
  void openOffline() => calls.add('offline');
  @override
  bool get canTileCache => tileCache;
  @override
  void openTileCache() => calls.add('tiles');
  @override
  void toggleWaypoints() => calls.add('waypoints');
  @override
  void showLicences() => calls.add('licences');
  bool locate = true;
  @override
  bool get canLocate => locate;
  @override
  void toggleMyLocation() => calls.add('my_location');
  @override
  void goToMyLocation() => calls.add('go_my_location');
  @override
  void soloLayer(PoiCategory c) => calls.add('solo ${c.id}');
  @override
  void toggleAllPrograms() => calls.add('all');
  bool adding = false;
  @override
  bool get addMode => adding;
  @override
  void toggleAddMode() => calls.add('add_mode');
  @override
  void addAtCentre() => calls.add('add_here');
  @override
  void openMenu() => calls.add('menu');
  @override
  void focusWaypoints() => calls.add('focus_waypoints');
  @override
  void openGpx() => calls.add('open_gpx');
  @override
  void saveGpx() => calls.add('save_gpx');
  @override
  void importActivationLog() => calls.add('import');
  @override
  void exportActivationLog() => calls.add('export');
}

KeyChord c(String ch) => KeyChord.char(ch);

void main() {
  late FakeHost host;
  late List<PlannerCommand> cmds;
  late PlannerKeyDispatcher d;

  setUp(() {
    host = FakeHost();
    cmds = plannerCommands(host);
    d = PlannerKeyDispatcher(commands: cmds);
  });
  tearDown(() => d.dispose());

  group('registry', () {
    test('no key is bound twice where it works (map = map + anywhere; screens = anywhere)', () {
      for (final where in KeyContext.values) {
        final seen = <KeyChord, String>{};
        for (final cmd in cmds) {
          if (cmd.run == null || !cmd.worksIn(where)) continue;
          for (final k in cmd.keys) {
            expect(seen[k], isNull, reason: '$k bound to ${seen[k]} and ${cmd.id} in ${where.name}');
            seen[k] = cmd.id;
          }
        }
      }
    });

    test('every key table: no key twice within a scope (documented keys included)', () {
      final byScope = <ShortcutScope, Map<KeyChord, String>>{};
      for (final cmd in cmds) {
        if (cmd.run != null) continue; // run commands: the test above
        final seen = byScope.putIfAbsent(cmd.scope, () => {});
        for (final k in cmd.keys) {
          expect(seen[k], isNull, reason: '$k: ${seen[k]} and ${cmd.id} in ${cmd.scope.name}');
          seen[k] = cmd.id;
        }
      }
      expect(byScope.keys, containsAll([ShortcutScope.bandplan, ShortcutScope.guides, ShortcutScope.picker]));
    });

    test('screen keys (bandplan, guides) never hide a planner key that works on a screen', () {
      final global = {
        for (final cmd in cmds)
          if (cmd.run != null && cmd.worksIn(KeyContext.screen)) ...cmd.keys,
      };
      for (final cmd in cmds) {
        if (![ShortcutScope.bandplan, ShortcutScope.guides, ShortcutScope.guideList].contains(cmd.scope)) continue;
        for (final k in cmd.keys) {
          expect(global, isNot(contains(k)), reason: '${cmd.id}: $k is a planner key on screens');
        }
      }
    });

    test('program letters: unique, prefix-free, every category; t / T start no single-key command', () {
      expect(programKeyLetters.keys.toSet(), PoiCategory.values.toSet(), reason: 'every category has letters');
      final codes = programKeyLetters.values.toList();
      expect(codes.toSet().length, codes.length);
      for (final a in codes) {
        for (final b in codes) {
          if (a != b) expect(b.startsWith(a), isFalse, reason: '$a is a prefix of $b');
        }
      }
      expect(programKeyLetters[PoiCategory.sota], 's');
      expect(programKeyLetters[PoiCategory.pota], 'p');
      expect(programKeyLetters[PoiCategory.wwff], 'w');
      expect(programKeyLetters[PoiCategory.gma], 'g');
      final all = FakeHost(layers: PoiCategory.values);
      final every = PlannerKeyDispatcher(commands: plannerCommands(all));
      addTearDown(every.dispose);
      for (final first in ['t', 'T']) {
        expect(every.lookup(c(first), KeyContext.map), isNull);
      }
      // Every sequence of the full registry is unique.
      final seqs = <String>{};
      for (final cmd in every.commands) {
        for (final q in cmd.sequences) {
          expect(seqs.add(q.map((k) => k.char).join()), isTrue, reason: '${cmd.id} $q');
        }
      }
      expect(seqs, hasLength(2 * PoiCategory.values.length));
    });

    test('ids unique; every command has a group, a label and keys or a palette entry', () {
      expect(cmds.map((c) => c.id).toSet().length, cmds.length);
      for (final cmd in cmds) {
        expect(cmd.label, isNotEmpty);
        expect(cmd.keys.isNotEmpty || cmd.keysNote != null || cmd.inPalette, isTrue, reason: cmd.id);
      }
    });

    test('the keys of the brief', () {
      String? id(KeyChord k, [KeyContext w = KeyContext.map]) => d.lookup(k, w)?.id;
      expect(id(c('?')), Cmd.help);
      expect(id(c(':')), Cmd.palette);
      expect(id(const KeyChord.ctrl('k')), Cmd.palette);
      expect(id(KeyChord.esc), Cmd.close);
      expect(id(c('d')), Cmd.night);
      expect(id(c('D')), Cmd.day);
      expect(id(c('m')), Cmd.menu);
      expect(id(const KeyChord.key(LogicalKeyboardKey.f10)), Cmd.menu);
      expect(id(c('.')), Cmd.goToMyLocation);
      expect(id(c('M')), isNull);
      expect(id(c('b')), Cmd.bandplan);
      expect(id(c('g')), Cmd.guides);
      expect(id(c('p')), Cmd.picker);
      expect(id(c('/')), Cmd.search);
      expect(id(c('n')), Cmd.next);
      expect(id(c('N')), Cmd.prev);
      expect(id(c('h')), 'pan_left');
      expect(id(c('L')), 'pan_right_big');
      expect(id(const KeyChord.key(LogicalKeyboardKey.arrowDown, shift: true)), 'pan_down_big');
      for (final z in ['+', '=', 'i']) {
        expect(id(c(z)), 'zoom_in');
      }
      for (final z in ['-', 'o']) {
        expect(id(c(z)), 'zoom_out');
      }
      expect(id(c('1')), Cmd.layer(PoiCategory.cityLarge));
      expect(id(c('2')), Cmd.layer(PoiCategory.sota));
      expect(id(c('6')), isNull, reason: 'only 5 layers');
      // Screens: the general keys only.
      expect(id(c('b'), KeyContext.screen), Cmd.bandplan);
      expect(id(c('h'), KeyContext.screen), isNull);
      expect(id(c('p'), KeyContext.screen), isNull);
      // Never bound: browser / OS combinations.
      for (final l in ['l', 't', 'w', 'r', 'n']) {
        expect(id(KeyChord.ctrl(l)), isNull);
      }
    });

    test('tooltips carry the key: "Bandplan (b)"', () {
      expect(cmds.firstWhere((x) => x.id == Cmd.bandplan).tip(), 'Bandplan (b)');
      expect(cmds.firstWhere((x) => x.id == Cmd.help).tip(), 'Keyboard shortcuts (?)');
      expect(cmds.firstWhere((x) => x.id == Cmd.night).tip('Night mode'), 'Night mode (d)');
      expect(cmds.firstWhere((x) => x.id == Cmd.day).tip('Day mode'), 'Day mode (Shift+D)');
    });

    test('d turns night on (again: a hint, no change); Shift+D turns it off (again: a hint)', () {
      final host = FakeHost();
      final dd = PlannerKeyDispatcher(commands: plannerCommands(host));
      addTearDown(dd.dispose);
      dd.handle(c('d'), KeyContext.map);
      expect(host.dayMode, isFalse);
      dd.handle(c('d'), KeyContext.map);
      expect(host.dayMode, isFalse, reason: 'd is not a toggle');
      dd.handle(c('D'), KeyContext.map);
      expect(host.dayMode, isTrue);
      dd.handle(c('D'), KeyContext.map);
      expect(host.dayMode, isTrue);
      expect(host.calls, ['night', 'hint', 'night', 'hint']);
      dd.handle(c('d'), KeyContext.screen);
      expect(host.dayMode, isFalse, reason: 'on the screens too');
    });
  });

  group('chords from key events', () {
    KeyChord? of(LogicalKeyboardKey k, String? ch, {bool ctrl = false, bool alt = false, bool shift = false}) =>
        chordOf(KeyDownEvent(physicalKey: PhysicalKeyboardKey.keyA, logicalKey: k, character: ch, timeStamp: Duration.zero),
            ctrl: ctrl, alt: alt, meta: false, shift: shift);

    test('printable keys by character, named keys by key, Ctrl+letter', () {
      expect(of(LogicalKeyboardKey.keyH, 'h'), c('h'));
      expect(of(LogicalKeyboardKey.keyH, 'h', shift: true), c('H'), reason: 'Shift+h → H');
      expect(of(LogicalKeyboardKey.slash, '?', shift: true), c('?'));
      expect(of(LogicalKeyboardKey.equal, '+', shift: true), c('+'));
      expect(of(LogicalKeyboardKey.escape, null), KeyChord.esc);
      expect(of(LogicalKeyboardKey.numpadEnter, null), KeyChord.enter);
      expect(of(LogicalKeyboardKey.arrowLeft, null, shift: true),
          const KeyChord.key(LogicalKeyboardKey.arrowLeft, shift: true));
      expect(of(LogicalKeyboardKey.keyK, 'k', ctrl: true), const KeyChord.ctrl('k'));
      expect(of(LogicalKeyboardKey.keyK, 'k', alt: true), isNull, reason: 'Alt: browser / AltGr');
      expect(of(LogicalKeyboardKey.f5, null), isNull);
      expect(of(LogicalKeyboardKey.digit1, '1', ctrl: true), isNull, reason: 'Ctrl+1: browser tab');
    });

    test('labels', () {
      expect(c('N').label, 'Shift+N');
      expect(const KeyChord.ctrl('k').label, 'Ctrl+K');
      expect(KeyChord.esc.label, 'Esc');
      expect(const KeyChord.key(LogicalKeyboardKey.arrowUp, shift: true).label, 'Shift+↑');
    });
  });

  group('dispatcher', () {
    test('a key runs its command; unbound or unavailable keys are left to others', () {
      expect(d.handle(c('d'), KeyContext.map), KeyEventResult.handled);
      expect(host.calls, ['night']);
      expect(d.handle(c('z'), KeyContext.map), KeyEventResult.ignored);
      expect(d.handle(c('n'), KeyContext.map), KeyEventResult.ignored, reason: 'no search results');
      expect(d.handle(KeyChord.enter, KeyContext.map), KeyEventResult.ignored, reason: 'Enter stays with buttons');
      expect(d.handle(null, KeyContext.map), KeyEventResult.ignored);
      host.results = true;
      d.handle(c('n'), KeyContext.map);
      d.handle(c('N'), KeyContext.map);
      expect(host.calls.skip(1), ['step 1', 'step -1']);
    });

    testWidgets('count prefix multiplies moves and zooms; capped; key repeat only for repeatable', (tester) async {
      {
        d.handle(c('3'), KeyContext.map);
        expect(d.pending.value, '3');
        d.handle(c('j'), KeyContext.map);
        expect(host.calls.last, 'pan 0.0 ${PlannerTuning.keyPanFraction} x3');
        expect(d.pending.value, isNull);
        d.handle(c('2'), KeyContext.map);
        d.handle(c('+'), KeyContext.map);
        expect(host.calls.last, 'zoom 2.0');
        d.handle(c('9'), KeyContext.map);
        d.handle(c('9'), KeyContext.map);
        d.handle(c('9'), KeyContext.map); // a third digit is ignored
        expect(d.pending.value, '99');
        d.handle(c('l'), KeyContext.map);
        expect(host.calls.last, 'pan ${PlannerTuning.keyPanFraction} 0.0 x${PlannerTuning.keyMaxCount}');
        d.handle(c('k'), KeyContext.map, repeat: true);
        expect(host.calls.last, 'pan 0.0 ${-PlannerTuning.keyPanFraction} x1');
        final n = host.calls.length;
        expect(d.handle(c('d'), KeyContext.map, repeat: true), KeyEventResult.handled);
        expect(host.calls.length, n, reason: 'a held d does not flicker');
        await tester.pump(const Duration(seconds: 2));
        expect(host.calls.where((x) => x.startsWith('layer')), isEmpty, reason: 'counts never toggled a layer');
      }
    });

    testWidgets('a lone digit toggles its layer after the short delay; a longer count expires; Esc drops it',
        (tester) async {
      {
        d.handle(c('2'), KeyContext.map);
        await tester.pump(const Duration(milliseconds: PlannerTuning.keyDigitToggleDelayMs - 50));
        expect(host.calls, isEmpty);
        await tester.pump(const Duration(milliseconds: 100));
        expect(host.calls, ['layer sota true']);
        expect(d.pending.value, isNull);

        d.handle(c('1'), KeyContext.map);
        d.handle(c('2'), KeyContext.map);
        await tester.pump(const Duration(milliseconds: PlannerTuning.keyCountTimeoutMs + 10));
        expect(host.calls, ['layer sota true'], reason: '"12" is a count, not two toggles');
        expect(d.pending.value, isNull);

        d.handle(c('3'), KeyContext.map);
        expect(d.handle(KeyChord.esc, KeyContext.map), KeyEventResult.handled);
        expect(d.pending.value, isNull);
        await tester.pump(const Duration(seconds: 2));
        expect(host.calls, ['layer sota true'], reason: 'Esc only dropped the count');

        // "2" then a non-count key: the toggle first, then the key.
        d.handle(c('2'), KeyContext.map);
        d.handle(c('d'), KeyContext.map);
        expect(host.calls.skip(1), ['layer sota false', 'night']);
        await tester.pump(const Duration(seconds: 2));
        expect(host.calls.length, 3);
      }
    });

    test('digits do nothing on a screen; "0" alone is no count: all programs / back', () {
      expect(d.handle(c('1'), KeyContext.screen), KeyEventResult.ignored);
      expect(d.handle(c('0'), KeyContext.map), KeyEventResult.handled);
      expect(host.calls, ['all']);
      expect(d.pending.value, isNull);
    });

    testWidgets('t + letter toggles, T + letter shows only; "u" waits for a second letter; Esc / timeout drop it',
        (tester) async {
      host = FakeHost(layers: [PoiCategory.cityLarge, PoiCategory.sota, PoiCategory.pota, PoiCategory.gma]);
      d.dispose();
      d = PlannerKeyDispatcher(commands: plannerCommands(host));
      expect(d.handle(c('t'), KeyContext.map), KeyEventResult.handled);
      expect(d.pending.value, 't');
      d.handle(c('s'), KeyContext.map);
      expect(host.calls, ['layer sota true']);
      expect(d.pending.value, isNull);
      d.handle(c('T'), KeyContext.map);
      d.handle(c('g'), KeyContext.map);
      expect(host.calls.last, 'solo gma');
      // Two letters: places.
      d.handle(c('t'), KeyContext.map);
      d.handle(c('u'), KeyContext.map);
      expect(d.pending.value, 'tu');
      d.handle(c('m'), KeyContext.map);
      expect(host.calls.last, 'layer city_large true');
      // Unknown letter: dropped, nothing runs (not even the letter's own command).
      final n = host.calls.length;
      d.handle(c('t'), KeyContext.map);
      d.handle(c('d'), KeyContext.map);
      expect(host.calls.length, n, reason: '"t d" is no sequence; d does not toggle night');
      d.handle(c('t'), KeyContext.map);
      d.handle(KeyChord.esc, KeyContext.map);
      expect(d.pending.value, isNull);
      d.handle(c('t'), KeyContext.map);
      await tester.pump(const Duration(milliseconds: PlannerTuning.keyCountTimeoutMs + 10));
      expect(d.pending.value, isNull);
      d.handle(c('s'), KeyContext.map);
      expect(host.calls.length, n, reason: 'expired: s alone does nothing');
      // A program without data has no sequence.
      d.handle(c('t'), KeyContext.map);
      d.handle(c('w'), KeyContext.map);
      expect(host.calls.length, n, reason: 'WWFF is not among the layers');
      // Sequences do not work on a screen.
      expect(d.handle(c('t'), KeyContext.screen), KeyEventResult.ignored);
    });

    test('Shift+digit shows only that layer; a, w, W, m; Enter places a waypoint in add mode', () {
      d.handle(KeyChord.shiftDigit(2), KeyContext.map);
      expect(host.calls, ['solo sota']);
      for (final k in ['a', 'w', 'W', 'm']) {
        d.handle(c(k), KeyContext.map);
      }
      expect(host.calls.skip(1), ['add_mode', 'waypoints', 'focus_waypoints', 'menu']);
      expect(d.handle(KeyChord.enter, KeyContext.map), KeyEventResult.ignored);
      host.adding = true;
      d.handle(KeyChord.enter, KeyContext.map);
      expect(host.calls.last, 'add_here');
      host.selection = true;
      d.handle(KeyChord.enter, KeyContext.map);
      expect(host.calls.last, 'add_here', reason: 'add mode wins');
    });

    test('q closes a screen; on the map it is no key', () {
      expect(d.handle(c('q'), KeyContext.screen), KeyEventResult.handled);
      expect(host.calls, ['esc screen']);
      expect(d.handle(c('q'), KeyContext.map), KeyEventResult.ignored);
    });

    test('Esc passes the context (screen → back)', () {
      d.handle(KeyChord.esc, KeyContext.screen);
      d.handle(KeyChord.esc, KeyContext.map);
      expect(host.calls, ['esc screen', 'esc map']);
    });
  });

  group('palette', () {
    List<String> labels(String q, {KeyContext w = KeyContext.map, List<String> recent = const []}) =>
        [for (final e in paletteEntries(q, cmds, host: host, context: w, recent: recent)) e.label];
    List<String?> ids(String q, {KeyContext w = KeyContext.map, List<String> recent = const []}) =>
        [for (final e in paletteEntries(q, cmds, host: host, context: w, recent: recent)) e.id];

    test('fuzzy score: subsequence, word starts and prefixes rank higher', () {
      expect(fuzzyScore('bp', 'bandplan'), isNotNull);
      expect(fuzzyScore('xyz', 'bandplan'), isNull);
      expect(fuzzyScore('band', 'bandplan')!, greaterThan(fuzzyScore('bnpl', 'bandplan')!));
      expect(fuzzyScore('tc', 'map tile cache…')!, greaterThan(fuzzyScore('ae', 'map tile cache…')!));
      expect(fuzzyScore('', 'x'), 0);
    });

    test('vim aliases first: :q, :bandplan, :sota, :night', () {
      expect(ids(':q').first, Cmd.close);
      expect(ids('bandplan').first, Cmd.bandplan);
      expect(ids(':sota').first, Cmd.layer(PoiCategory.sota));
      expect(ids('night').first, Cmd.night);
      expect(ids('guides').first, Cmd.guides);
      expect(ids('bndpl').first, Cmd.bandplan, reason: 'fuzzy');
      expect(labels(':sota').first, 'Toggle SOTA — Summits (SOTA)');
      expect(ids('only sota').first, Cmd.solo(PoiCategory.sota));
      expect(ids(':w').first, Cmd.saveGpx);
      expect(ids(':e').first, Cmd.openGpx);
    });

    test('recently used first (empty query and among matches)', () {
      final recent = [Cmd.licences, Cmd.night];
      expect(ids('', recent: recent).take(2), recent);
      // "o" matches many; the recent ones lead.
      final r = ids('o', recent: [Cmd.offline]);
      expect(r.first, Cmd.offline);
    });

    test('go to <lat> <lon> and zoom <n>; map only', () {
      expect(labels('go to 49.5 20.1').first, 'Go to 49.50000, 20.10000');
      expect(labels('49.5, 20.1').first, 'Go to 49.50000, 20.10000');
      expect(labels('zoom 12').first, 'Zoom to 12');
      expect(labels('z 30').first, 'Zoom to ${MapTuning.maxZoom.toInt()}');
      paletteEntries('go to 49.5 20.1', cmds, host: host, context: KeyContext.map).first.action!();
      expect(host.calls, ['goto 49.5 20.1']);
      expect(labels('zoom 12', w: KeyContext.screen), isNot(contains('Zoom to 12')));
    });

    test('unavailable and map-only commands are not offered on a screen', () {
      host.offline = false;
      expect(ids(''), isNot(contains(Cmd.offline)));
      expect(ids(''), isNot(contains(Cmd.tileCache)));
      final screen = ids('', w: KeyContext.screen);
      expect(screen, contains(Cmd.bandplan));
      expect(screen, isNot(contains(Cmd.picker)));
      expect(screen, isNot(contains(Cmd.layer(PoiCategory.sota))));
      expect(ids(''), isNot(contains(Cmd.palette)), reason: 'no palette in the palette');
      expect(ids(''), isNot(contains('pan_left')));
    });

    test('rows show their keys (sequences too)', () {
      final e = paletteEntries('bandplan', cmds, host: host, context: KeyContext.map).first;
      expect(e.keysLabel, 'b');
      final sota = paletteEntries('sota', cmds, host: host, context: KeyContext.map).first;
      expect(sota.keysLabel, '2 / t s');
    });

    test('filterPrograms: fuzzy, best first; all in order when empty', () {
      final cats = [PoiCategory.cityLarge, PoiCategory.sota, PoiCategory.pota, PoiCategory.siota];
      expect(filterPrograms(cats, ''), cats);
      expect(filterPrograms(cats, 'pota').first, PoiCategory.pota);
      expect(filterPrograms(cats, 'xyz'), isEmpty);
    });

    test('recents: most recent first, deduplicated, capped, written back', () {
      List<String>? stored = ['a', 'b'];
      final r = PaletteRecents(read: () => stored, write: (v) => stored = v);
      r.use('b');
      expect(r.ids, ['b', 'a']);
      for (var i = 0; i < 20; i++) {
        r.use('x$i');
      }
      expect(r.ids.length, PlannerTuning.paletteRecentMax);
      expect(r.ids.first, 'x19');
      expect(stored, r.ids);
    });
  });
}
