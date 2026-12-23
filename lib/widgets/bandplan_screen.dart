/// Bandplan quick reference (phone and web planner) and its settings.
///
/// [BandplanScreen] opens on what a portable operator needs first: a
/// frequency lookup ("14.074", "7074", "145.500" → band, segment, whether it
/// suits your licence and modes, nearby centres) and one line per available
/// band with the calling / QRP / FT8 centres for your modes. Tap a band for
/// its detail (segment bar, segments — dimmed when none of your modes fits —,
/// licence sub-bands, centres, notes). Emergency (EMCOM) centres are always
/// shown, in a warning style; customary / unconfirmed centres carry an
/// "unverified" marker. Bands outside your licence sit behind "Show all bands".
///
/// [BandplanSettingsScreen]: region (automatic from the position, or 1 / 2 /
/// 3), licence of the active plan (its presets, All bands or Custom),
/// available bands, your modes. Persisted and shared
/// ([BandplanService.config]); both screens follow a change made elsewhere.
/// Opened from the waypoints menu, the map's app bar, Settings → Bandplan
/// and the planner's ⋮ menu. Full screens, so they scroll. Offline: bundled
/// data only.
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../refdata/bandplan.dart';
import '../services/bandplan_service.dart';
import '../theme/palette.dart';
import 'keyboard_nav.dart';

/// The bandplan's keys (any hardware keyboard; listed in the web planner's
/// `?` help). Ignored while the frequency field has focus. The bands are a
/// list: one is highlighted from the start (the first, or the one asked
/// for), ↓ ↑ / j k move the highlight; in an open band they scroll its
/// detail first and go on to the next / previous band at its end (that one
/// opens: reading on).
const bandplanKeyBindings = [
  KeyBinding('move', 'Next / previous band (in an open band: scroll it, then on)',
      [KeyChord.char('j'), KeyChord.char('k'), KeyChord.down, KeyChord.up]),
  KeyBinding('open', 'Open / close the highlighted band', [KeyChord.enter, KeyChord.space]),
  KeyBinding('expand', 'Open the highlighted band', [KeyChord.char('l'), KeyChord.right]),
  KeyBinding('collapse', 'Close it (Esc too, when open)', [KeyChord.char('h'), KeyChord.left]),
  KeyBinding('page', 'Half a page down / up', [KeyChord.ctrl('d'), KeyChord.ctrl('u'), KeyChord.pageDown, KeyChord.pageUp]),
  KeyBinding('ends', 'Top / bottom', [KeyChord.home, KeyChord.end, KeyChord.char('G')]),
  KeyBinding('region', 'Next ITU region (this view only)', [KeyChord.char('r')]),
  KeyBinding('all', 'Show / hide the bands outside your licence', [KeyChord.char('a')]),
  KeyBinding('lookup', 'Frequency lookup (Esc leaves the field)', [KeyChord.char('/'), KeyChord.char('f')]),
  KeyBinding('settings', 'Settings: region, licence, bands, your modes', [KeyChord.char('s')]),
];

/// Opens the bandplan. [lat]/[lon] pick the region when it is automatic;
/// [from] says where they come from ("your position", "the map centre").
Future<void> openBandplan(BuildContext context,
        {required bool dayMode, double? lat, double? lon, String from = 'your position'}) =>
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => BandplanScreen(dayMode: dayMode, lat: lat, lon: lon, from: from)));

Future<void> openBandplanSettings(BuildContext context,
        {required bool dayMode, double? lat, double? lon, String from = 'your position', BandplanService? service}) =>
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) =>
            BandplanSettingsScreen(dayMode: dayMode, lat: lat, lon: lon, from: from, service: service)));

/// "14000–14060" in the band's unit, without the unit.
String _range(Band b, int from, int to) => '${_bare(b, from)}–${_bare(b, to)}';
String _bare(Band b, int hz) {
  final s = b.format(hz);
  return s.substring(0, s.lastIndexOf(' '));
}

/// `**bold**` → bold, `[[x]]` → emergency ([Palette.emergencyTagText] on
/// [Palette.emergencyTagFill]: inverted by day; kN0 text on the dim card fill at
/// night — no bright block).
List<InlineSpan> bandplanRich(String s, TextStyle base, Palette p) {
  final out = <InlineSpan>[];
  final re = RegExp(r'\*\*(.+?)\*\*|\[\[(.+?)\]\]');
  var at = 0;
  for (final m in re.allMatches(s)) {
    if (m.start > at) out.add(TextSpan(text: s.substring(at, m.start), style: base));
    if (m.group(1) != null) {
      out.add(TextSpan(text: m.group(1), style: base.copyWith(fontWeight: FontWeight.w700, color: p.textPrimary)));
    } else {
      out.add(TextSpan(
          text: ' ${m.group(2)} ',
          style: base.copyWith(
              fontWeight: FontWeight.w700, color: p.emergencyTagText, backgroundColor: p.emergencyTagFill)));
    }
    at = m.end;
  }
  if (at < s.length) out.add(TextSpan(text: s.substring(at), style: base));
  return out;
}

AppBar _appBar(Palette p, String title, {List<Widget>? actions}) => AppBar(
      backgroundColor: Colors.black,
      surfaceTintColor: Colors.transparent,
      iconTheme: IconThemeData(color: p.textDim),
      title: Text(title, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: p.textDim)),
      actions: actions,
    );

Widget _heading(Palette p, String t) => Padding(
      padding: const EdgeInsets.only(top: 18, bottom: 6),
      child: Text(t.toUpperCase(),
          style: TextStyle(fontSize: 11, color: p.textDim, letterSpacing: 2, fontWeight: FontWeight.w700)),
    );

