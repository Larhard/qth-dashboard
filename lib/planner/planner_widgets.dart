/// Planner building blocks: category chips, legend, search box, POI details,
/// add-mode banner and the waypoint side panel (+ its dialogs).
library;

import 'package:flutter/material.dart';

import '../models/poi_category.dart';
import '../models/waypoint.dart';
import '../theme/palette.dart';
import '../utils/coordinate_utils.dart' show formatLat, formatLon, maidenhead;
import 'planner_controller.dart';
import 'planner_search.dart';

// ── Category chips (multi-select) ───────────────────────────────────────────

class CategoryChips extends StatelessWidget {
  final PlannerController controller;
  const CategoryChips({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final p = Palette.of(c.dayMode);
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        children: [
          for (final (i, cat) in c.categories.indexed)
            Tooltip(
              message: '${c.isEmpty(cat) ? '${cat.label} — no data in this build' : cat.label}'
                  '${i < 9 ? ' (${i + 1})' : ''}',
              child: FilterChip(
                key: ValueKey('chip_${cat.id}'),
                selected: c.isEnabled(cat),
                onSelected: (on) => c.setEnabled(cat, on),
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 2),
                labelPadding: const EdgeInsets.symmetric(horizontal: 4),
                backgroundColor: Colors.black,
                selectedColor: p.poi(cat).withValues(alpha: 0.22),
                side: BorderSide(color: c.isEnabled(cat) ? p.poi(cat) : p.border),
                avatar: c.isLoading(cat)
                    ? SizedBox.square(
                        dimension: 10, child: CircularProgressIndicator(strokeWidth: 1.5, color: p.poi(cat)))
                    : _Dot(color: p.poi(cat), hollow: !c.isEnabled(cat)),
                label: Row(mainAxisSize: MainAxisSize.min, children: [
                  // The key that toggles it (1–9). A RichText, so the chip's
                  // own text stays exactly the tag.
                  if (i < 9) ...[
                    RichText(
                        key: ValueKey('chip_key_${cat.id}'),
                        text: TextSpan(
                            text: '${i + 1}',
                            style: TextStyle(fontSize: 10, color: p.textFaint, fontFamily: 'monospace'))),
                    const SizedBox(width: 4),
                  ],
                  Text(cat.tag,
                      style: TextStyle(
                          fontSize: 12,
                          color: c.isEnabled(cat) ? p.textPrimary : p.textDim,
                          decoration: c.isEmpty(cat) ? TextDecoration.lineThrough : null)),
                ]),
              ),
            ),
        ],
      ),
    );
  }
}

// ── Programs button + sheet (phone / short-window layout) ───────────────────

/// "Programs (N on)": stands in for the category chips on a small window;
/// opens [showProgramsSheet].
class ProgramsButton extends StatelessWidget {
  final PlannerController controller;

  /// Drawn over the map (a filled background so it reads on any tiles).
  final bool overlay;
  const ProgramsButton({super.key, required this.controller, this.overlay = false});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final p = Palette.of(c.dayMode);
    final n = c.categories.where(c.isEnabled).length;
    return TextButton.icon(
      key: const ValueKey('planner_programs_button'),
      style: TextButton.styleFrom(
        foregroundColor: p.textPrimary,
        backgroundColor: overlay ? p.sheetBg.withValues(alpha: 0.92) : null,
        minimumSize: const Size(48, 48),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        shape: RoundedRectangleBorder(side: BorderSide(color: p.border), borderRadius: BorderRadius.circular(8)),
      ),
      onPressed: () => showProgramsSheet(context, controller: c),
      icon: c.anyLoading
          ? SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 1.5, color: p.textSecondary))
          : Icon(Icons.layers, size: 20, color: p.textSecondary),
      label: Text('Programs ($n on)', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14)),
    );
  }
}

