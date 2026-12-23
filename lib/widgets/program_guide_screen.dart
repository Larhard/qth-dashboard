/// Program guide screens (phone and web planner): a program's activator /
/// chaser checklist ([ProgramGuideScreen]) and the list of programs
/// ([ProgramListScreen], read-only guides without a reference).
///
/// Opened from a reference's rule summary (detail sheet, planner POI details)
/// — then the items can be ticked for that reference — or from Settings →
/// Programs / the planner menu (read-only). A full screen, so it scrolls.
library;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart' show KeyDownEvent, KeyEvent, KeyRepeatEvent;
import 'package:url_launcher/url_launcher.dart';

import '../models/poi_category.dart';
import '../refdata/program_guides.dart';
import '../services/activation_service.dart';
import '../services/program_guide_service.dart';
import '../theme/palette.dart';
import 'keyboard_nav.dart';
import 'poi_widgets.dart' show PoiTag;

/// The program list's keys (listed in the web planner's `?` help). Typing
/// filters at once (tag or name); j k / l only while the filter field does
/// not have the keyboard.
const guideListKeyBindings = [
  KeyBinding('move', 'Next / previous program (type to filter)', [
    KeyChord.down,
    KeyChord.up,
    KeyChord.ctrl('n'),
    KeyChord.ctrl('p'),
    KeyChord.char('j'),
    KeyChord.char('k'),
  ]),
  KeyBinding('open', 'Open its guide (Esc: clears the filter, then closes)',
      [KeyChord.enter, KeyChord.char('l'), KeyChord.right]),
];

/// The programs of [cats] whose tag, name or id contain [query] (case
/// ignored): tag matches first, then name word starts, then the rest.
List<PoiCategory> filterGuidePrograms(List<PoiCategory> cats, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return cats;
  int? rank(PoiCategory c) {
    final tag = c.tag.toLowerCase(), label = c.label.toLowerCase();
    if (tag.startsWith(q) || c.id.startsWith(q)) return 0;
    if (label.startsWith(q) || label.contains(' $q')) return 1;
    if (tag.contains(q) || label.contains(q) || c.id.contains(q)) return 2;
    return null;
  }

  final hits = [
    for (final (i, c) in cats.indexed)
      if (rank(c) case final r?) (c, r, i),
  ]..sort((a, b) => a.$2 != b.$2 ? a.$2.compareTo(b.$2) : a.$3.compareTo(b.$3));
  return [for (final h in hits) h.$1];
}

/// A program guide's keys. h / l switch program only without a reference.
const guideKeyBindings = [
  KeyBinding('program', 'Previous / next program\'s guide', [KeyChord.char('h'), KeyChord.char('l'), KeyChord.left, KeyChord.right]),
  KeyBinding('scroll', 'Scroll the guide', [KeyChord.char('j'), KeyChord.char('k'), KeyChord.down, KeyChord.up]),
  KeyBinding('page', 'Half a page down / up', [KeyChord.ctrl('d'), KeyChord.ctrl('u'), KeyChord.pageDown, KeyChord.pageUp]),
  KeyBinding('ends', 'Top / bottom', [KeyChord.home, KeyChord.end, KeyChord.char('G')]),
  KeyBinding('role', 'Activator / chaser checklist', [KeyChord.char('a'), KeyChord.char('c')]),
];

/// Opens [category]'s guide; with [ref], its items can be ticked for it.
Future<void> openProgramGuide(BuildContext context,
        {required PoiCategory category, String? ref, required bool dayMode}) =>
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => ProgramGuideScreen(category: category, ref: ref, dayMode: dayMode)));

/// Opens the list of program guides (read-only).
Future<void> openProgramList(BuildContext context, {required bool dayMode}) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ProgramListScreen(dayMode: dayMode)));

Future<bool> _open(String url) =>
    launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication, webOnlyWindowName: '_blank');

enum GuideRole { activator, chaser }

