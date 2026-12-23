import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:url_launcher/url_launcher.dart';

import '../config/tuning.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../refdata/playgrounds.dart';
import '../refdata/ref_links.dart';
import '../services/activation_service.dart';
import '../services/playground_online.dart' show PlaygroundLookup;
import '../services/poi_service.dart';
import '../services/reference_service.dart';
import '../settings/display_settings.dart';
import '../theme/palette.dart';
import '../utils/coordinate_utils.dart';
import '../utils/formatting.dart';
import '../utils/mgrs_utils.dart';
import 'poi_user_block.dart';
import 'poi_widgets.dart';

/// Opens a URL outside the app (test seam).
typedef LinkOpener = Future<bool> Function(Uri url);

Future<bool> _launch(Uri url) => launchUrl(url, mode: LaunchMode.externalApplication);

/// Detail sheet of a playground (OpenStreetMap `leisure=playground`): its name
/// if tagged (else "Playground"), the rating (avoid / favourite star), the tags we keep (ages,
/// fee, wheelchair, access — "restricted" when private / customers only…),
/// the user's note, coordinates in the user's format and the OSM object link.
/// "Navigate here" is the caller's floating button (map) or row button
/// (Nearby list), as for every other POI. Web-safe (used by the planner).
class PlaygroundDetailSheet extends StatelessWidget {
  final PoiHit hit;
  final bool dayMode;
  final Position? position;
  final SpeedUnit speedUnit;
  final CoordFormat coordFormat;
  final LocatorType locatorType;

  /// See [RefDetailSheet.bottomInset].
  final double bottomInset;

  /// Default: the browser / map app via url_launcher.
  final LinkOpener? openLink;

  const PlaygroundDetailSheet({
    super.key,
    required this.hit,
    required this.dayMode,
    required this.position,
    required this.speedUnit,
    required this.coordFormat,
    required this.locatorType,
    this.bottomInset = 0,
    this.openLink,
  });