/// A centre: emergency → warning tag; otherwise its text (bold when
/// highlighted) with an "unverified" marker when not confirmed.
Widget _centre(BandCentre c, Palette p, bool dayMode, {Key? key, double size = 13, Color? color}) {
  if (c.emergency) return _EmcomTag(key: key, text: c.text, dayMode: dayMode);
  return Text.rich(
    key: key,
    TextSpan(children: [
      TextSpan(
          text: c.text,
          style: TextStyle(
              fontSize: size,
              color: color ?? (c.highlight ? p.textPrimary : p.textSecondary),
              fontWeight: c.highlight ? FontWeight.w700 : null)),
      if (!c.verified)
        TextSpan(
            text: ' unverified',
            style: TextStyle(fontSize: size - 2, color: p.stale, fontStyle: FontStyle.italic)),
    ]),
  );
}

// ── Reference screen ─────────────────────────────────────────────────────────

class BandplanScreen extends StatefulWidget {
  final bool dayMode;
  final double? lat;
  final double? lon;
  final String from;

  /// Tests inject; default [BandplanService.instance].
  final BandplanService? service;

  /// A band id ("20m") opened (and scrolled to) on start; unknown ids are
  /// ignored. From the web planner's address (/bandplan?band=20m).
  final String? initialBand;

  /// Region 1–3 shown instead of the automatic / chosen one (not saved).
  final int? region;

  const BandplanScreen(
      {super.key,
      required this.dayMode,
      this.lat,
      this.lon,
      this.from = 'your position',
      this.service,
      this.initialBand,
      this.region});

  @override
  State<BandplanScreen> createState() => _BandplanScreenState();
}

class _BandplanScreenState extends State<BandplanScreen> {
  BandplanService get _svc => widget.service ?? BandplanService.instance;
  Palette get _p => Palette.of(widget.dayMode);
  late Future<ResolvedBandplan> _future;
  final _query = TextEditingController();
  final _open = <String>{};
  bool _showAll = false;

  /// The row of [BandplanScreen.initialBand], scrolled into view once.
  final _initialRow = GlobalKey();
  bool _initialDone = false;

  // Keyboard ([bandplanKeyBindings]): the band rows in screen order, the
  // selected one (h / l), a region picked with r (this view only).
  final _scroll = ScrollController();
  final _keysFocus = FocusNode(debugLabel: 'bandplan keys', skipTraversal: true);
  final _lookupFocus = FocusNode(debugLabel: 'bandplan lookup');
  final _rowNodes = <String, FocusNode>{};
  final _detailKeys = <String, GlobalKey>{};
  final _listKey = GlobalKey();
  List<String> _order = const [];
  String? _cursor;
  int? _keyRegion;

  @override
  void initState() {
    super.initState();
    _future = _resolve();
    _svc.config.addListener(_onConfig);
  }

  Future<ResolvedBandplan> _resolve() => _svc.resolve(
      lat: widget.lat,
      lon: widget.lon,
      from: widget.from,
      region: _keyRegion ?? widget.region,
      regionReason: _keyRegion == null ? null : 'Region $_keyRegion (picked with r)');