/// "3/25 done" for [role]'s items of [g] (ZLOTA: [type]'s items only).
({int done, int total}) guideProgress(ProgramGuide g, GuideTicks t, GuideRole role, {String? type}) {
  final items = role == GuideRole.activator ? g.activatorItems(type: type) : g.chaser;
  var done = 0, total = 0;
  for (final i in items) {
    total++;
    if (t.ids.contains(i.id)) done++;
  }
  return (done: done, total: total);
}

class ProgramGuideScreen extends StatefulWidget {
  final PoiCategory category;

  /// The reference the checklist is ticked for; null: read-only.
  final String? ref;
  final bool dayMode;

  /// Tests inject; default [ProgramGuideService.instance].
  final ProgramGuideService? service;

  /// Last logged activation of [ref] (default: [ActivationService]).
  final DateTime? Function()? lastActivation;

  /// h / l: shows another program's guide (the web planner routes it);
  /// default: replaces this screen. Not offered with a [ref].
  final ValueChanged<PoiCategory>? onOpenProgram;

  const ProgramGuideScreen({
    super.key,
    required this.category,
    this.ref,
    required this.dayMode,
    this.service,
    this.lastActivation,
    this.onOpenProgram,
  });

  @override
  State<ProgramGuideScreen> createState() => _ProgramGuideScreenState();
}