  void _copy(BuildContext ctx, String text) {
    final pal = Palette.of(dayMode);
    Clipboard.setData(ClipboardData(text: text));
    HapticFeedback.lightImpact();
    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
      content: Text('Copied: $text', style: TextStyle(color: pal.textSecondary)),
      backgroundColor: pal.snackBg,
      duration: const Duration(milliseconds: 1400),
      behavior: SnackBarBehavior.floating,
    ));
  }

  @override
  Widget build(BuildContext ctx) {
    final pal = Palette.of(dayMode);
    final ref = hit.ref!;
    final flags = PlaygroundFlags.decode(ref.extra);
    final color = pal.poi(hit.category);
    final label = pal.textDim;
    final value = pal.textPrimary;
    final osm = refPageUrl(hit.category, ref);
    final open = openLink ?? _launch;
    final loc = locatorType == LocatorType.maidenhead ? maidenhead(ref.lat, ref.lon) : mgrs(ref.lat, ref.lon);

    Widget row(String l, String v, {VoidCallback? onTap, Color? color}) => InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(width: 110, child: Text(l, style: TextStyle(fontSize: 13, color: label))),
              Expanded(child: Text(v, style: TextStyle(fontSize: 14, color: color ?? value))),
            ]),
          ),
        );

    Widget section(String t) => Padding(
          padding: const EdgeInsets.only(top: 16, bottom: 4),
          child: Text(t.toUpperCase(),
              style: TextStyle(fontSize: 11, color: label, letterSpacing: 2, fontWeight: FontWeight.w700)),
        );

    Widget button(IconData icon, String text, VoidCallback onTap, {Key? key}) => OutlinedButton.icon(
          key: key,
          onPressed: onTap,
          icon: Icon(icon, size: 18, color: pal.textSecondary),
          label: Text(text, style: TextStyle(color: pal.textSecondary)),
          style: OutlinedButton.styleFrom(side: BorderSide(color: pal.border), overlayColor: pal.rippleMuted),
        );

    final ages = switch ((flags.minAge, flags.maxAge)) {
      (final a?, final b?) => '$a–$b years',
      (final a?, null) => '$a years and older',
      (null, final b?) => 'up to $b years',
      _ => null,
    };

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.55,
      maxChildSize: 0.92,
      builder: (_, ctrl) => Container(
        decoration: BoxDecoration(
          color: pal.sheetBg,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
        ),
        child: ListView(
          controller: ctrl,
          padding: EdgeInsets.fromLTRB(20, 10, 20, 32 + bottomInset + MediaQuery.paddingOf(ctx).bottom),
          children: [
            Center(
              child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(color: pal.border, borderRadius: BorderRadius.circular(2))),
            ),
            const SizedBox(height: 12),
            Row(children: [
              PoiTag(hit.category, dayMode: dayMode, fontSize: 12),
              const SizedBox(width: 10),
              Expanded(
                child: Text(hit.label,
                    key: const ValueKey('playgroundTitle'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: color)),
              ),
              PoiRatingControl(category: hit.category, id: hit.userId, dayMode: dayMode),
            ]),
            if (flags.restricted)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(children: [
                  Icon(Icons.lock_outline, size: 16, color: pal.stale),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text('Restricted access (private, customers or residents only)',
                        key: const ValueKey('playgroundRestricted'),
                        style: TextStyle(fontSize: 13, color: pal.stale)),
                  ),
                ]),
              ),
            if (position != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('${hit.bearingDeg.round()}°  ·  ${formatDistanceUnit(hit.distKm, speedUnit)}',
                    style: TextStyle(fontSize: 14, color: pal.poiSub(hit.category))),
              ),
            PoiNoteBlock(category: hit.category, id: hit.userId, title: hit.label, dayMode: dayMode),
            section('Details'),
            row('Access', flags.restricted ? 'Restricted' : 'Public (not tagged otherwise)'),
            if (ages != null) row('Ages', ages),
            if (flags.fee) row('Fee', 'Yes'),
            if (flags.wheelchair != null) row('Wheelchair', flags.wheelchair!),
            section('Location'),
            row('Latitude', formatLatF(ref.lat, coordFormat), onTap: () => _copy(ctx, hit.coordsText)),
            row('Longitude', formatLonF(ref.lon, coordFormat), onTap: () => _copy(ctx, hit.coordsText)),
            row(locatorType == LocatorType.maidenhead ? 'Locator' : 'MGRS', loc, onTap: () => _copy(ctx, loc)),
            const SizedBox(height: 20),
            Wrap(spacing: 10, runSpacing: 8, children: [
              if (osm != null)
                OutlinedButton.icon(
                  key: const ValueKey('playgroundOsmLink'),
                  onPressed: () => open(osm),
                  icon: Icon(Icons.open_in_new, size: 18, color: color),
                  label: Text('OpenStreetMap', style: TextStyle(color: color, fontWeight: FontWeight.w700)),
                  style: OutlinedButton.styleFrom(side: BorderSide(color: color, width: 1.5), overlayColor: pal.rippleMuted),
                ),
              button(Icons.content_copy, 'Copy coordinates', () => _copy(ctx, hit.coordsText)),
              button(Icons.map_outlined, 'Open in map',
                  () => open(_mapLink(ref.lat, ref.lon, hit.label))),
            ]),
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text('Data © OpenStreetMap contributors (ODbL)', style: TextStyle(fontSize: 11, color: label)),
            ),
          ],
        ),
      ),
    );
  }

  static Uri _mapLink(double lat, double lon, String label) => kIsWeb
      ? Uri.parse('https://www.openstreetmap.org/?mlat=$lat&mlon=$lon#map=17/$lat/$lon')
      : Uri.parse('geo:$lat,$lon?q=$lat,$lon(${Uri.encodeComponent(label)})');
}

/// Answers "which playgrounds are within [radiusM] of a point" for
/// [PlaygroundsNearLine] — every hit, restricted ones flagged; null = no
/// line (no playground data, or playgrounds switched off).
typedef PlaygroundsNearQuery = Future<List<PlaygroundNearHit>?> Function(double lat, double lon, double radiusM);

/// Default [PlaygroundsNearQuery] (P2-1: a program sheet never loads the 34 MB
/// world playground table):
///  * the table is in memory (map layer / dashboard) → a grid query on it;
///  * web planner → only that (the table is never fetched for a sheet);
///  * phone, playgrounds enabled in Settings → a background isolate reads
///    only the 1° cells around the point from the cell-sorted copies of the
///    files and returns only the hits (nothing is loaded into, or unloaded
///    from, [ReferenceService]);
///  * playgrounds switched off → no line, no work.
Future<List<PlaygroundNearHit>?> defaultPlaygroundsNear(double lat, double lon, double radiusM) async {
  final rs = ReferenceService.instance;
  final t = rs.table(PoiCategory.playground);
  if (t != null) return playgroundHitsNear(t, lat, lon, radiusM);
  if (kIsWeb || !PoiService.instance.isEnabled(PoiCategory.playground)) return null;
  return rs.playgroundsNearOffline(lat, lon, radiusM);
}

/// "Playgrounds within 500 m: 3 (nearest 120 m)" on a program POI's detail
/// sheet. Restricted playgrounds count only when the user shows them
/// ([ActivationService.showRestricted]). Tapping it hands the found
/// playgrounds (nearest first, distances from the POI) to [onTap].
class PlaygroundsNearLine extends StatefulWidget {
  final double lat, lon, radiusM;
  final bool dayMode;
  final SpeedUnit speedUnit;
  final void Function(List<PoiHit> hits)? onTap;