  /// First build with data: opens [BandplanScreen.initialBand] (showing the
  /// other bands if it is outside the licence) and scrolls to it.
  void _applyInitialBand(ResolvedBandplan r) {
    if (_initialDone) return;
    _initialDone = true;
    // The list has the keyboard from the start: the first band highlighted
    // (focused), keys typed while loading applied.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _order.isEmpty) return;
      final first = _cursor ?? _order.first;
      final moves = _pendingMove;
      _pendingMove = 0;
      final i = (_order.indexOf(first) + moves).clamp(0, _order.length - 1);
      setState(() => _cursor = _order[i]);
      if (!_keysFocus.hasPrimaryFocus) return;
      // Keys typed while loading: scrolled to; else the header stays in view
      // (focus alone does not scroll).
      if (moves != 0 || widget.initialBand != null) {
        _reveal(_order[i], 3);
      } else {
        _rowNodes[_order[i]]?.requestFocus();
      }
    });
    final id = widget.initialBand;
    final b = id == null ? null : r.plan.bandById(id);
    if (b == null) return;
    _open.add(b.id);
    _cursor = b.id;
    if (!r.view.available(b)) _showAll = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _initialRow.currentContext;
      if (ctx != null) Scrollable.ensureVisible(ctx, alignment: 0.1);
    });
  }

  void _onConfig() {
    if (mounted) setState(() { _future = _resolve(); });
  }

  @override
  void dispose() {
    _svc.config.removeListener(_onConfig);
    _query.dispose();
    _scroll.dispose();
    _keysFocus.dispose();
    _lookupFocus.dispose();
    for (final n in _rowNodes.values) {
      n.dispose();
    }
    super.dispose();
  }

  void _settings() => openBandplanSettings(context,
      dayMode: widget.dayMode, lat: widget.lat, lon: widget.lon, from: widget.from, service: widget.service);

  // ── Keyboard ──────────────────────────────────────────────────────────────

  FocusNode _rowNode(String id) => _rowNodes.putIfAbsent(id, () => FocusNode(debugLabel: 'band $id'));

  /// ↓ / ↑ typed before the bands were loaded (applied once they are).
  int _pendingMove = 0;

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (!isKeyPress(e) || textInputFocused()) return KeyEventResult.ignored;
    final k = chordOf(e);
    final cur = _cursor;
    // Esc closes an open band first (then the screen closes as before).
    if (k == KeyChord.esc && e is KeyDownEvent && cur != null && _open.contains(cur)) {
      setState(() => _open.remove(cur));
      _reveal(cur, 1);
      return KeyEventResult.handled;
    }
    final b = bindingOf(bandplanKeyBindings, k);
    if (b == null) return KeyEventResult.ignored;
    final repeatable = b.id == 'move' || b.id == 'page';
    if (e is KeyRepeatEvent && !repeatable) return KeyEventResult.handled;
    switch (b.id) {
      case 'move':
        _moveKey(k == const KeyChord.char('j') || k == KeyChord.down ? 1 : -1);
      case 'open':
        if (cur != null) setState(() => _open.contains(cur) ? _open.remove(cur) : _open.add(cur));
      case 'expand':
        if (cur != null && !_open.contains(cur)) setState(() => _open.add(cur));
      case 'collapse':
        if (cur != null && _open.contains(cur)) {
          setState(() => _open.remove(cur));
          _reveal(cur, 1);
        }
      case 'page':
        scrollForKey(_scroll.hasClients ? _scroll.position : null, k, g: false);
      case 'ends':
        if (_order.isEmpty) break;
        if (k != KeyChord.home) {
          _select(_order.last);
          break;
        }
        // Home: the very top (header and frequency field in view), the
        // first band highlighted.
        final id = _order.first;
        setState(() => _cursor = id);
        if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.minScrollExtent);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _cursor == id) _rowNodes[id]?.requestFocus();
        });
        WidgetsBinding.instance.ensureVisualUpdate();
      case 'region':
        _future.then((r) {
          if (!mounted) return;
          setState(() {
            _keyRegion = r.region % 3 + 1;
            _future = _resolve();
          });
        });
      case 'all':
        setState(() => _showAll = !_showAll);
      case 'lookup':
        _lookupFocus.requestFocus();
      case 'settings':
        _settings();
    }
    return KeyEventResult.handled;
  }

  /// ↓ / ↑: in an open band taller than the view, scroll its detail until
  /// its end is in view; then (or for a closed band) the next / previous
  /// band. From an open band the next one opens (reading on).
  void _moveKey(int d) {
    if (_order.isEmpty) {
      _pendingMove += d;
      return;
    }
    final cur = _cursor;
    if (cur != null && _open.contains(cur) && _scrollWithin(cur, d)) return;
    _switchBand(d);
  }

  /// Scrolls one step inside band [id]'s row + detail if its far edge in
  /// direction [d] is outside the view; false when it is already in view.
  bool _scrollWithin(String id, int d) {
    if (!_scroll.hasClients) return false;
    final pos = _scroll.position;
    final edge = (d > 0 ? _detailKeys[id] : null)?.currentContext ?? _rowNodes[id]?.context;
    final box = edge?.findRenderObject() as RenderBox?;
    final list = _listKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || list == null) return false;
    final top = box.localToGlobal(Offset.zero, ancestor: list).dy;
    final bottom = top + box.size.height;
    final line = (pos.viewportDimension * 0.12).clamp(40.0, 120.0);
    if (d > 0 && bottom > pos.viewportDimension + 1 && pos.pixels < pos.maxScrollExtent) {
      pos.jumpTo(math.min(pos.pixels + math.min(line, bottom - pos.viewportDimension), pos.maxScrollExtent));
      return true;
    }
    if (d < 0 && top < -1 && pos.pixels > pos.minScrollExtent) {
      pos.jumpTo(math.max(pos.pixels - math.min(line, -top), pos.minScrollExtent));
      return true;
    }
    return false;
  }

  /// Enter in the frequency field: the keyboard back to the list, with the
  /// band of the typed frequency selected and open (h / l then step from
  /// it, j / k scroll); a band hidden by the licence filter is not jumped to.
  void _submitLookup() {
    _keysFocus.requestFocus();
    final text = _query.text;
    if (text.trim().isEmpty) return;
    _future.then((r) {
      if (!mounted || _query.text != text) return;
      final band = r.view.lookup(text).band;
      if (band != null && _order.contains(band.id)) _select(band.id, open: true);
    });
  }

  /// ↓ / ↑: highlights the next / previous band (from an open band the
  /// next one opens instead of it) and brings it (and the keyboard focus)
  /// into view.
  void _switchBand(int d) {
    if (_order.isEmpty) return;
    final at = _cursor == null ? -1 : _order.indexOf(_cursor!);
    final i = at < 0 ? (d > 0 ? 0 : _order.length - 1) : (at + d).clamp(0, _order.length - 1);
    if (_order[i] == _cursor) return;
    _select(_order[i], keepOpen: _cursor != null && _open.contains(_cursor));
  }

  /// Highlights band [id] and brings it into view (focused); [open]: opens
  /// only it; [keepOpen]: opens it if the band it leaves was open.
  void _select(String id, {bool open = false, bool keepOpen = false}) {
    setState(() {
      final reading = keepOpen && _cursor != null && _open.remove(_cursor);
      if (open) _open.clear();
      if (open || reading) _open.add(id);
      _cursor = id;
    });
    _reveal(id, 3);
  }

  /// Scrolls [id]'s row into view and focuses it; rows not built yet (far
  /// down the list) are approached by an estimated jump first.
  void _reveal(String id, int tries) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _cursor != id) return;
      final n = _rowNodes[id];
      final ctx = n?.context;
      if (n != null && ctx != null && ctx.mounted) {
        Scrollable.ensureVisible(ctx, alignment: 0.05);
        n.requestFocus();
        return;
      }
      if (tries > 0 && _scroll.hasClients) {
        final p = _scroll.position;
        final f = _order.indexOf(id) / _order.length;
        p.jumpTo((p.maxScrollExtent * f).clamp(p.minScrollExtent, p.maxScrollExtent));
        _reveal(id, tries - 1);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = _p;
    return Focus(
      focusNode: _keysFocus,
      autofocus: true,
      onKeyEvent: _onKey,
      child: Scaffold(
      backgroundColor: Colors.black,
      appBar: _appBar(p, 'Bandplan', actions: [
        IconButton(
          key: const ValueKey('bandplanSettings'),
          tooltip: 'Bandplan settings',
          icon: Icon(Icons.settings_outlined, color: p.textSecondary),
          onPressed: _settings,
        ),
      ]),
      body: FutureBuilder<ResolvedBandplan>(
        future: _future,
        builder: (_, snap) {
          if (snap.hasError) {
            return Center(
                child: Text('The bandplan could not be loaded.', style: TextStyle(color: p.textSecondary)));
          }
          final r = snap.data;
          if (r == null) return Center(child: CircularProgressIndicator(color: p.textDim));
          _applyInitialBand(r);
          return _body(r);
        },
      ),
      ),
    );
  }

  Widget _body(ResolvedBandplan r) {
    final p = _p;
    final v = r.view;
    final avail = v.availableBands;
    final others = [for (final b in r.plan.bands) if (!v.available(b)) b];
    _order = [for (final b in avail) b.id, if (_showAll) for (final b in others) b.id];
    return KeyedSubtree(key: _listKey, child: ListView(
      key: const ValueKey('bandplanList'),
      controller: _scroll,
      padding: EdgeInsets.fromLTRB(12, 4, 12, 32 + MediaQuery.paddingOf(context).bottom),
      children: [
        KeyHintsBar('↓ ↑ / j k band · Enter open · l h open / close · r region · a all bands · / frequency · s settings · Esc close',
            dayMode: widget.dayMode),
        InkWell(
          key: const ValueKey('bandplanHeader'),
          onTap: _settings,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${r.reason} · ${v.licenceLabel}',
                  key: const ValueKey('bandplanReason'),
                  style: TextStyle(fontSize: 13, color: p.textSecondary, height: 1.3)),
              Text('${r.plan.title} · modes: ${_modes(v.config.modes)}',
                  style: TextStyle(fontSize: 12, color: p.textDim, height: 1.3)),
              if (r.fallback != null)
                Text(r.fallback!,
                    key: const ValueKey('bandplanFallback'), style: TextStyle(fontSize: 12, color: p.stale)),
            ]),
          ),
        ),
        _lookupField(),
        if (_query.text.trim().isNotEmpty)
          _LookupResult(lookup: v.lookup(_query.text), view: v, dayMode: widget.dayMode),
        _heading(p, 'Your bands'),
        if (avail.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text('No bands selected — choose them in the settings (gear).',
                style: TextStyle(color: p.textSecondary)),
          ),
        for (final b in avail) ..._bandRows(b, v, true),
        if (others.isNotEmpty)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const ValueKey('bandplanShowAll'),
              style: TextButton.styleFrom(overlayColor: p.rippleMuted, minimumSize: const Size(48, 48)),
              onPressed: () => setState(() => _showAll = !_showAll),
              icon: Icon(_showAll ? Icons.expand_less : Icons.expand_more, color: p.textSecondary),
              label: Text(_showAll ? 'Hide other bands' : 'Show all bands (${others.length} more)',
                  style: TextStyle(color: p.textSecondary)),
            ),
          ),
        if (_showAll) for (final b in others) ..._bandRows(b, v, false),
        if (r.plan.generalNotes.isNotEmpty) ...[
          _heading(p, 'Notes'),
          for (final n in r.plan.generalNotes)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Text.rich(
                  TextSpan(children: bandplanRich(n, TextStyle(fontSize: 13, color: p.textSecondary, height: 1.35), p))),
            ),
        ],
        _heading(p, 'Source'),
        Text(r.plan.disclaimer, style: TextStyle(fontSize: 12, color: p.stale, height: 1.35)),
        const SizedBox(height: 6),
        Text('${r.plan.source}\n${r.plan.attribution}',
            style: TextStyle(fontSize: 11, color: p.textDim, height: 1.35)),
      ],
    ));
  }

  static String _modes(Set<BandMode> m) =>
      m.isEmpty ? 'none' : [for (final x in BandMode.values) if (m.contains(x)) x.label].join(', ');

  Widget _lookupField() {
    final p = _p;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: TextField(
        key: const ValueKey('bandplanLookup'),
        controller: _query,
        focusNode: _lookupFocus,
        onSubmitted: (_) => _submitLookup(),
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,kKmMgGhHzZ ]'))],
        style: TextStyle(color: p.textPrimary, fontSize: 18),
        cursorColor: p.textPrimary,
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          isDense: true,
          filled: true,
          fillColor: p.tileBg,
          prefixIcon: Icon(Icons.search, color: p.textDim),
          suffixIcon: _query.text.isEmpty
              ? null
              : IconButton(
                  key: const ValueKey('bandplanLookupClear'),
                  tooltip: 'Clear',
                  icon: Icon(Icons.close, color: p.textDim),
                  onPressed: () => setState(_query.clear),
                ),
          hintText: 'Frequency: 14.074, 7074, 145.500',
          hintStyle: TextStyle(color: p.textDim, fontSize: 15),
          enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: p.border)),
          focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: p.textDim)),
        ),
      ),
    );
  }

  List<Widget> _bandRows(Band b, BandplanView v, bool available) {
    final p = _p;
    final open = _open.contains(b.id);
    final quick = v.quickCentres(b);
    final emg = v.emergencyCentres(b);
    final dim = available ? null : p.textDim;
    final row = InkWell(
        key: ValueKey('bandRow_${b.id}'),
        focusNode: _rowNode(b.id),
        onTap: () => setState(() => open ? _open.remove(b.id) : _open.add(b.id)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 52),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.divider))),
            child: Row(children: [
              SizedBox(
                width: 64,
                child: Text(b.name,
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: dim ?? p.textPrimary)),
              ),
              Expanded(
                child: Wrap(spacing: 12, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text('${BandSegmentBarPainter.label(b, b.fromHz)}–${BandSegmentBarPainter.label(b, b.toHz)} ${b.unit}',
                      key: ValueKey('bandRange_${b.id}'),
                      style: TextStyle(
                          fontSize: 13,
                          color: dim ?? p.textSecondary,
                          fontFeatures: const [FontFeature.tabularFigures()])),
                  for (final c in quick) _centre(c, p, widget.dayMode, size: 14, color: dim),
                  for (final (i, c) in emg.indexed)
                    _EmcomTag(key: ValueKey('bandQuickEmcom_${b.id}_$i'), text: c.text, dayMode: widget.dayMode),
                  if (!available) Text('not in your licence', style: TextStyle(fontSize: 12, color: p.textFaint)),
                ]),
              ),
              Icon(open ? Icons.expand_less : Icons.expand_more, color: p.textDim),
            ]),
          ),
        ),
      );
    return [
      if (b.id == widget.initialBand) KeyedSubtree(key: _initialRow, child: row) else row,
      if (open)
        KeyedSubtree(
          key: _detailKeys.putIfAbsent(b.id, GlobalKey.new),
          child: _BandDetail(key: ValueKey('bandDetail_${b.id}'), band: b, view: v, dayMode: widget.dayMode),
        ),
    ];
  }
}