/// Bottom sheet with one 48 dp row per program (a tap toggles it), All /
/// None, and a filter field (never focused by itself, so no on-screen
/// keyboard pops up) — the touch version of the chips and the `p` picker.
Future<void> showProgramsSheet(BuildContext context, {required PlannerController controller}) {
  final p = Palette.of(controller.dayMode);
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: p.sheetBg,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: BoxConstraints(maxWidth: 600, maxHeight: MediaQuery.sizeOf(context).height * 0.85),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
    builder: (_) => ProgramsSheet(controller: controller),
  );
}

class ProgramsSheet extends StatefulWidget {
  final PlannerController controller;
  const ProgramsSheet({super.key, required this.controller});

  @override
  State<ProgramsSheet> createState() => _ProgramsSheetState();
}

class _ProgramsSheetState extends State<ProgramsSheet> {
  final _filter = TextEditingController();

  @override
  void dispose() {
    _filter.dispose();
    super.dispose();
  }

  List<PoiCategory> _shown(PlannerController c) {
    final q = _filter.text.trim().toLowerCase();
    if (q.isEmpty) return c.categories;
    return [
      for (final cat in c.categories)
        if (cat.tag.toLowerCase().contains(q) || cat.label.toLowerCase().contains(q) || cat.id.contains(q)) cat,
    ];
  }

  void _setAll(PlannerController c, List<PoiCategory> cats, bool on) {
    for (final cat in cats) {
      c.setEnabled(cat, on);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final c = widget.controller;
        final p = Palette.of(c.dayMode);
        final shown = _shown(c);
        final inset = MediaQuery.viewInsetsOf(context).bottom; // on-screen keyboard
        return Padding(
          padding: EdgeInsets.only(bottom: inset),
          child: Column(key: const ValueKey('planner_programs_sheet'), mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 4, 0),
              child: Row(children: [
                Expanded(
                  child: Text('Programs on the map',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: p.textPrimary, fontSize: 16, fontWeight: FontWeight.w600)),
                ),
                TextButton(
                  key: const ValueKey('programs_all'),
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  onPressed: () => _setAll(c, shown, true),
                  child: const Text('All'),
                ),
                TextButton(
                  key: const ValueKey('programs_none'),
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  onPressed: () => _setAll(c, shown, false),
                  child: const Text('None'),
                ),
                IconButton(
                  key: const ValueKey('programs_close'),
                  tooltip: 'Close',
                  icon: Icon(Icons.close, color: p.textSecondary),
                  onPressed: () => Navigator.pop(context),
                ),
              ]),
            ),
            if (c.categories.length > 8)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  key: const ValueKey('programs_filter'),
                  controller: _filter,
                  style: TextStyle(color: p.textPrimary, fontSize: 14),
                  decoration: InputDecoration(
                    hintText: 'Filter — SOTA, parks, islands…',
                    prefixIcon: Icon(Icons.search, color: p.textDim, size: 20),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            Divider(height: 1, color: p.divider),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: shown.length,
                itemBuilder: (_, i) => _row(c, p, shown[i]),
              ),
            ),
          ]),
        );
      },
    );
  }

  Widget _row(PlannerController c, Palette p, PoiCategory cat) {
    final on = c.isEnabled(cat);
    final empty = c.isEmpty(cat);
    return InkWell(
      key: ValueKey('programs_row_${cat.id}'),
      onTap: () => c.setEnabled(cat, !on),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Row(children: [
            c.isLoading(cat)
                ? SizedBox.square(dimension: 10, child: CircularProgressIndicator(strokeWidth: 1.5, color: p.poi(cat)))
                : _Dot(color: p.poi(cat), hollow: !on),
            const SizedBox(width: 12),
            SizedBox(
              width: 64,
              child: Text(cat.tag,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: on ? p.textPrimary : p.textDim,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      decoration: empty ? TextDecoration.lineThrough : null)),
            ),
            Expanded(
              child: Text(empty ? '${cat.label} — no data in this build' : cat.label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: on ? p.textPrimary : p.textSecondary, fontSize: 13)),
            ),
            const SizedBox(width: 8),
            Icon(on ? Icons.check_box : Icons.check_box_outline_blank, size: 22, color: on ? p.poi(cat) : p.textDim),
          ]),
        ),
      ),
    );
  }
}