  /// Test seam (default [defaultPlaygroundsNear]).
  final PlaygroundsNearQuery? query;
  final ActivationService? service;

  const PlaygroundsNearLine({
    super.key,
    required this.lat,
    required this.lon,
    required this.radiusM,
    required this.dayMode,
    required this.speedUnit,
    this.onTap,
    this.query,
    this.service,
  });

  /// The line's text (pure, for tests): count and nearest distance, or
  /// "none"; [count] null = still loading.
  static String text(double radiusM, SpeedUnit unit, {int? count, double? nearestM}) {
    final within = 'Playgrounds within ${formatDistanceUnit(radiusM / 1000, unit)}';
    if (count == null) return '$within: …';
    if (count == 0) return '$within: none';
    return '$within: $count (nearest ${formatDistanceUnit((nearestM ?? 0) / 1000, unit)})';
  }

  @override
  State<PlaygroundsNearLine> createState() => _PlaygroundsNearLineState();
}

class _PlaygroundsNearLineState extends State<PlaygroundsNearLine> {
  List<PlaygroundNearHit>? _hits;
  bool _done = false;

  ActivationService get _svc => widget.service ?? ActivationService.instance;

  @override
  void initState() {
    super.initState();
    (widget.query ?? defaultPlaygroundsNear)(widget.lat, widget.lon, widget.radiusM).then((r) {
      if (mounted) {
        setState(() {
          _hits = r;
          _done = true;
        });
      }
    }, onError: (Object _) {
      if (mounted) setState(() => _done = true); // no line rather than a broken one
    });
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: _svc.revision,
        builder: (context, _, __) => _build(context),
      );

  Widget _build(BuildContext context) {
    final pal = Palette.of(widget.dayMode);
    if (_done && _hits == null) return const SizedBox.shrink(); // no playground data / switched off
    final show = _svc.showRestricted;
    // Avoided playgrounds are left out unless the rating filter is "All".
    final hideAvoided = _svc.ratingFilter.hidesAvoided;
    final near = _hits == null
        ? null
        : [
            for (final h in _hits!)
              if ((show || !h.restricted) && !(hideAvoided && _svc.isAvoided(PoiCategory.playground, h.row.ref))) h
          ];
    final text = PlaygroundsNearLine.text(widget.radiusM, widget.speedUnit,
        count: near?.length, nearestM: near == null || near.isEmpty ? null : near.first.distM);
    final color = pal.poi(PoiCategory.playground);
    final tappable = near != null && near.isNotEmpty && widget.onTap != null;
    return InkWell(
      key: const ValueKey('playgroundsNear'),
      onTap: tappable
          ? () => widget.onTap!([
                for (final n in near.take(PlaygroundTuning.nearListMax))
                  PoiHit.ref(PoiCategory.playground, n.row, widget.lat, widget.lon, distKm: n.distM / 1000),
              ])
          : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          Icon(Icons.child_care, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: TextStyle(fontSize: 14, color: pal.textPrimary))),
          if (tappable) Icon(Icons.chevron_right, size: 18, color: pal.textDim),
        ]),
      ),
    );
  }
}

/// A list of playgrounds in a bottom sheet (nearest first): "Playgrounds
/// within X m" of a program POI, or the answer of an online lookup. Same
/// gestures as the Nearby POI list: tap a row to copy its coordinates,
/// long-press or ⓘ for its detail sheet; [onNavigate] (when given) adds a
/// navigate button.
Future<void> showPlaygroundList(
  BuildContext context, {
  required String title,
  String? subtitle,
  required List<PoiHit> hits,
  required bool dayMode,
  required Position? position,
  required SpeedUnit speedUnit,
  required CoordFormat coordFormat,
  required LocatorType locatorType,
  void Function(PoiHit hit)? onNavigate,
}) {
  final pal = Palette.of(dayMode);
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: pal.sheetBg,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
    builder: (sheetCtx) => PlaygroundList(
      title: title,
      subtitle: subtitle,
      hits: hits,
      dayMode: dayMode,
      speedUnit: speedUnit,
      onNavigate: onNavigate == null
          ? null
          : (h) {
              Navigator.pop(sheetCtx);
              onNavigate(h);
            },
      onDetails: (h) => showModalBottomSheet<void>(
        context: sheetCtx,
        backgroundColor: Colors.transparent,
        isScrollControlled: true,
        builder: (_) => PlaygroundDetailSheet(
            hit: h,
            dayMode: dayMode,
            position: position,
            speedUnit: speedUnit,
            coordFormat: coordFormat,
            locatorType: locatorType),
      ),
    ),
  );
}