/// EMCOM centre tag. Day: solid emergency-red tag with black text. Night: kN0
/// text + 1.5 px kN0 outline on the dim card fill, so it stays the most
/// prominent item without a large full-brightness block ([Palette.emergencyTagFill]).
class _EmcomTag extends StatelessWidget {
  final String text;
  final bool dayMode;
  const _EmcomTag({super.key, required this.text, required this.dayMode});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final fg = p.emergencyTagText;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
          color: p.emergencyTagFill,
          border: Border.all(color: p.emergencyTagBorder, width: 1.5),
          borderRadius: BorderRadius.circular(3)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.warning_amber_rounded, size: 14, color: fg),
        const SizedBox(width: 3),
        Flexible(
          child: Text(text, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: fg)),
        ),
      ]),
    );
  }
}

class _LookupResult extends StatelessWidget {
  final FrequencyLookup lookup;
  final BandplanView view;
  final bool dayMode;
  const _LookupResult({required this.lookup, required this.view, required this.dayMode});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final l = lookup;
    final body = TextStyle(fontSize: 14, color: p.textSecondary, height: 1.35);
    Widget verdict(bool ok, String t) => Padding(
          key: const ValueKey('bandplanVerdict'),
          padding: const EdgeInsets.only(top: 4),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(ok ? Icons.check_circle_outline : Icons.block, size: 18, color: ok ? p.gps : p.stale),
            const SizedBox(width: 6),
            Expanded(
                child: Text(t,
                    style: TextStyle(fontSize: 14, color: ok ? p.gps : p.stale, fontWeight: FontWeight.w600))),
          ]),
        );
    final children = <Widget>[];
    final hz = l.hz;
    final b = l.band;
    if (hz == null) {
      children.add(Text('Type a frequency in kHz or MHz (or add k / M / G).', style: body));
    } else if (b == null) {
      final n = l.nearestBand;
      final unit = hz < 30000000 ? 'kHz' : 'MHz';
      children.add(Text('${formatFrequency(hz, unit)} — outside the amateur bands',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: p.textPrimary)));
      if (n != null) children.add(Text('Nearest: ${n.name} (${_range(n, n.fromHz, n.toHz)} ${n.unit})', style: body));
      children.add(verdict(false, 'Not an amateur frequency'));
    } else {
      final s = l.segment;
      children.add(Text('${b.format(hz)} · ${b.name}',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: p.textPrimary)));
      if (s != null) {
        final type = view.plan.types[s.type]?.label ?? s.type;
        children.add(Text.rich(TextSpan(children: [
          TextSpan(text: '${_range(b, s.fromHz, s.toHz)} · $type · ', style: body),
          ...bandplanRich(s.desc, body, p),
        ])));
        children.add(Text('Modes: ${[for (final m in BandMode.values) if (s.modes.contains(m)) m.label].join(', ')}',
            style: TextStyle(fontSize: 12, color: p.textDim)));
      } else {
        children.add(Text(b.segments.isEmpty ? 'No segment detail for this band — see the notes.' : 'Between segments.',
            style: body));
      }
      final range = l.licenceRange;
      if (range != null) {
        children.add(Text('${view.licenceLabel}: ${_range(b, range.fromHz, range.toHz)} ${range.use}',
            style: TextStyle(fontSize: 12, color: p.textDim)));
      }
      final why = <String>[];
      if (!l.inLicence) why.add('not in your licence');
      if (s != null && l.usableModes.isEmpty) why.add('none of your modes');
      if (l.ok) {
        children.add(verdict(true,
            'OK for you: ${[for (final m in l.usableModes) m.label].join(', ')}${l.power == null ? '' : ' · ${l.power}'}'));
      } else {
        children.add(verdict(false, why.isEmpty ? 'Check the band notes' : 'Not for you: ${why.join(', ')}'));
      }
      if (l.nearby.isNotEmpty) {
        children.add(Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Wrap(spacing: 10, runSpacing: 4, children: [for (final c in l.nearby) _centre(c, p, dayMode)]),
        ));
      }
      if (l.alternatives.isNotEmpty) {
        children.add(Text('Also could be: ${l.alternatives.map((a) => a.name).join(', ')}',
            style: TextStyle(fontSize: 12, color: p.textDim)));
      }
    }
    return Container(
      key: const ValueKey('bandplanLookupResult'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration:
          BoxDecoration(color: p.cardBg, border: Border.all(color: p.border), borderRadius: BorderRadius.circular(6)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
    );
  }
}