class _ProgramGuideScreenState extends State<ProgramGuideScreen> {
  ProgramGuideService get _svc => widget.service ?? ProgramGuideService.instance;
  Palette get _p => Palette.of(widget.dayMode);
  late Future<ProgramGuides> _future;
  GuideRole _role = GuideRole.activator;
  GuideTicks _ticks = GuideTicks.empty;
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (!isKeyPress(e) || textInputFocused()) return KeyEventResult.ignored;
    final k = chordOf(e);
    final b = bindingOf(guideKeyBindings, k);
    if (b == null) return KeyEventResult.ignored;
    if (e is KeyRepeatEvent && b.id != 'scroll' && b.id != 'page') return KeyEventResult.handled;
    switch (b.id) {
      case 'program':
        if (_ref != null) return KeyEventResult.ignored;
        _switchProgram(k == const KeyChord.char('h') || k == KeyChord.left ? -1 : 1);
      case 'role':
        setState(() => _role = k == const KeyChord.char('a') ? GuideRole.activator : GuideRole.chaser);
      default:
        scrollForKey(_scroll.hasClients ? _scroll.position : null, k, g: false);
    }
    return KeyEventResult.handled;
  }

  Future<void> _switchProgram(int d) async {
    final guides = await _future;
    if (!mounted) return;
    final list = [for (final g in guides.ordered) if (g.category case final c?) c];
    final i = list.indexOf(widget.category);
    if (list.isEmpty) return;
    final next = list[((i < 0 ? 0 : i + d) % list.length + list.length) % list.length];
    if (next == widget.category) return;
    final open = widget.onOpenProgram;
    if (open != null) {
      open(next);
    } else {
      Navigator.of(context).pushReplacement(MaterialPageRoute<void>(
          builder: (_) => ProgramGuideScreen(category: next, dayMode: widget.dayMode, service: widget.service)));
    }
  }

  String? get _ref => widget.ref;
  bool get _tickable => _ref != null;

  /// ZLOTA asset type of the reference (null: show every type).
  String? get _type => widget.category == PoiCategory.zlota ? zlotaAssetType(_ref) : null;

  @override
  void initState() {
    super.initState();
    _future = _svc.load();
    final r = _ref;
    if (r != null) _ticks = _svc.ticksFor(widget.category, r);
  }

  DateTime? _lastActivation() {
    final f = widget.lastActivation;
    if (f != null) return f();
    try {
      return ActivationService.instance.lastActivation(widget.category, _ref!);
    } catch (_) {
      return null;
    }
  }

  void _toggle(GuideItem i) {
    setState(() => _ticks = _svc.toggle(widget.category, _ref!, i.id));
  }

  Future<void> _confirmReset() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        scrollable: true,
        backgroundColor: _p.sheetBg,
        title: Text('Reset the checklist?', style: TextStyle(color: _p.textPrimary)),
        content: Text('Clears every tick for $_ref (activator and chaser).',
            style: TextStyle(color: _p.textSecondary)),
        actions: [
          TextButton(
              key: const ValueKey('guideResetCancel'),
              onPressed: () => Navigator.pop(d, false),
              child: Text('Cancel', style: TextStyle(color: _p.textDim))),
          TextButton(
              key: const ValueKey('guideResetConfirm'),
              onPressed: () => Navigator.pop(d, true),
              child: Text('Reset', style: TextStyle(color: _p.textPrimary))),
        ],
      ),
    );
    if (ok == true && mounted) {
      _svc.reset(widget.category, _ref!);
      setState(() => _ticks = GuideTicks.empty);
    }
  }

  void _showSource(ProgramGuide g, GuideItem i) {
    final s = g.source(i.src);
    showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        scrollable: true,
        backgroundColor: _p.sheetBg,
        title: Text('Source', style: TextStyle(color: _p.textPrimary, fontSize: 18)),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(i.text, style: TextStyle(color: _p.textSecondary, fontSize: 14, height: 1.35)),
          const SizedBox(height: 12),
          Text(s?.title ?? 'Source not listed', style: TextStyle(color: _p.textPrimary, fontWeight: FontWeight.w600)),
          if (s != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: SelectableText(s.url, style: TextStyle(color: _p.textDim, fontSize: 12)),
            ),
          if (!i.verified)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('Not confirmed on an official page — check the rules.',
                  style: TextStyle(color: _p.stale, fontSize: 12)),
            ),
        ]),
        actions: [
          if (s != null)
            TextButton(
                key: const ValueKey('guideSourceOpen'),
                onPressed: () => _open(s.url),
                child: Text('Open', style: TextStyle(color: _p.textPrimary))),
          TextButton(
              onPressed: () => Navigator.pop(d),
              child: Text('Close', style: TextStyle(color: _p.textDim))),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = _p;
    final c = widget.category;
    return Focus(
      autofocus: true,
      skipTraversal: true,
      onKeyEvent: _onKey,
      child: Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        surfaceTintColor: Colors.transparent,
        iconTheme: IconThemeData(color: p.textDim),
        title: Text(_ref == null ? '${c.tag} guide' : '${c.tag} guide · $_ref',
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: p.textDim)),
      ),
      body: FutureBuilder<ProgramGuides>(
        future: _future,
        builder: (_, snap) {
          if (snap.hasError) {
            return _message('The program guides could not be loaded.');
          }
          final guides = snap.data;
          if (guides == null) return Center(child: CircularProgressIndicator(color: p.textDim));
          final g = guides.of(c);
          if (g == null) return _message('No guide for ${c.label} yet.');
          return _body(g);
        },
      ),
      ),
    );
  }

  Widget _message(String t) => Center(
      child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(t, textAlign: TextAlign.center, style: TextStyle(color: _p.textSecondary, fontSize: 15))));

  Widget _body(ProgramGuide g) {
    final p = _p;
    final c = widget.category;
    final last = _tickable ? _lastActivation() : null;
    return ListView(
      key: const ValueKey('guideList'),
      controller: _scroll,
      padding: EdgeInsets.fromLTRB(16, 4, 16, 32 + MediaQuery.paddingOf(context).bottom),
      children: [
        KeyHintsBar(
            '${_ref == null ? 'h l / ← → program · ' : ''}j k scroll · a / c activator / chaser · Tab controls · q close',
            dayMode: widget.dayMode),
        Row(children: [
          PoiTag(c, dayMode: widget.dayMode, fontSize: 12),
          const SizedBox(width: 10),
          Expanded(
              child: Text(c.label,
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: p.poi(c)))),
        ]),
        const SizedBox(height: 8),
        Text(g.summary, style: TextStyle(fontSize: 14, color: p.textPrimary, height: 1.35)),
        const SizedBox(height: 8),
        Text('Checked ${g.checked}. A checklist, not the full rules — check the official rules.',
            key: const ValueKey('guideDisclaimer'),
            style: TextStyle(fontSize: 12, color: p.textDim, height: 1.35)),
        if (g.links['rules'] case final rules?)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const ValueKey('guideRules'),
              style: TextButton.styleFrom(overlayColor: p.rippleMuted, padding: EdgeInsets.zero),
              onPressed: () => _open(rules),
              icon: Icon(Icons.gavel_outlined, size: 16, color: p.textSecondary),
              label: Text('Official rules', style: TextStyle(color: p.textSecondary)),
            ),
          ),
        const SizedBox(height: 8),
        _roleSwitch(),
        if (_tickable) _progressRow(g, last),
        if (_role == GuideRole.activator)
          ..._activator(g)
        else ...[
          _heading('Chasing'),
          ...g.chaser.map((i) => _item(g, i)),
        ],
        _logging(g),
        if (g.multiRef != null) ...[
          _heading('Multiple references'),
          _para(g.multiRef!),
        ],
        if (g.links.isNotEmpty) ...[
          _heading('Links'),
          Wrap(spacing: 8, runSpacing: 6, children: [
            for (final e in guideLinkLabels.entries)
              if (g.links[e.key] case final url?)
                OutlinedButton.icon(
                  key: ValueKey('guideLink_${e.key}'),
                  onPressed: () => _open(url),
                  icon: Icon(Icons.open_in_new, size: 16, color: p.textSecondary),
                  label: Text(e.value, style: TextStyle(color: p.textSecondary)),
                  style: OutlinedButton.styleFrom(side: BorderSide(color: p.border), overlayColor: p.rippleMuted),
                ),
          ]),
        ],
        _heading('Sources'),
        for (final s in g.sources)
          InkWell(
            onTap: () => _open(s.url),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(s.title, style: TextStyle(fontSize: 12, color: p.textDim, decoration: TextDecoration.underline,
                  decorationColor: p.textFaint)),
            ),
          ),
      ],
    );
  }

  Widget _roleSwitch() {
    final p = _p;
    Widget seg(GuideRole r, String label) {
      final on = _role == r;
      return Expanded(
        child: InkWell(
          key: ValueKey('guideRole_${r.name}'),
          onTap: () => setState(() => _role = r),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 10),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: on ? p.tileBg : Colors.transparent,
              border: Border(bottom: BorderSide(color: on ? p.textPrimary : p.border, width: on ? 2 : 1)),
            ),
            child: Text(label,
                style: TextStyle(
                    fontSize: 15,
                    fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                    color: on ? p.textPrimary : p.textDim)),
          ),
        ),
      );
    }

    return Row(children: [seg(GuideRole.activator, 'Activator'), seg(GuideRole.chaser, 'Chaser')]);
  }

  Widget _progressRow(ProgramGuide g, DateTime? last) {
    final p = _p;
    final pr = guideProgress(g, _ticks, _role, type: _type);
    final offer = _ticks.activatedSinceStart(last);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Text('${pr.done}/${pr.total} done',
                key: const ValueKey('guideProgress'),
                style: TextStyle(fontSize: 14, color: p.textSecondary, fontWeight: FontWeight.w600)),
          ),
          TextButton.icon(
            key: const ValueKey('guideReset'),
            onPressed: _ticks.isEmpty ? null : _confirmReset,
            style: TextButton.styleFrom(overlayColor: p.rippleMuted),
            icon: Icon(Icons.restart_alt, size: 18, color: _ticks.isEmpty ? p.textFaint : p.textSecondary),
            label: Text('Reset', style: TextStyle(color: _ticks.isEmpty ? p.textFaint : p.textSecondary)),
          ),
        ]),
        if (offer && last != null)
          Text(
              'Logged as activated on ${last.toIso8601String().substring(0, 10)}. '
              'Reset to start a fresh checklist for the next trip.',
              key: const ValueKey('guideResetOffer'),
              style: TextStyle(fontSize: 12, color: p.stale, height: 1.35)),
      ]),
    );
  }

  List<Widget> _activator(ProgramGuide g) {
    final type = _type;
    return [
      for (final s in GuideSection.values) ...[
        if (g.section(s).isNotEmpty) ...[
          _heading(s.title),
          ...g.section(s).map((i) => _item(g, i)),
        ],
        // ZLOTA: the asset type's zone and minimum, after "On site".
        if (s == GuideSection.onSite)
          for (final e in g.perType.entries)
            if (type == null || e.key == type) ...[
              _heading('${zlotaTypeLabels[e.key] ?? e.key} — zone and minimum'),
              ...e.value.map((i) => _item(g, i)),
            ],
      ],
    ];
  }

  Widget _logging(ProgramGuide g) {
    final l = g.logging;
    final both = switch (l.bothMustLog) {
      true => 'Yes — activator and chaser each log',
      false => 'No — the activator’s log is enough',
      null => 'Not stated',
    };
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _heading('Logging'),
      if (l.activatorUpload != null) _kv('Activator', l.activatorUpload!),
      if (l.chaserUpload != null) _kv('Chaser', l.chaserUpload!),
      _kv('Both log?', both, key: const ValueKey('guideBothLog')),
      if (l.matching != null) _kv('Matching', l.matching!),
    ]);
  }

  Widget _heading(String t) => Padding(
        padding: const EdgeInsets.only(top: 18, bottom: 4),
        child: Text(t.toUpperCase(),
            style: TextStyle(fontSize: 11, color: _p.textDim, letterSpacing: 2, fontWeight: FontWeight.w700)),
      );

  Widget _para(String t) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Text(t, style: TextStyle(fontSize: 14, color: _p.textPrimary, height: 1.35)),
      );

  Widget _kv(String k, String v, {Key? key}) => Padding(
        key: key,
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 84, child: Text(k, style: TextStyle(fontSize: 13, color: _p.textDim))),
          Expanded(child: Text(v, style: TextStyle(fontSize: 14, color: _p.textPrimary, height: 1.35))),
        ]),
      );

  Widget _item(ProgramGuide g, GuideItem i) {
    final p = _p;
    final ticked = _ticks.ids.contains(i.id);
    final text = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(i.text,
          style: TextStyle(
              fontSize: 14,
              height: 1.35,
              color: ticked ? p.textDim : p.textPrimary,
              decoration: ticked ? TextDecoration.lineThrough : null,
              decorationColor: p.textDim)),
      if (!i.verified)
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text('unverified — check rules',
              key: ValueKey('guideUnverified_${i.id}'),
              style: TextStyle(fontSize: 11, color: p.stale, fontStyle: FontStyle.italic)),
        ),
    ]);
    return InkWell(
      key: ValueKey('guideItem_${i.id}'),
      // Tap ticks (with a reference) or shows the source; long-press: source.
      onTap: _tickable ? () => _toggle(i) : () => _showSource(g, i),
      onLongPress: () => _showSource(g, i),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (_tickable)
            SizedBox(
              width: 36,
              height: 24,
              child: Checkbox(
                key: ValueKey('guideCheck_${i.id}'),
                value: ticked,
                onChanged: (_) => _toggle(i),
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                fillColor: WidgetStateProperty.resolveWith(
                    (s) => s.contains(WidgetState.selected) ? p.textSecondary : Colors.transparent),
                checkColor: Colors.black,
                side: BorderSide(color: p.textDim, width: 1.5),
                overlayColor: WidgetStateProperty.all(p.rippleMuted.withValues(alpha: 0.2)),
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.only(top: 7, right: 10, left: 4),
              child: Container(width: 5, height: 5, decoration: BoxDecoration(color: p.textDim, shape: BoxShape.circle)),
            ),
          Expanded(child: text),
        ]),
      ),
    );
  }
}