class _Dot extends StatelessWidget {
  final Color color;
  final bool hollow;
  const _Dot({required this.color, this.hollow = false});

  @override
  Widget build(BuildContext context) => Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: hollow ? null : color,
          border: Border.all(color: color, width: 1.5),
        ),
      );
}

// ── Legend ───────────────────────────────────────────────────────────────────

/// Compact legend of what's on the map: colour, tag, number of points shown
/// (loaded minus those the activation filter hides, see [hiddenCount]).
class MapLegend extends StatelessWidget {
  final PlannerController controller;

  /// POIs of a category hidden by the activation filter (default none).
  final int Function(PoiCategory)? hiddenCount;

  /// At most this many rows (a short map): the rest as "+N more".
  final int? maxRows;
  const MapLegend({super.key, required this.controller, this.hiddenCount, this.maxRows});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final p = Palette.of(c.dayMode);
    final cats = [for (final cat in c.categories) if (c.isEnabled(cat)) cat];
    if (cats.isEmpty) return const SizedBox.shrink();
    final max = maxRows;
    final more = max != null && cats.length > max ? cats.length - (max < 2 ? 1 : max - 1) : 0;
    final rows = more > 0 ? cats.sublist(0, cats.length - more) : cats;
    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: p.sheetBg.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: p.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final cat in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 1),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  _Dot(color: p.poi(cat)),
                  const SizedBox(width: 6),
                  SizedBox(
                      width: 44,
                      child: Text(cat.tag,
                          maxLines: 1, softWrap: false, style: TextStyle(color: p.textPrimary, fontSize: 11))),
                  Text(
                    c.isLoading(cat)
                        ? 'loading…'
                        : c.isEmpty(cat)
                            ? 'no data'
                            : _shown(c.pointCount(cat), hiddenCount?.call(cat) ?? 0),
                    maxLines: 1,
                    style: TextStyle(color: p.textDim, fontSize: 11),
                  ),
                ]),
              ),
            if (more > 0)
              Text('+$more more', key: const ValueKey('legend_more'), style: TextStyle(color: p.textDim, fontSize: 11)),
          ],
        ),
      ),
    );
  }

  static String _shown(int total, int hidden) {
    if (hidden <= 0) return _count(total);
    final shown = total - hidden;
    return '${_count(shown < 0 ? 0 : shown)} (${_count(hidden)} hidden)';
  }

  static String _count(int n) {
    final s = '$n';
    final b = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) b.write('\u202F'); // thin space
      b.write(s[i]);
    }
    return b.toString();
  }
}

// ── Search ───────────────────────────────────────────────────────────────────

/// Runs a search: reports each program as it is scanned ([onProgress]) and
/// stops (returning anything) once [cancelled] says so.
typedef PlannerSearchRunner = Future<List<SearchResult>> Function(String query,
    {void Function(SearchProgress progress)? onProgress, bool Function()? cancelled});

class PlannerSearchBox extends StatefulWidget {
  final bool dayMode;
  final PlannerSearchRunner onSearch;
  final ValueChanged<SearchResult> onPick;

  /// The box got the keyboard: a search is likely (the planner builds the
  /// search keys meanwhile).
  final VoidCallback? onWarmUp;

  /// A query was submitted (the planner puts it in the address).
  final ValueChanged<String>? onQuery;

  /// The box was cleared.
  final VoidCallback? onCleared;

  /// A result was selected with n / N (the planner centres it).
  final ValueChanged<SearchResult>? onSelect;

  /// A query was submitted with Enter (the planner hands the keyboard back
  /// to the map, so n / N step through the results).
  final VoidCallback? onSubmitted;

  /// Phone layout: a shorter hint (no keyboard hints).
  final bool compact;

  /// The results list is at most this tall (a short map leaves less room).
  final double maxListHeight;
  const PlannerSearchBox(
      {super.key,
      required this.dayMode,
      required this.onSearch,
      required this.onPick,
      this.compact = false,
      this.maxListHeight = 340,
      this.onWarmUp,
      this.onQuery,
      this.onCleared,
      this.onSelect,
      this.onSubmitted});