class _BandDetail extends StatelessWidget {
  final Band band;
  final BandplanView view;
  final bool dayMode;
  const _BandDetail({super.key, required this.band, required this.view, required this.dayMode});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final b = band;
    final g = view.grant(b);
    final power = g?.power;
    final small = TextStyle(fontSize: 13, color: p.textSecondary, height: 1.35);
    return Container(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 12),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.divider))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('${_range(b, b.fromHz, b.toHz)} ${b.unit}${power == null ? '' : ' · $power'}',
            style: TextStyle(fontSize: 14, color: p.textPrimary, fontWeight: FontWeight.w600)),
        if (b.info.isNotEmpty) Text(b.info, style: TextStyle(fontSize: 12, color: p.textDim)),
        if (g != null && g.ranges.isNotEmpty)
          Text(
              '${view.licenceLabel}: ${g.ranges.map((r) => '${_range(b, r.fromHz, r.toHz)} ${r.use}').join(' · ')}',
              key: ValueKey('bandLicence_${b.id}'),
              style: TextStyle(fontSize: 12, color: p.textSecondary, height: 1.3)),
        if (b.segments.isNotEmpty) ...[
          const SizedBox(height: 8),
          SizedBox(
            height: BandSegmentBarPainter.height,
            width: double.infinity,
            child: CustomPaint(
                key: ValueKey('bandBar_${b.id}'),
                painter: BandSegmentBarPainter(
                    band: b, view: view, dayMode: dayMode, textStyle: DefaultTextStyle.of(context).style)),
          ),
          const SizedBox(height: 6),
          for (final (i, s) in b.segments.indexed) _segment(p, i, s),
        ],
        const SizedBox(height: 6),
        Wrap(spacing: 10, runSpacing: 6, children: [
          for (final (i, c) in b.centres.indexed)
            if (c.visibleFor(view.config.modes))
              _centre(c, p, dayMode, key: ValueKey(c.emergency ? 'bandEmcom_${b.id}_$i' : 'bandCentre_${b.id}_$i')),
        ]),
        if (b.notes != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text.rich(TextSpan(children: bandplanRich(b.notes!, small, p))),
          ),
      ]),
    );
  }

  Widget _segment(Palette p, int i, BandSegment s) {
    final ok = view.usable(s);
    final base = TextStyle(fontSize: 13, color: ok ? p.textSecondary : p.textFaint, height: 1.3);
    return Padding(
      key: ValueKey('bandSeg_${band.id}_$i'),
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
          width: 10,
          height: 10,
          margin: const EdgeInsets.only(top: 3, right: 6),
          color: p.bandSegment(s.type).withValues(alpha: ok ? 1 : 0.3),
        ),
        SizedBox(
            width: 118,
            child: Text(_range(band, s.fromHz, s.toHz),
                style: base.copyWith(
                    color: ok ? p.textPrimary : p.textFaint, fontFeatures: const [FontFeature.tabularFigures()]))),
        Expanded(child: Text.rich(TextSpan(children: bandplanRich(s.desc, base, p)))),
      ]),
    );
  }
}