/// Every program with a guide; tap → its guide (read-only).
class ProgramListScreen extends StatefulWidget {
  final bool dayMode;
  final ProgramGuideService? service;

  /// Opens a program's guide (the web planner routes it to /guides/<id>);
  /// default: pushes [ProgramGuideScreen].
  final ValueChanged<PoiCategory>? onOpen;
  const ProgramListScreen({super.key, required this.dayMode, this.service, this.onOpen});

  @override
  State<ProgramListScreen> createState() => _ProgramListScreenState();
}

class _ProgramListScreenState extends State<ProgramListScreen> {
  ProgramGuideService get _svc => widget.service ?? ProgramGuideService.instance;
  late final Future<ProgramGuides> _future = _svc.load();

  // Keyboard ([guideListKeyBindings]): one focus node per program row; a
  // filter field (typing filters at once; never focused by itself, so a
  // phone shows no on-screen keyboard until it is tapped).
  final _nodes = <PoiCategory, FocusNode>{};
  final _filter = TextEditingController();
  final _field = FocusNode(debugLabel: 'guide filter');
  List<PoiCategory> _all = const [];

  /// The highlighted row (of the shown ones); null: none yet.
  int? _sel;

  /// ↓ / ↑ typed before the list was loaded.
  int _pending = 0;