  @override
  State<PlannerSearchBox> createState() => PlannerSearchBoxState();
}

class PlannerSearchBoxState extends State<PlannerSearchBox> {
  final _text = TextEditingController();
  final _focus = FocusNode(debugLabel: 'planner search');
  final _scroll = ScrollController();
  static const _rowHeight = 48.0;

  /// Shortest interval between two progress refreshes while searching.
  static const progressRefreshMs = 150;
  List<SearchResult>? _results;
  bool _busy = false;

  /// The running search (a newer one, a pick or a clear cancels it).
  int _gen = 0;

  /// While [_busy]: programs scanned of all, and what was found so far.
  int _done = 0, _total = 0;
  List<SearchResult> _partial = const [];
  final _sinceProgress = Stopwatch();

  /// The result selected with n / N (index into [_results]).
  int? _sel;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocus);
  }

  void _onFocus() {
    if (_focus.hasFocus) widget.onWarmUp?.call();
  }

  @override
  void dispose() {
    _gen++;
    _focus.removeListener(_onFocus);
    _text.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// The text in the box.
  String get text => _text.text;

  /// Nothing typed, no results listed.
  bool get isClear => _text.text.isEmpty && _results == null;

  /// Results are listed (n / N step through them).
  bool get hasResults => _results?.isNotEmpty ?? false;

  /// A result is selected (Enter opens it).
  bool get hasSelection => _sel != null && hasResults;

  /// `/`: the keyboard into the box, its text selected.
  void focus() {
    _focus.requestFocus();
    _text.selection = TextSelection(baseOffset: 0, extentOffset: _text.text.length);
  }

  /// n / N: selects the next / previous result ([delta] steps, wrapping)
  /// and reports it ([PlannerSearchBox.onSelect]).
  void step(int delta) {
    final r = _results;
    if (r == null || r.isEmpty) return;
    final i = _sel == null ? (delta > 0 ? delta - 1 : r.length + delta) : _sel! + delta;
    setState(() => _sel = i % r.length);
    // Keep the selected row in view.
    if (_scroll.hasClients) {
      final top = _sel! * _rowHeight, pos = _scroll.position;
      if (top < pos.pixels) {
        _scroll.jumpTo(top);
      } else if (top + _rowHeight > pos.pixels + pos.viewportDimension) {
        _scroll.jumpTo((top + _rowHeight - pos.viewportDimension).clamp(0.0, pos.maxScrollExtent));
      }
    }
    widget.onSelect?.call(r[_sel!]);
  }

  /// Enter on the map: opens the selected result (the list stays for n / N).
  void openSelected() {
    final r = _results, i = _sel;
    if (r == null || i == null || i >= r.length) return;
    widget.onPick(r[i]);
  }

  /// Esc on the map: empties the box and the results (and stops a search).
  void clear() {
    if (isClear && !_busy) return;
    _gen++;
    setState(() {
      _text.clear();
      _results = null;
      _sel = null;
      _busy = false;
    });
    widget.onCleared?.call();
  }

  /// Puts [q] in the box and searches it (from the address /search?q=…).
  Future<void> search(String q) {
    setState(() => _text.text = q);
    return _run(q);
  }

  Future<void> _submit(String q) {
    widget.onQuery?.call(q);
    widget.onSubmitted?.call();
    return _run(q);
  }

  /// Searches [q], cancelling a search still running. While it runs the box
  /// shows "Searching… N of M programs" and the results found so far —
  /// static text, refreshed at most every [progressRefreshMs]:
  /// a spinner would redraw the whole map every frame and slow the search.
  Future<void> _run(String q) async {
    final gen = ++_gen;
    bool stale() => !mounted || gen != _gen;
    _sinceProgress
      ..reset()
      ..start();
    setState(() {
      _busy = true;
      _done = 0;
      _total = 0;
      _partial = const [];
      _results = null;
      _sel = null;
    });
    void progress(SearchProgress p) {
      if (stale()) return;
      if (p.done < p.total && _sinceProgress.elapsedMilliseconds < progressRefreshMs) return;
      _sinceProgress.reset();
      setState(() {
        _done = p.done;
        _total = p.total;
        _partial = p.results();
      });
    }

    final List<SearchResult> r;
    try {
      r = await widget.onSearch(q, onProgress: progress, cancelled: stale);
    } finally {
      if (!stale()) setState(() => _busy = false);
    }
    if (stale()) return;
    if (r.length == 1) {
      widget.onPick(r.first);
      setState(() {
        _results = null;
        _sel = null;
      });
    } else {
      setState(() {
        _results = r;
        _sel = null;
      });
    }
  }

  void _pick(SearchResult r) {
    _gen++; // a search still running stops
    widget.onPick(r);
    setState(() {
      _busy = false;
      _results = null;
      _sel = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(widget.dayMode);
    // While searching: what was found so far (not selectable with n / N).
    final shown = _busy ? _partial : _results;
    final results = _results;
    return Material(
      color: Colors.transparent,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: p.sheetBg.withValues(alpha: 0.92),
            child: TextField(
              key: const ValueKey('planner_search'),
              controller: _text,
              focusNode: _focus,
              style: TextStyle(color: p.textPrimary, fontSize: 14),
              decoration: InputDecoration(
                hintText: widget.compact
                    ? 'Reference, name, lat lon, locator'
                    : 'Reference, name, lat lon or locator — Enter  ( / )',
                // Static while searching (see [_run]).
                prefixIcon: Icon(_busy ? Icons.hourglass_top : Icons.search, color: p.textDim, size: 20),
                suffixIcon: _text.text.isEmpty && results == null && !_busy
                    ? null
                    : IconButton(
                        tooltip: 'Clear',
                        icon: Icon(Icons.close, color: p.textDim, size: 18),
                        onPressed: clear,
                      ),
              ),
              textInputAction: TextInputAction.search,
              onChanged: (_) => setState(() {}),
              onSubmitted: _submit,
            ),
          ),
          if (_busy)
            Container(
              key: const ValueKey('planner_search_progress'),
              color: p.sheetBg.withValues(alpha: 0.96),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Text(
                  _total == 0 ? 'Searching…' : 'Searching… $_done of $_total programs',
                  style: TextStyle(color: p.textDim, fontSize: 12)),
            ),
          if (shown != null && (!_busy || shown.isNotEmpty))
            Container(
              constraints: BoxConstraints(maxHeight: widget.maxListHeight),
              decoration: BoxDecoration(
                color: p.sheetBg.withValues(alpha: 0.96),
                border: Border.all(color: p.border),
              ),
              child: shown.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(10),
                      child: Text('Nothing found in the enabled categories',
                          style: TextStyle(color: p.textDim, fontSize: 13)),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      shrinkWrap: true,
                      itemExtent: _rowHeight,
                      padding: EdgeInsets.zero,
                      itemCount: shown.length,
                      itemBuilder: (_, i) {
                        final r = shown[i];
                        final color = r.hit != null ? p.poi(r.hit!.category) : p.textSecondary;
                        return Material(
                          key: ValueKey('search_result_$i'),
                          color: i == _sel ? p.rippleMuted.withValues(alpha: 0.22) : Colors.transparent,
                          child: InkWell(
                          onTap: () => _pick(r),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            child: Row(children: [
                              Icon(
                                  switch (r.kind) {
                                    SearchKind.coordinates => Icons.place_outlined,
                                    SearchKind.locator => Icons.grid_on,
                                    SearchKind.poi => Icons.circle,
                                  },
                                  size: r.kind == SearchKind.poi ? 10 : 16,
                                  color: color),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Text(r.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(color: p.textPrimary, fontSize: 13)),
                                  Text(r.subtitle, style: TextStyle(color: p.textDim, fontSize: 11)),
                                ]),
                              ),
                            ]),
                          ),
                        ),
                        );
                      },
                    ),
            ),
        ],
      ),
    );
  }
}