/// The band as a horizontal bar of its segments. Day: one hue per type.
/// Night: pure red — types differ by brightness, and repeaters / satellites /
/// beacons / special segments are hatched (black lines); segments none of
/// your modes fit are drawn faint.
class BandSegmentBarPainter extends CustomPainter {
  final Band band;
  final BandplanView view;
  final bool dayMode;

  /// The surrounding text style (font family); labels set size and colour.
  final TextStyle? textStyle;
  BandSegmentBarPainter({required this.band, required this.view, required this.dayMode, this.textStyle});

  static const hatched = {'rep', 'sat', 'bcn', 'x'};

  /// Bar plus [rows] staggered rows of boundary labels underneath.
  static const barHeight = 20.0;
  static const labelRow = 15.0;
  static const rows = 3;
  static const height = barHeight + 4 + rows * labelRow;

  /// Short boundary label: kHz bands as whole kHz ("14070"), MHz bands with
  /// only the decimals needed ("144", "144.15", "145.5935").
  static String label(Band b, int hz) {
    if (b.unit == 'kHz') return _bare(b, hz);
    var s = (hz / 1000000).toStringAsFixed(6);
    s = s.replaceFirst(RegExp(r'0+$'), '');
    return s.endsWith('.') ? s.substring(0, s.length - 1) : s;
  }