/// Content of [showPlaygroundList]. Row gestures match the Nearby POI list:
/// tap copies the coordinates, long-press / ⓘ opens [onDetails].
class PlaygroundList extends StatelessWidget {
  final String title;
  final String? subtitle;
  final List<PoiHit> hits;
  final bool dayMode;
  final SpeedUnit speedUnit;
  final void Function(PoiHit hit)? onNavigate;
  final void Function(PoiHit hit) onDetails;

  const PlaygroundList({
    super.key,
    required this.title,
    this.subtitle,
    required this.hits,
    required this.dayMode,
    required this.speedUnit,
    this.onNavigate,
    required this.onDetails,
  });

  void _copy(BuildContext context, PoiHit h) {
    final pal = Palette.of(dayMode);
    Clipboard.setData(ClipboardData(text: h.coordsText));
    HapticFeedback.lightImpact();
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text('Copied ${h.coordsText}', style: TextStyle(color: pal.textSecondary, fontSize: 13)),
        backgroundColor: pal.snackBg,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(milliseconds: 1400),
      ));
  }

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(dayMode);
    final color = pal.poi(PoiCategory.playground);
    final sub = pal.poiSub(PoiCategory.playground);
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      maxChildSize: 0.92,
      builder: (_, ctrl) => ListView.builder(
        controller: ctrl,
        padding: EdgeInsets.fromLTRB(0, 10, 0, 24 + MediaQuery.paddingOf(context).bottom),
        itemCount: hits.length + 1,
        itemBuilder: (_, i) {
          if (i == 0) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Center(
                  child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(color: pal.border, borderRadius: BorderRadius.circular(2))),
                ),
                const SizedBox(height: 12),
                Text(title, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: color)),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(subtitle!,
                        key: const ValueKey('playgroundListSubtitle'),
                        style: TextStyle(fontSize: 12, color: pal.textDim, height: 1.35)),
                  ),
                if (hits.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text('No playgrounds found.', style: TextStyle(fontSize: 14, color: pal.textDim)),
                  ),
              ]),
            );
          }
          final h = hits[i - 1];
          final facts = playgroundFacts(PlaygroundFlags.decode(h.ref!.extra));
          return InkWell(
            key: ValueKey('playgroundRow_${h.ref!.ref}'),
            onTap: () => _copy(context, h),
            onLongPress: () => onDetails(h),
            child: Container(
              padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
              decoration: BoxDecoration(
                border: Border(left: BorderSide(color: color, width: 3), bottom: BorderSide(color: pal.divider)),
              ),
              child: Row(children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(h.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: color)),
                    if (facts.isNotEmpty)
                      Text(facts.join(' · '),
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: sub)),
                  ]),
                ),
                const SizedBox(width: 8),
                Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text(formatDistanceUnit(h.distKm, speedUnit),
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: color)),
                  Text('${h.bearingDeg.round()}°', style: TextStyle(fontSize: 12, color: sub)),
                ]),
                if (onNavigate != null)
                  IconButton(
                    tooltip: 'Navigate here (set as waypoint)',
                    icon: Icon(Icons.navigation_outlined, size: 22, color: color),
                    onPressed: () => onNavigate!(h),
                  ),
                IconButton(
                  key: ValueKey('playgroundInfo_${h.ref!.ref}'),
                  tooltip: 'Details',
                  icon: Icon(Icons.info_outline, size: 20, color: sub),
                  onPressed: () => onDetails(h),
                ),
              ]),
            ),
          );
        },
      ),
    );
  }
}

/// "5 min ago", "3 h ago", "2 days ago" — the age of fetched data.
String fetchAgeText(DateTime fetchedAt, DateTime now) {
  final d = now.difference(fetchedAt);
  if (d.inMinutes < 1) return 'just now';
  if (d.inHours < 1) return '${d.inMinutes} min ago';
  if (d.inDays < 1) return '${d.inHours} h ago';
  return d.inDays == 1 ? '1 day ago' : '${d.inDays} days ago';
}

/// Subtitle of an online playground lookup: when it was fetched, whether it
/// came from the phone's saved answers (offline / service busy) and how many
/// restricted playgrounds the "Private" toggle hides.
String onlineLookupSubtitle(PlaygroundLookup r, DateTime now, {int hiddenRestricted = 0, bool offline = false}) {
  final parts = <String>[
    'Fetched ${fetchAgeText(r.fetchedAt, now)} from OpenStreetMap (Overpass)',
    if (r.fromCache) offline ? 'saved on this phone (offline)' : 'saved on this phone',
    if (r.expired) 'may be out of date',
    if (hiddenRestricted > 0) '$hiddenRestricted private hidden',
  ];
  final head = parts.join(' · ');
  return r.failure == null ? head : '$head\n${r.failure!.message} Showing the saved answer.';
}