  FocusNode _node(PoiCategory c) => _nodes.putIfAbsent(c, () => FocusNode(debugLabel: 'guide ${c.id}'));

  List<PoiCategory> get _shown => filterGuidePrograms(_all, _filter.text);

  @override
  void dispose() {
    for (final n in _nodes.values) {
      n.dispose();
    }
    _filter.dispose();
    _field.dispose();
    _listFocus.dispose();
    super.dispose();
  }

  void _openCategory(PoiCategory c) => widget.onOpen != null
      ? widget.onOpen!(c)
      : Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => ProgramGuideScreen(category: c, dayMode: widget.dayMode, service: widget.service)));

  /// Highlights row [i]: focused when the list has the keyboard (the field
  /// keeps it while typing), brought into view.
  void _highlight(int i) {
    final shown = _shown;
    if (shown.isEmpty) return;
    i = i.clamp(0, shown.length - 1);
    setState(() => _sel = i);
    final n = _node(shown[i]);
    if (!_field.hasFocus) n.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = n.context;
      if (mounted && ctx != null && ctx.mounted) Scrollable.ensureVisible(ctx, alignment: 0.5);
    });
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (!isKeyPress(e)) return KeyEventResult.ignored;
    final k = chordOf(e);
    if (k == null) return KeyEventResult.ignored;
    if (e is KeyDownEvent && k != KeyChord.enter) _swallowSubmit = false;
    final typing = _field.hasFocus;
    if (textInputFocused() && !typing) return KeyEventResult.ignored;
    // Ctrl+J / Ctrl+K stay the planner's (Ctrl+K: the palette).
    final d = k.ctrl && (k.char == 'j' || k.char == 'k') ? 0 : listMoveOf(k, vim: !typing);
    if (d != 0) {
      if (_all.isEmpty) {
        _pending += d;
      } else {
        final at = _sel ?? -1;
        _highlight(at < 0 ? (d > 0 ? 0 : _shown.length - 1) : at + d);
      }
      return KeyEventResult.handled;
    }
    if (k == KeyChord.esc && e is KeyDownEvent && _filter.text.isNotEmpty) {
      setState(() {
        _filter.clear();
        _sel = null;
      });
      if (typing) FocusScope.of(context).requestFocus(_listFocus);
      return KeyEventResult.handled;
    }
    final open = k == KeyChord.enter || (!typing && (k == const KeyChord.char('l') || k == KeyChord.right));
    if (open) {
      if (e is KeyRepeatEvent) return KeyEventResult.handled;
      final shown = _shown;
      final i = _sel ?? (_filter.text.isNotEmpty ? 0 : -1);
      if (i < 0 || i >= shown.length) return KeyEventResult.ignored; // a focused button presses itself
      // The browser also sends the field's text input action for this press.
      _swallowSubmit = typing;
      _openCategory(shown[i]);
      return KeyEventResult.handled;
    }
    // A letter typed in the list: into the filter (the field takes over).
    if (!typing && !k.ctrl && k.char != null && k.char != ' ' && e is KeyDownEvent && _all.isNotEmpty) {
      final t = _filter.text + k.char!;
      _filter.value = TextEditingValue(text: t, selection: TextSelection.collapsed(offset: t.length));
      setState(() => _sel = 0);
      _field.requestFocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  final _listFocus = FocusNode(debugLabel: 'guide list', skipTraversal: true);
  bool _swallowSubmit = false;

  /// First build with data: keys typed while loading are applied.
  void _loaded() {
    if (_pending == 0) return;
    final d = _pending;
    _pending = 0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _highlight(d > 0 ? d - 1 : _shown.length + d);
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(widget.dayMode);
    return Focus(
      focusNode: _listFocus,
      autofocus: true,
      onKeyEvent: _onKey,
      child: Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        surfaceTintColor: Colors.transparent,
        iconTheme: IconThemeData(color: p.textDim),
        title: Text('Program guides', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: p.textDim)),
      ),
      body: FutureBuilder<ProgramGuides>(
        future: _future,
        builder: (_, snap) {
          if (snap.hasError) {
            return Center(
                child: Text('The program guides could not be loaded.', style: TextStyle(color: p.textSecondary)));
          }
          final guides = snap.data;
          if (guides == null) return Center(child: CircularProgressIndicator(color: p.textDim));
          final byCat = {for (final g in guides.ordered) if (g.category case final c?) c: g};
          if (_all.isEmpty) {
            _all = byCat.keys.toList();
            _loaded();
          }
          final shown = _shown;
          final sel = _sel == null || shown.isEmpty ? null : _sel!.clamp(0, shown.length - 1);
          return ListView(
            // Every row built (about 20), so the keys can reach each one.
            scrollCacheExtent: const ScrollCacheExtent.pixels(4000),
            padding: EdgeInsets.only(bottom: 24 + MediaQuery.paddingOf(context).bottom),
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: KeyHintsBar('type to filter · ↓ ↑ / j k move · Enter / l open · Esc clear / close',
                    dayMode: widget.dayMode),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: TextField(
                  key: const ValueKey('programGuideFilter'),
                  controller: _filter,
                  focusNode: _field,
                  style: TextStyle(color: p.textPrimary, fontSize: 14),
                  cursorColor: p.textPrimary,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: 'Filter — SOTA, parks, lighthouses…',
                    hintStyle: TextStyle(color: p.textDim),
                    prefixIcon: Icon(Icons.search, color: p.textDim, size: 20),
                    enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: p.border)),
                    focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: p.textDim)),
                  ),
                  onChanged: (_) => setState(() {
                    _swallowSubmit = false;
                    _sel = _filter.text.isEmpty ? null : 0;
                  }),
                  onSubmitted: (_) {
                    if (_swallowSubmit) {
                      _swallowSubmit = false;
                      return;
                    }
                    final s = _shown;
                    if (s.isNotEmpty) _openCategory(s[(_sel ?? 0).clamp(0, s.length - 1)]);
                  },
                  // Enter keeps the keyboard here unless a guide opens.
                  onEditingComplete: () {},
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Text(
                    'Checklists for activating and chasing: what to prepare, do on site, prove and '
                    'send afterwards. Not the full rules. Open a reference\'s guide from its details '
                    'to tick the steps for that reference.',
                    style: TextStyle(fontSize: 12, color: p.textDim, height: 1.35)),
              ),
              if (shown.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text('No program matches', style: TextStyle(color: p.textDim)),
                ),
              for (final (i, c) in shown.indexed)
                ListTile(
                  key: ValueKey('programGuide_${c.id}'),
                  focusNode: _node(c),
                  selected: i == sel,
                  selectedTileColor: p.rippleMuted.withValues(alpha: 0.22),
                  leading: PoiTag(c, dayMode: widget.dayMode, fontSize: 11),
                  title: Text(c.label, style: TextStyle(color: p.textPrimary)),
                  subtitle: Text(byCat[c]!.summary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: p.textDim, height: 1.3)),
                  trailing: Icon(Icons.chevron_right, color: p.textDim),
                  onTap: () => _openCategory(c),
                ),
            ],
          );
        },
      ),
      ),
    );
  }
}