  /// Boundaries to label (band edges first so they always win) and where:
  /// each label goes in the first of the [rows] rows where it doesn't overlap
  /// a label already placed; skipped when neither fits (the segment list
  /// below the bar has every range).
  static List<({int hz, double x, int row, double width})> layoutLabels(
      Band b, double width, double Function(String) measure) {
    final span = (b.toHz - b.fromHz).toDouble();
    double xOf(int hz) => (hz - b.fromHz) / span * width;
    final inner = <int>{for (final s in b.segments) ...[s.fromHz, s.toHz]}..removeAll([b.fromHz, b.toHz]);
    final order = [b.fromHz, b.toHz, ...inner.toList()..sort()];
    final placed = <({int hz, double x, int row, double width})>[];
    const gap = 6.0;
    for (final hz in order) {
      final w = measure(label(b, hz));
      // Centred on the tick, clamped inside the bar.
      final left = (xOf(hz) - w / 2).clamp(0.0, (width - w).clamp(0.0, double.infinity)).toDouble();
      for (var row = 0; row < rows; row++) {
        final clash = placed.any((o) => o.row == row && left < o.x + o.width + gap && o.x < left + w + gap);
        if (!clash) {
          placed.add((hz: hz, x: left, row: row, width: w));
          break;
        }
      }
    }
    return placed;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final p = Palette.of(dayMode);
    final span = (band.toHz - band.fromHz).toDouble();
    final fill = Paint();
    final line = Paint()
      ..color = Colors.black
      ..strokeWidth = 1.5;
    final bar = Size(size.width, barHeight);
    canvas.drawRect(Offset.zero & bar, Paint()..color = p.tileBg);
    for (final s in band.segments) {
      final x0 = (s.fromHz - band.fromHz) / span * size.width;
      final x1 = (s.toHz - band.fromHz) / span * size.width;
      final r = Rect.fromLTRB(x0, 0, x1 < x0 + 1 ? x0 + 1 : x1, barHeight);
      fill.color = p.bandSegment(s.type).withValues(alpha: view.usable(s) ? 1 : 0.3);
      canvas.drawRect(r, fill);
      if (hatched.contains(s.type) && r.width > 3) {
        canvas.save();
        canvas.clipRect(r);
        for (var x = r.left - barHeight; x < r.right; x += 6) {
          canvas.drawLine(Offset(x, barHeight), Offset(x + barHeight, 0), line);
        }
        canvas.restore();
      }
      canvas.drawLine(Offset(x0, 0), Offset(x0, barHeight), line);
    }
    canvas.drawRect(
        Offset.zero & bar,
        Paint()
          ..color = p.border
          ..style = PaintingStyle.stroke);
    // Boundary labels with a tick from the bar down to each.
    final style = (textStyle ?? const TextStyle())
        .copyWith(fontSize: 11, height: 1.2, color: p.textSecondary, fontFeatures: const [FontFeature.tabularFigures()]);
    TextPainter tp(String t) => TextPainter(text: TextSpan(text: t, style: style), textDirection: TextDirection.ltr)..layout();
    final tick = Paint()
      ..color = p.textDim
      ..strokeWidth = 1;
    for (final l in layoutLabels(band, size.width, (t) => tp(t).width)) {
      final tx = ((l.hz - band.fromHz) / span * size.width).clamp(0.5, size.width - 0.5).toDouble();
      final top = barHeight + 4 + l.row * labelRow;
      canvas.drawLine(Offset(tx, barHeight), Offset(tx, barHeight + 3), tick);
      tp(label(band, l.hz)).paint(canvas, Offset(l.x, top));
    }
  }

  @override
  bool shouldRepaint(BandSegmentBarPainter old) =>
      old.band != band || old.dayMode != dayMode || old.view.config != view.config;
}

// ── Settings screen ─────────────────────────────────────────────────────────

class BandplanSettingsScreen extends StatefulWidget {
  final bool dayMode;
  final double? lat;
  final double? lon;
  final String from;
  final BandplanService? service;
  const BandplanSettingsScreen(
      {super.key, required this.dayMode, this.lat, this.lon, this.from = 'your position', this.service});

  @override
  State<BandplanSettingsScreen> createState() => _BandplanSettingsScreenState();
}