// ── Add-mode banner ──────────────────────────────────────────────────────────

class AddModeBanner extends StatelessWidget {
  final bool dayMode;
  final VoidCallback onCancel;

  /// Phone layout: touch wording; the text may wrap.
  final bool compact;
  const AddModeBanner({super.key, required this.dayMode, required this.onCancel, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    return Material(
      color: p.sheetBg.withValues(alpha: 0.95),
      shape: RoundedRectangleBorder(side: BorderSide(color: p.nav), borderRadius: BorderRadius.circular(4)),
      child: Padding(
        padding: const EdgeInsets.only(left: 12),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.add_location_alt_outlined, color: p.nav, size: 18),
          const SizedBox(width: 8),
          Flexible(
            child: Text(compact ? 'Tap the map to place a waypoint' : 'Click the map to place a waypoint',
                style: TextStyle(color: p.textPrimary, fontSize: 13)),
          ),
          TextButton(
              style: compact ? TextButton.styleFrom(minimumSize: const Size(48, 48)) : null,
              onPressed: onCancel,
              child: Text(compact ? 'Cancel' : 'Cancel (Esc)')),
        ]),
      ),
    );
  }
}

// ── Waypoint panel ───────────────────────────────────────────────────────────

class WaypointPanel extends StatelessWidget {
  final PlannerController controller;
  final ValueChanged<Waypoint> onFlyTo;
  const WaypointPanel({super.key, required this.controller, required this.onFlyTo});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final p = Palette.of(c.dayMode);
    final wps = c.waypoints;
    final date = c.data.referenceDate;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
        child: Row(children: [
          Expanded(
            child: Text('Waypoints (${wps.length})',
                style: TextStyle(color: p.textPrimary, fontSize: 15, fontWeight: FontWeight.w600)),
          ),
          FilledButton.tonalIcon(
            key: const ValueKey('wpt_add'),
            style: FilledButton.styleFrom(
              backgroundColor: c.addMode ? p.nav.withValues(alpha: 0.35) : p.sheetBg,
              foregroundColor: p.textPrimary,
              visualDensity: VisualDensity.compact,
            ),
            onPressed: () => c.setAddMode(!c.addMode),
            icon: const Icon(Icons.add_location_alt_outlined, size: 18),
            label: Text(c.addMode ? 'Click map…' : 'Add'),
          ),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
        child: Text('Right-click or long-press the map to add. Drag ≡ to reorder.',
            style: TextStyle(color: p.textDim, fontSize: 11)),
      ),
      Divider(height: 1, color: p.divider),
      Expanded(
        child: wps.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text('No waypoints yet.\nOpen a GPX file or add points on the map.',
                      textAlign: TextAlign.center, style: TextStyle(color: p.textDim, fontSize: 13)),
                ),
              )
            : ReorderableListView.builder(
                buildDefaultDragHandles: false,
                itemCount: wps.length,
                onReorderItem: c.reorder,
                itemBuilder: (context, i) => _WaypointTile(
                  key: ValueKey(wps[i].id),
                  index: i,
                  w: wps[i],
                  controller: c,
                  onFlyTo: onFlyTo,
                ),
              ),
      ),
      Divider(height: 1, color: p.divider),
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
        child: Text(
          'Reference lists: ${date == null ? 'none bundled' : date.toIso8601String().substring(0, 10)}. '
          'The web version updates its lists only when it is rebuilt.',
          key: const ValueKey('ref_date'),
          style: TextStyle(color: p.textDim, fontSize: 11),
        ),
      ),
    ]);
  }
}

