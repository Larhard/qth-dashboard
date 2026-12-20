import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';

import '../config/tuning.dart';
import '../map/poi_layer.dart' show activationMarkColor, avoidedPoiColor;
import '../models/activation_log.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../models/poi_user_data.dart';
import '../refdata/playgrounds.dart';
import '../services/activation_service.dart';
import '../services/network_status.dart';
import '../services/playground_online.dart';
import '../services/poi_service.dart';
import '../services/reference_service.dart';
import '../services/waypoint_service.dart';
import '../settings/display_settings.dart';
import '../theme/palette.dart';
import '../utils/formatting.dart';
import '../widgets/activation_filter_chip.dart';
import '../widgets/arrow_widget.dart';
import '../widgets/city_detail_sheet.dart';
import '../widgets/playground_widgets.dart';
import '../widgets/poi_user_block.dart' show poiAvoidIcon;
import '../widgets/poi_widgets.dart';
import '../widgets/ref_detail_sheet.dart';

/// Every nearby point of interest, nearest first, across the categories the
/// user picks (cities, ports, SOTA, POTA…). Reached from the Waypoints screen
/// menu — not from the dashboard. Tap a row to copy its coordinates; ⓘ for the
/// detail sheet; the navigate button makes the POI the active waypoint (saved
/// to the waypoint list, like any other) and returns to the dashboard.
///
/// Playgrounds are a category like the others; restricted ones (private,
/// customers only…) are hidden unless the "Private" chip is on. The app-bar action
/// "Find playgrounds around me online" asks OpenStreetMap (Overpass) — only on
/// that explicit tap, enabled when the phone is connected (one-shot check on
/// opening / refreshing the position) or a saved answer for this place exists
/// (usable offline, shown with its age).
///
/// Pops with `true` when a navigation target was set, so the Waypoints screen
/// can close too.
class NearbyPoiScreen extends StatefulWidget {
  final Position? position;
  final bool dayMode;
  final SpeedUnit speedUnit;
  final CoordFormat coordFormat;
  final LocatorType locatorType;

  /// Test seams (defaults: [PlaygroundOnline.instance], [NetworkStatus.isOnline]).
  final PlaygroundOnline? playgroundOnline;
  final Future<bool?> Function()? isOnline;

  const NearbyPoiScreen({
    super.key,
    required this.position,
    required this.dayMode,
    required this.speedUnit,
    required this.coordFormat,
    required this.locatorType,
    this.playgroundOnline,
    this.isOnline,
  });

  @override
  State<NearbyPoiScreen> createState() => _NearbyPoiScreenState();
}

class _NearbyPoiScreenState extends State<NearbyPoiScreen> {
  Palette get _pal => Palette.of(widget.dayMode);
  late Set<PoiCategory> _selected;
  Position? _pos;
  Future<List<PoiHit>>? _items;

  /// Online lookup: connection state (null = unknown), a saved answer for
  /// this place, a lookup in flight.
  bool? _connected;
  bool _hasSavedLookup = false;
  bool _onlineBusy = false;

  PlaygroundOnline get _online => widget.playgroundOnline ?? PlaygroundOnline.instance;