class _BandplanSettingsScreenState extends State<BandplanSettingsScreen> {
  BandplanService get _svc => widget.service ?? BandplanService.instance;
  Palette get _p => Palette.of(widget.dayMode);
  late Future<(BandplanIndex, ResolvedBandplan)> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
    _svc.config.addListener(_onConfig);
  }

  Future<(BandplanIndex, ResolvedBandplan)> _load() async =>
      (await _svc.index(), await _svc.resolve(lat: widget.lat, lon: widget.lon, from: widget.from));

  void _onConfig() {
    if (mounted) setState(() { _future = _load(); });
  }

  @override
  void dispose() {
    _svc.config.removeListener(_onConfig);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = _p;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: _appBar(p, 'Bandplan settings'),
      body: FutureBuilder<(BandplanIndex, ResolvedBandplan)>(
        future: _future,
        builder: (_, snap) {
          if (snap.hasError) {
            return Center(
                child: Text('The bandplan could not be loaded.', style: TextStyle(color: p.textSecondary)));
          }
          final d = snap.data;
          if (d == null) return Center(child: CircularProgressIndicator(color: p.textDim));
          return _body(d.$1, d.$2);
        },
      ),
    );
  }

  Widget _radio(String key, bool on, String title, String? sub, VoidCallback onTap) {
    final p = _p;
    return InkWell(
      key: ValueKey(key),
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Row(children: [
          Icon(on ? Icons.radio_button_checked : Icons.radio_button_unchecked,
              size: 20, color: on ? p.textPrimary : p.textDim),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title, style: TextStyle(fontSize: 15, color: p.textPrimary)),
                if (sub != null) Text(sub, style: TextStyle(fontSize: 12, color: p.textDim, height: 1.3)),
              ]),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _chip(String key, String label, bool on, ValueChanged<bool> onChanged, {String? tooltip}) {
    final p = _p;
    final chip = FilterChip(
      key: ValueKey(key),
      label: Text(label),
      selected: on,
      onSelected: onChanged,
      showCheckmark: true,
      checkmarkColor: p.textPrimary,
      selectedColor: p.tileBg,
      backgroundColor: Colors.black,
      surfaceTintColor: Colors.transparent,
      side: BorderSide(color: on ? p.textSecondary : p.border),
      labelStyle: TextStyle(color: on ? p.textPrimary : p.textDim, fontWeight: on ? FontWeight.w600 : null),
      materialTapTargetSize: MaterialTapTargetSize.padded,
    );
    return tooltip == null ? chip : Tooltip(message: tooltip, child: chip);
  }

  Widget _body(BandplanIndex idx, ResolvedBandplan r) {
    final p = _p;
    final c = _svc.config.value;
    final v = r.view;
    final planId = r.plan.id;
    String? missing(int n) => idx.forRegion(n) == null ? 'Not available yet — the Region 1 plan is used' : null;
    final auto = resolveRegion(c.copyWith(region: 0), lat: widget.lat, lon: widget.lon, from: widget.from);
    return ListView(
      padding: EdgeInsets.fromLTRB(16, 4, 16, 32 + MediaQuery.paddingOf(context).bottom),
      children: [
        _heading(p, 'Region'),
        Text('Showing: ${r.plan.title}${r.fallback == null ? '' : ' — ${r.fallback}'}',
            key: const ValueKey('bandplanShowing'),
            style: TextStyle(fontSize: 12, color: r.fallback == null ? p.textDim : p.stale, height: 1.35)),
        _radio('bandplanRegion_0', c.region == 0, 'Automatic',
            '${auto.reason}${missing(auto.region) == null ? '' : ' · ${missing(auto.region)}'}',
            () => _svc.setConfig(c.copyWith(region: 0))),
        for (final n in const [1, 2, 3])
          _radio('bandplanRegion_$n', c.region == n, 'Region $n — ${_regionName(n)}', missing(n),
              () => _svc.setConfig(c.copyWith(region: n, lastRegion: n))),
        Text('The automatic region follows the ITU lines; near borders it can be wrong — pick it by hand.',
            style: TextStyle(fontSize: 12, color: p.textFaint, height: 1.35)),
        _heading(p, 'Licence (${r.plan.title})'),
        for (final l in r.plan.licences)
          _radio('bandplanLicence_${l.id}', v.licence == l.id, l.label, l.note,
              () => _svc.setConfig(c.withLicence(planId, l.id))),
        _radio('bandplanLicence_all', v.isAll, 'All bands', 'Every band of the plan; no power shown.',
            () => _svc.setConfig(c.withLicence(planId, BandplanConfig.all))),
        _radio('bandplanLicence_custom', v.isCustom, 'Custom', 'Pick the bands below; no power shown.',
            () => _svc.setConfig(c
                .withLicence(planId, BandplanConfig.custom)
                .copyWith(customBands: {...c.customBands, for (final b in v.availableBands) b.id}))),
        _heading(p, 'Available bands'),
        Text('Tap a band to switch to Custom and change it.', style: TextStyle(fontSize: 12, color: p.textDim)),
        const SizedBox(height: 6),
        Wrap(spacing: 6, runSpacing: 2, children: [
          for (final b in r.plan.bands)
            _chip('bandplanBand_${b.id}', b.name, v.available(b), (on) {
              final set = v.isCustom ? {...c.customBands} : {for (final x in v.availableBands) x.id};
              on ? set.add(b.id) : set.remove(b.id);
              _svc.setConfig(c.withLicence(planId, BandplanConfig.custom).copyWith(customBands: set));
            }),
        ]),
        _heading(p, 'Your modes'),
        Text('Segments and centres for other modes are dimmed or hidden. Emergency centres are always shown.',
            style: TextStyle(fontSize: 12, color: p.textDim, height: 1.35)),
        const SizedBox(height: 6),
        Wrap(spacing: 6, runSpacing: 2, children: [
          for (final m in BandMode.values)
            _chip('bandplanMode_${m.id}', m.label, c.modes.contains(m), (on) {
              final set = {...c.modes};
              on ? set.add(m) : set.remove(m);
              _svc.setConfig(c.copyWith(modes: set));
            }, tooltip: m.hint),
        ]),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const ValueKey('bandplanDefaults'),
            style: TextButton.styleFrom(overlayColor: p.rippleMuted, minimumSize: const Size(48, 48)),
            onPressed: () => _svc.setConfig(BandplanConfig.defaults.copyWith(lastRegion: c.lastRegion)),
            icon: Icon(Icons.restart_alt, color: p.textSecondary),
            label: Text('Defaults', style: TextStyle(color: p.textSecondary)),
          ),
        ),
      ],
    );
  }

  static String _regionName(int n) => switch (n) {
        1 => 'Europe, Africa, Middle East, former USSR',
        2 => 'the Americas',
        _ => 'Asia-Pacific',
      };
}

/// One-line summary of the settings for Settings tiles.
String bandplanSummary(BandplanConfig c) {
  final region = c.region == 0 ? 'Region: automatic' : 'Region ${c.region}';
  final m = c.modes.length;
  return '$region · $m mode${m == 1 ? '' : 's'}';
}