class _WaypointTile extends StatelessWidget {
  final int index;
  final Waypoint w;
  final PlannerController controller;
  final ValueChanged<Waypoint> onFlyTo;
  const _WaypointTile(
      {super.key, required this.index, required this.w, required this.controller, required this.onFlyTo});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final p = Palette.of(c.dayMode);
    final selected = c.selectedWaypointId == w.id;
    final active = c.activeId == w.id;
    final nameColor = w.isEmergency ? p.emergency : (active ? p.nav : p.textPrimary);
    return Material(
      color: selected ? p.rippleMuted.withValues(alpha: 0.18) : Colors.transparent,
      child: InkWell(
        onTap: () {
          c.selectWaypoint(w.id);
          onFlyTo(w);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: Row(children: [
            ReorderableDragStartListener(
              index: index,
              child: MouseRegion(
                cursor: SystemMouseCursors.grab,
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(Icons.drag_handle, size: 18, color: p.textFaint),
                ),
              ),
            ),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(w.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        color: nameColor, fontSize: 13, fontWeight: selected ? FontWeight.w600 : FontWeight.w400)),
                Text('${formatLat(w.lat)}  ${formatLon(w.lon)}  ${maidenhead(w.lat, w.lon).substring(0, 6)}',
                    style: TextStyle(color: p.textDim, fontSize: 11)),
              ]),
            ),
            IconButton(
              tooltip: active ? 'Navigation target (click to clear)' : 'Set as navigation target',
              visualDensity: VisualDensity.compact,
              icon: Icon(active ? Icons.flag : Icons.outlined_flag, size: 18, color: active ? p.nav : p.textFaint),
              onPressed: () => c.toggleActive(w.id),
            ),
            PopupMenuButton<String>(
              tooltip: 'More',
              icon: Icon(Icons.more_vert, size: 18, color: p.textDim),
              onSelected: (v) => switch (v) {
                'rename' => _rename(context),
                'coords' => _editCoords(context),
                'delete' => _delete(context),
                _ => null,
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'rename', child: Text('Rename')),
                PopupMenuItem(value: 'coords', child: Text('Edit coordinates')),
                PopupMenuItem(value: 'delete', child: Text('Delete')),
              ],
            ),
          ]),
        ),
      ),
    );
  }

  Future<void> _rename(BuildContext context) async {
    final name = await showTextDialog(context,
        dayMode: controller.dayMode, title: 'Rename waypoint', initial: w.name, label: 'Name');
    if (name != null && name.trim().isNotEmpty) controller.rename(w.id, name);
  }

  Future<void> _editCoords(BuildContext context) async {
    final text = await showTextDialog(
      context,
      dayMode: controller.dayMode,
      title: 'Coordinates of "${w.name}"',
      initial: '${w.lat.toStringAsFixed(6)}, ${w.lon.toStringAsFixed(6)}',
      label: 'lat, lon (decimal, DDM or DMS; N/S/E/W)',
      validate: (s) => parseLatLon(s) == null ? 'Not a valid position' : null,
    );
    final ll = text == null ? null : parseLatLon(text);
    if (ll != null) controller.moveWaypoint(w.id, ll.lat, ll.lon);
  }

  Future<void> _delete(BuildContext context) async {
    final p = Palette.of(controller.dayMode);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete waypoint?'),
        content: Text('Remove "${w.name}"?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: p.emergency),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok == true) controller.remove(w.id);
  }
}