  @override
  void initState() {
    super.initState();
    _pos = widget.position;
    final avail = _available;
    _selected = PoiService.instance.listSelection.where(avail.contains).toSet();
    if (_selected.isEmpty) _selected = PoiService.instance.active.toSet();
    _reload();
    _checkOnline();
    ActivationService.instance.revision.addListener(_reload);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  @override
  void dispose() {
    ActivationService.instance.revision.removeListener(_reload);
    // The list may have loaded many tables; keep only the dashboard's one.
    ReferenceService.instance.retainOnly({PoiService.instance.current});
    super.dispose();
  }

  List<PoiCategory> get _available =>
      [for (final c in PoiCategory.values) if (PoiService.instance.hasData(c)) c];

  void _reload() {
    final p = _pos;
    final act = ActivationService.instance;
    final today = DateTime.now();
    setState(() {
      _items = p == null
          ? Future.value(const [])
          : PoiService.instance.nearby(p.latitude, p.longitude, _selected,
              perCategory: PoiTuning.listPerCategory,
              maxItems: PoiTuning.listMaxItems,
              excludeRefs: act.filter == ActivationFilter.all
                  ? null
                  : (c) => act.hiddenRefs(c, today: today),
              excludeIds: act.ratingFilter.hidesAvoided ? act.ratingHiddenIds : null,
              onlyIds: act.favouritesOnly ? act.user.favouritesFor : null,
              showRestricted: act.showRestricted);
    });
  }

  /// One-shot: connection + saved lookup for the current position.
  Future<void> _checkOnline() async {
    final online = await (widget.isOnline ?? NetworkStatus.isOnline)();
    final p = _pos;
    final saved = p != null && _online.cachedAround(p.latitude, p.longitude) != null;
    if (mounted) {
      setState(() {
        _connected = online;
        _hasSavedLookup = saved;
      });
    }
  }

  bool get _onlineEnabled => _pos != null && !_onlineBusy && (_connected != false || _hasSavedLookup);

  /// "Find playgrounds around me online" (explicit tap): Overpass when
  /// connected (a recent saved answer is reused), else the saved answer.
  Future<void> _findOnline() async {
    final p = _pos;
    if (p == null) return;
    setState(() => _onlineBusy = true);
    try {
      final online = await (widget.isOnline ?? NetworkStatus.isOnline)();
      final PlaygroundLookup r;
      if (online == false) {
        final saved = _online.cachedAround(p.latitude, p.longitude);
        if (saved == null) {
          _snack(const PlaygroundLookupException(PlaygroundLookupFailure.offline).message);
          return;
        }
        r = saved;
      } else {
        r = await _online.lookupAround(p.latitude, p.longitude);
      }
      if (!mounted) return;
      setState(() {
        _connected = online;
        _hasSavedLookup = true;
      });
      _showOnline(r, offline: online == false);
    } on PlaygroundLookupException catch (e) {
      _snack(e.message);
    } finally {
      if (mounted) setState(() => _onlineBusy = false);
    }
  }

  void _showOnline(PlaygroundLookup r, {bool offline = false}) {
    final act = ActivationService.instance;
    final show = act.showRestricted;
    final kept = [for (final pg in r.items) if (show || !pg.isRestricted) pg];
    final hidden = r.items.length - kept.length;
    // Avoided playgrounds stay out too (rating filter Default / Favourites).
    final hideAvoided = act.ratingFilter.hidesAvoided;
    final hits = [
      for (final pg in kept.where((pg) => !hideAvoided || !act.isAvoided(PoiCategory.playground, pg.ref))
          .take(PlaygroundTuning.nearListMax))
        PoiHit.ref(PoiCategory.playground, pg.toHamRef(), _pos!.latitude, _pos!.longitude),
    ];
    showPlaygroundList(context,
        title: 'Playgrounds online — within ${formatDistanceUnit(r.radiusKm, widget.speedUnit)}',
        subtitle: onlineLookupSubtitle(r, DateTime.now(), hiddenRestricted: hidden, offline: offline),
        hits: hits,
        dayMode: widget.dayMode,
        position: _pos,
        speedUnit: widget.speedUnit,
        coordFormat: widget.coordFormat,
        locatorType: widget.locatorType,
        onNavigate: _navigate);
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(msg, style: TextStyle(color: _pal.textSecondary, fontSize: 13)),
        backgroundColor: _pal.snackBg,
        behavior: SnackBarBehavior.floating,
      ));
  }

  /// "Show: …" activation filter, the rating filter (All / Default /
  /// Favourites) and (with
  /// playgrounds) the "Private" playgrounds toggle (persisted; shared with
  /// the map). A change bumps the activation revision → [_reload] rebuilds
  /// the chips too.
  Widget _activationMenu() => Row(mainAxisSize: MainAxisSize.min, children: [
        ActivationFilterChip(dayMode: widget.dayMode),
        RatingFilterChip(dayMode: widget.dayMode),
        if (_available.contains(PoiCategory.playground)) RestrictedPlaygroundsChip(dayMode: widget.dayMode),
      ]);

  Future<void> _refreshPosition() async {
    try {
      final p = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
      ).timeout(const Duration(seconds: 15));
      _pos = p;
    } catch (_) {}
    _reload();
    _checkOnline();
  }

  void _toggle(PoiCategory c, bool on) {
    on ? _selected.add(c) : _selected.remove(c);
    PoiService.instance.setListSelection(_selected);
    _reload();
  }

  void _copy(PoiHit h) {
    Clipboard.setData(ClipboardData(text: h.coordsText));
    HapticFeedback.lightImpact();
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text('Copied ${h.coordsText}', style: TextStyle(color: _pal.textSecondary, fontSize: 13)),
        backgroundColor: _pal.snackBg,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(milliseconds: 1400),
      ));
  }

  void _navigate(PoiHit h) {
    HapticFeedback.mediumImpact();
    WaypointService.instance.navigateTo(h.label, h.lat, h.lon);
    Navigator.pop(context, true);
  }

  void _details(PoiHit h) {
    final playground = h.category == PoiCategory.playground;
    showModalBottomSheet(
      context: context,
      backgroundColor: playground ? Colors.transparent : _pal.sheetBg,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
      builder: (sheetCtx) => playground
          // A playground has no row of its own to navigate from inside the
          // sheet: "Navigate here" floats over it, as on the map.
          ? Stack(alignment: Alignment.bottomCenter, children: [
              PlaygroundDetailSheet(
                  hit: h, dayMode: widget.dayMode, position: _pos, speedUnit: widget.speedUnit,
                  coordFormat: widget.coordFormat, locatorType: widget.locatorType,
                  bottomInset: RefDetailSheet.floatingActionInset),
              Positioned(
                right: 16 + MediaQuery.paddingOf(sheetCtx).right,
                bottom: 16 + MediaQuery.paddingOf(sheetCtx).bottom,
                child: FilledButton.icon(
                  key: const ValueKey('nearbyNavigateHere'),
                  style: FilledButton.styleFrom(backgroundColor: _pal.nav, foregroundColor: Colors.black),
                  onPressed: () {
                    Navigator.pop(sheetCtx);
                    _navigate(h);
                  },
                  icon: const Icon(Icons.navigation_outlined),
                  label: const Text('Navigate here'),
                ),
              ),
            ])
          : h.isRef
          ? RefDetailSheet(
              hit: h, dayMode: widget.dayMode, position: _pos, speedUnit: widget.speedUnit,
              coordFormat: widget.coordFormat, locatorType: widget.locatorType,
              onShowPlaygrounds: (hits, r) {
                Navigator.pop(sheetCtx);
                showPlaygroundList(context,
                    title: PlaygroundsNearLine.text(r, widget.speedUnit,
                        count: hits.length, nearestM: hits.first.distKm * 1000),
                    subtitle: 'Distances from ${h.ref!.ref}. Data © OpenStreetMap contributors.',
                    hits: hits,
                    dayMode: widget.dayMode,
                    position: _pos,
                    speedUnit: widget.speedUnit,
                    coordFormat: widget.coordFormat,
                    locatorType: widget.locatorType,
                    onNavigate: _navigate);
              })
          : CityDetailSheet(
              nc: (city: h.city!, distKm: h.distKm, bearingDeg: h.bearingDeg),
              dayMode: widget.dayMode, position: _pos, speedUnit: widget.speedUnit,
              coordFormat: widget.coordFormat, locatorType: widget.locatorType),
    );
  }

  Widget _filters() => SizedBox(
        height: 44,
        child: ListView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          // Categories first, the filters after them (U2-2, as on the map).
          children: [
            for (final c in _available)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: FilterChip(
                  label: Text(c.tag,
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: _selected.contains(c) ? Colors.black : _pal.poi(c))),
                  selected: _selected.contains(c),
                  onSelected: (v) => _toggle(c, v),
                  showCheckmark: false,
                  selectedColor: _pal.poi(c),
                  backgroundColor: _pal.tileBg,
                  side: BorderSide(color: _pal.poi(c).withValues(alpha: 0.7)),
                ),
              ),
            _activationMenu(),
          ],
        ),
      );

  Widget _row(PoiHit h) {
    final rating = ActivationService.instance.ratingFor(h.category, h.userId);
    final favourite = rating == PoiRating.favourite;
    // Avoided rows appear only with the "All" rating filter: dimmed (alpha
    // only — night stays pure red) and marked, like the map.
    final avoided = rating == PoiRating.avoid;
    final color = avoided ? avoidedPoiColor(_pal.poi(h.category)) : _pal.poi(h.category);
    final sub = avoided ? avoidedPoiColor(_pal.poiSub(h.category)) : _pal.poiSub(h.category);
    final mark = h.isRef && h.category.isReference
        ? ActivationService.instance.markFor(h.category, h.ref!.ref)
        : ActivationMark.none;
    final playground = h.category == PoiCategory.playground;
    final facts = playground ? playgroundFacts(PlaygroundFlags.decode(h.ref!.extra)) : const <String>[];
    return InkWell(
      onTap: () => _copy(h),
      onLongPress: () => _details(h),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(color: color, width: 3),
            bottom: BorderSide(color: _pal.divider),
          ),
        ),
        child: Row(children: [
          ArrowWidget(bearingDeg: h.bearingDeg, color: color, size: 30),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                PoiTag(h.category, dayMode: widget.dayMode, fontSize: 9),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(playground ? h.label : (h.isRef ? h.ref!.ref : h.name),
                      maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: color)),
                ),
                if (mark != ActivationMark.none)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Icon(Icons.check_circle_outline,
                        size: 16, color: activationMarkColor(color, mark),
                        semanticLabel: 'Activated'),
                  ),
                if (favourite)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Icon(Icons.star, size: 16, color: color, semanticLabel: 'Favourite'),
                  ),
                if (avoided)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Icon(poiAvoidIcon, size: 16, color: color, semanticLabel: 'Avoid'),
                  ),
              ]),
              if (playground) ...[
                if (facts.isNotEmpty)
                  Text(facts.join(' · '), maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: sub)),
              ] else if (h.isRef)
                Text(h.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: sub))
              else if (h.city!.country.isNotEmpty)
                Text(h.city!.country, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: sub)),
              if (h.isRef && !playground)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: RefRuleChips(hit: h, dayMode: widget.dayMode, fontSize: 11, position: _pos),
                ),
            ]),
          ),
          const SizedBox(width: 8),
          Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Text(formatDistanceUnit(h.distKm, widget.speedUnit),
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: color,
                    fontFeatures: const [FontFeature.tabularFigures()])),
            Text('${h.bearingDeg.round()}°',
                style: TextStyle(fontSize: 12, color: sub,
                    fontFeatures: const [FontFeature.tabularFigures()])),
          ]),
          IconButton(
            tooltip: 'Navigate here (set as waypoint)',
            icon: Icon(Icons.navigation_outlined, size: 22, color: color),
            onPressed: () => _navigate(h),
          ),
          IconButton(
            tooltip: 'Details',
            icon: Icon(Icons.info_outline, size: 20, color: sub),
            onPressed: () => _details(h),
          ),
        ]),
      ),
    );
  }

  Widget _message(String text) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(text, textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: _pal.textDim, height: 1.5)),
        ),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          iconTheme: IconThemeData(color: _pal.textDim),
          title: Text('Nearby POIs',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: _pal.textDim)),
          actions: [
            IconButton(
              key: const ValueKey('findPlaygroundsOnline'),
              tooltip: _connected == false && !_hasSavedLookup
                  ? 'Find playgrounds around me online (needs a connection)'
                  : 'Find playgrounds around me online',
              icon: _onlineBusy
                  ? SizedBox.square(
                      dimension: 20, child: CircularProgressIndicator(strokeWidth: 2, color: _pal.textDim))
                  : Icon(Icons.travel_explore, color: _onlineEnabled ? _pal.textDim : _pal.textFaint),
              onPressed: _onlineEnabled ? _findOnline : null,
            ),
            IconButton(
              tooltip: 'Refresh position',
              icon: Icon(Icons.my_location, color: _pal.textDim),
              onPressed: _refreshPosition,
            ),
          ],
        ),
        body: Column(children: [
          _filters(),
          Divider(color: _pal.divider, height: 1),
          Expanded(
            child: _pos == null
                ? _message('Waiting for a GPS fix…\nTap ⌖ to retry.')
                : _selected.isEmpty
                    ? _message('Select one or more categories above.')
                    : FutureBuilder<List<PoiHit>>(
                        future: _items,
                        builder: (_, snap) {
                          if (snap.connectionState != ConnectionState.done) {
                            return Center(child: CircularProgressIndicator(color: _pal.textDim));
                          }
                          final items = snap.data ?? const [];
                          if (items.isEmpty) {
                            return _message(ActivationService.instance.favouritesOnly
                                ? 'No favourites in these categories.\nTap ★ on a POI\'s details to add one.'
                                : 'Nothing found for these categories.');
                          }
                          return ListView.builder(
                            itemCount: items.length,
                            itemBuilder: (_, i) => _row(items[i]),
                          );
                        },
                      ),
          ),
        ]),
      );
}