/// One-field dialog; returns the text, or null if cancelled.
Future<String?> showTextDialog(
  BuildContext context, {
  required bool dayMode,
  required String title,
  required String initial,
  required String label,
  String? Function(String)? validate,
}) =>
    showDialog<String>(
      context: context,
      builder: (_) => _TextDialog(
          dayMode: dayMode, title: title, initial: initial, label: label, validate: validate),
    );

class _TextDialog extends StatefulWidget {
  final bool dayMode;
  final String title, initial, label;
  final String? Function(String)? validate;
  const _TextDialog(
      {required this.dayMode, required this.title, required this.initial, required this.label, this.validate});

  @override
  State<_TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<_TextDialog> {
  late final _ctrl = TextEditingController(text: widget.initial);
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final e = widget.validate?.call(_ctrl.text);
    if (e != null) {
      setState(() => _error = e);
      return;
    }
    Navigator.pop(context, _ctrl.text);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(widget.dayMode);
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 380,
        child: TextField(
          key: const ValueKey('dialog_field'),
          controller: _ctrl,
          autofocus: true,
          style: TextStyle(color: p.textPrimary),
          decoration: InputDecoration(labelText: widget.label, errorText: _error),
          onSubmitted: (_) => _submit(),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(onPressed: _submit, child: const Text('Save')),
      ],
    );
  }
}
