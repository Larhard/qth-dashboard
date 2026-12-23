import 'package:flutter/foundation.dart' show ValueListenable, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:url_launcher/url_launcher.dart';

import '../config/ref_sources.dart';
import '../map/activation_zone.dart' show ZoneSource;
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../refdata/activation_rules.dart';
import '../refdata/playgrounds.dart' show playgroundSearchRadiusM;
import '../refdata/ref_links.dart';
import '../services/activation_zone_service.dart';
import '../settings/display_settings.dart';
import '../theme/palette.dart';
import '../utils/coordinate_utils.dart';
import '../utils/formatting.dart';
import '../utils/mgrs_utils.dart';
import 'poi_user_block.dart';
import 'playground_widgets.dart';
import 'poi_widgets.dart';
import 'program_guide_screen.dart';
import 'ref_activation_block.dart';

/// Detail sheet for an amateur-radio reference: identity (with the rating
/// control: avoid / favourite star), location in the user's coordinate format, the user's note
/// ([PoiNoteBlock]), the user's own activations ([RefActivationBlock]: last
/// date, mark activated, history), activation essentials (+ the GPS zone
/// estimate and its caveat), "Playgrounds within X m" ([PlaygroundsNearLine]),
/// and actions — the reference's own program page, copy coordinates,
/// open in a map app, open the rules. A playground hit is shown by
/// [PlaygroundDetailSheet] instead.
class RefDetailSheet extends StatelessWidget {
  final PoiHit hit;
  final bool dayMode;
  final Position? position;
  final SpeedUnit speedUnit;
  final CoordFormat coordFormat;
  final LocatorType locatorType;

  /// Extra empty space after the last row, for an action button floating over
  /// the bottom of the sheet (e.g. "Navigate here") so it never covers the
  /// sheet's own rows or buttons. Use [floatingActionInset]. The system
  /// navigation-bar inset is always added on top (edge-to-edge screens).
  final double bottomInset;

  /// [bottomInset] that clears one floating 40 dp button at 16 dp from the edge.
  static const double floatingActionInset = 72;

  /// Tap on "Playgrounds within X m": the found playgrounds (nearest first,
  /// distances from this POI) and the radius — e.g. show them on the map.
  /// Default: a list sheet.
  final void Function(List<PoiHit> hits, double radiusM)? onShowPlaygrounds;

  /// The map's zone of the selected POI: adds "On the map: Estimated
  /// activation zone — <source>" next to the zone rule. Null: no map.
  final ValueListenable<ZoneState>? zone;

  /// Zone actions under the zone rows ("Pin zone", "Find overlapping" —
  /// `pinned_zones_ui.dart`'s ZonePinActions); null: none.
  final Widget? zoneActions;

  const RefDetailSheet({
    super.key,
    required this.hit,
    required this.dayMode,
    required this.position,
    required this.speedUnit,
    required this.coordFormat,
    required this.locatorType,
    this.bottomInset = 0,
    this.onShowPlaygrounds,
    this.zone,
    this.zoneActions,
  });

  /// The "On the map" line for [s], or null when there is nothing to say
  /// (no drawable zone; a summit without bundled zone keeps the text rule).
  static String? zoneMapText(ZoneState s) {
    final plan = s.plan;
    if (plan == null) return null;
    switch (s.status) {
      case ZoneStatus.none:
        return null;
      case ZoneStatus.loading:
        return plan.source == ZoneSource.park ? 'Looking up the park boundary…' : null;
      case ZoneStatus.shown:
        final shape = s.shape!;
        return switch (shape.source) {
          ZoneSource.circle => 'Estimated activation zone — ${plan.radiusM.round()} m around the point'
              '${_zoneOfficial(s) ? '' : ' (size not official)'}',
          ZoneSource.summit => 'Estimated activation zone — from elevation data, approximate (±30 m)'
              '${shape.capped ? '. The zone extends beyond the drawn area' : ''}'
              '${shape.uncertainSummit ? '. The listed position may be off' : ''}',
          ZoneSource.park => 'Estimated activation zone — OSM boundary${s.fromCache ? ' (saved)' : ''}',
        };
      case ZoneStatus.unavailable:
        if (plan.source != ZoneSource.park) return null;
        return switch (s.reason) {
          ZoneUnavailable.offline => 'Boundary unavailable — offline',
          ZoneUnavailable.busy => 'Boundary unavailable — lookup service busy',
          ZoneUnavailable.notSaved => 'Boundary unavailable — not saved on this device',
          _ => 'Boundary unavailable — not found in OpenStreetMap',
        };
    }
  }

  static bool _zoneOfficial(ZoneState s) {
    final h = s.hit;
    if (h == null || !h.isRef) return true;
    return ruleFor(h.category, h.ref!.ref)?.zoneVerified ?? true;
  }

  void _copy(BuildContext ctx, String text) {
    Clipboard.setData(ClipboardData(text: text));
    HapticFeedback.lightImpact();
    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
      content: Text('Copied: $text', style: TextStyle(color: Palette.of(dayMode).textSecondary)),
      backgroundColor: Palette.of(dayMode).snackBg,
      duration: const Duration(milliseconds: 1400),
      behavior: SnackBarBehavior.floating,
    ));
  }

  @override
  Widget build(BuildContext ctx) {
    if (hit.category == PoiCategory.playground) {
      return PlaygroundDetailSheet(
          hit: hit,
          dayMode: dayMode,
          position: position,
          speedUnit: speedUnit,
          coordFormat: coordFormat,
          locatorType: locatorType,
          bottomInset: bottomInset);
    }
    final pal = Palette.of(dayMode);
    final ref = hit.ref!;
    final rule = ruleFor(hit.category, hit.ref?.ref);
    final pageUrl = refPageUrl(hit.category, ref);
    final color = pal.poi(hit.category);
    final label = pal.textDim;
    final value = pal.textPrimary;

    Widget row(String l, String v, {VoidCallback? onTap}) => InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(width: 110, child: Text(l, style: TextStyle(fontSize: 13, color: label))),
              Expanded(child: Text(v, style: TextStyle(fontSize: 14, color: value))),
            ]),
          ),
        );

    Widget section(String t) => Padding(
          padding: const EdgeInsets.only(top: 16, bottom: 4),
          child: Text(t.toUpperCase(),
              style: TextStyle(fontSize: 11, color: label, letterSpacing: 2, fontWeight: FontWeight.w700)),
        );

    final loc = locatorType == LocatorType.maidenhead
        ? maidenhead(ref.lat, ref.lon)
        : mgrs(ref.lat, ref.lon);

    String zoneText(ActivationRule r) => switch (r.zone) {
          ZoneKind.vertical => 'Within ${r.zoneMeters} m vertically of the summit',
          ZoneKind.radius => r.zoneFromPoint
              ? 'Within ${r.zoneMeters} m of the object${r.zoneVerified ? '' : ' (size not official)'}'
              : 'Within ${r.zoneMeters} m (see note)',
          ZoneKind.insideArea => 'Inside the reference boundary',
          ZoneKind.onIsland => 'On an island of the group',
          ZoneKind.unknown => r.verified ? 'Varies per reference — see note' : 'Not confirmed — check the rules',
        };

    final est = (rule != null && rule.zone == ZoneKind.vertical && position != null)
        ? estimateVerticalZone(
            summitAltM: ref.altM, gpsAltM: position!.altitude,
            distKm: hit.distKm, zoneMeters: rule.zoneMeters)
        : null;
    final inRadius = (rule != null && position != null) ? inRadiusZone(rule, hit.distKm) : null;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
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
              child: Container(width: 36, height: 4,
                  decoration: BoxDecoration(color: pal.border, borderRadius: BorderRadius.circular(2))),
            ),
            const SizedBox(height: 12),
            Row(children: [
              PoiTag(hit.category, dayMode: dayMode, fontSize: 12),
              const SizedBox(width: 10),
              // One line, shrunk to fit: an ID must never break mid-ID.
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(ref.ref,
                      key: const ValueKey('refDetailId'),
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: color)),
                ),
              ),
              PoiRatingControl(category: hit.category, id: hit.userId, dayMode: dayMode),
            ]),
            const SizedBox(height: 4),
            Text(ref.name, style: TextStyle(fontSize: 18, color: value, fontWeight: FontWeight.w600)),
            if (ref.extra.isNotEmpty && ref.bbox == null)
              Text(ref.extra, style: TextStyle(fontSize: 13, color: label)),
            if (position != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('${hit.bearingDeg.round()}°  ·  ${formatDistanceUnit(hit.distKm, speedUnit)}',
                    style: TextStyle(fontSize: 14, color: pal.poiSub(hit.category))),
              ),

            if (hit.category.isReference)
              RefActivationBlock(category: hit.category, ref: ref.ref, dayMode: dayMode),

            if (hit.category.isReference)
              Builder(builder: (_) {
                final radius = playgroundSearchRadiusM(rule);
                return PlaygroundsNearLine(
                  lat: ref.lat,
                  lon: ref.lon,
                  radiusM: radius,
                  dayMode: dayMode,
                  speedUnit: speedUnit,
                  onTap: (hits) => onShowPlaygrounds != null
                      ? onShowPlaygrounds!(hits, radius)
                      : showPlaygroundList(ctx,
                          title: PlaygroundsNearLine.text(radius, speedUnit, count: hits.length,
                              nearestM: hits.first.distKm * 1000),
                          subtitle: 'Distances from ${ref.ref}. Data © OpenStreetMap contributors.',
                          hits: hits,
                          dayMode: dayMode,
                          position: position,
                          speedUnit: speedUnit,
                          coordFormat: coordFormat,
                          locatorType: locatorType),
                );
              }),

            PoiNoteBlock(category: hit.category, id: hit.userId, title: ref.ref, dayMode: dayMode),

            section('Location'),
            row('Latitude', formatLatF(ref.lat, coordFormat), onTap: () => _copy(ctx, hit.coordsText)),
            row('Longitude', formatLonF(ref.lon, coordFormat), onTap: () => _copy(ctx, hit.coordsText)),
            row(locatorType == LocatorType.maidenhead ? 'Locator' : 'MGRS', loc,
                onTap: () => _copy(ctx, loc)),
            if (ref.altM > 0) row('Altitude', formatAlt(ref.altM.toDouble(), speedUnit)),
            if (ref.bbox != null)
              row('Group area', 'lat ${ref.bbox!.latMin}…${ref.bbox!.latMax}, '
                  'lon ${ref.bbox!.lonMin}…${ref.bbox!.lonMax}'),

            section('Activation'),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: RefRuleChips(hit: hit, dayMode: dayMode, fontSize: 15, position: position),
            ),
            if (ref.points > 0)
              row('Points', ref.bonus > 0 ? '${ref.points}  (+${ref.bonus} winter bonus)' : '${ref.points}'),
            if (rule != null) ...[
              row('Zone', zoneText(rule)),
              if (zone != null)
                ValueListenableBuilder<ZoneState>(
                  valueListenable: zone!,
                  builder: (_, s, __) {
                    final same = s.hit?.ref?.ref == ref.ref && s.hit?.category == hit.category;
                    final t = same ? zoneMapText(s) : null;
                    return t == null
                        ? const SizedBox.shrink()
                        : KeyedSubtree(key: const ValueKey('zoneMapText'), child: row('On the map', t));
                  },
                ),
              if (zoneActions != null) zoneActions!,
              row('QSOs needed', rule.minQsos == null
                  ? (rule.verified ? 'No fixed minimum' : 'Check the rules')
                  : '${rule.minQsos}${rule.cumulative ? ' (may be accumulated)' : ''}'),
              if (est != null)
                row('Your position',
                    '${est.deltaM >= 0 ? '+' : '−'}${est.deltaM.abs().round()} m vs summit — '
                    '${est.likelyInZone ? 'likely inside' : 'likely below'} the zone'),
              if (inRadius != null)
                row('Your position',
                    '${formatDistanceUnit(hit.distKm, speedUnit)} away — '
                    '${inRadius ? 'inside' : 'outside'} the ${rule.zoneMeters} m zone'),
              // The rule summary opens the program's checklist guide.
              InkWell(
                key: const ValueKey('ruleGuide'),
                onTap: () => openProgramGuide(ctx, category: hit.category, ref: ref.ref, dayMode: dayMode),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Text.rich(
                    TextSpan(children: [
                      TextSpan(text: rule.note),
                      TextSpan(
                          text: '  Checklist ›',
                          style: TextStyle(color: color, fontWeight: FontWeight.w700)),
                    ]),
                    style: TextStyle(fontSize: 13, color: value, height: 1.35),
                  ),
                ),
              ),
              if (est != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    'Estimate from GPS altitude (typically ±10–20 m). '
                    'Confirm with the summit\'s activation-zone map.',
                    style: TextStyle(fontSize: 12, color: label, fontStyle: FontStyle.italic)),
                ),
              if (!rule.verified)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text('Numbers for this program are not yet confirmed — check the official rules.',
                      style: TextStyle(fontSize: 12, color: pal.stale)),
                ),
            ],

            const SizedBox(height: 20),
            Wrap(spacing: 10, runSpacing: 8, children: [
              if (pageUrl != null)
                OutlinedButton.icon(
                  key: const ValueKey('refPageButton'),
                  onPressed: () => launchUrl(pageUrl, mode: LaunchMode.externalApplication),
                  icon: Icon(Icons.open_in_new, size: 18, color: color),
                  label: Text('Reference page',
                      style: TextStyle(color: color, fontWeight: FontWeight.w700)),
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(color: color, width: 1.5),
                    overlayColor: pal.rippleMuted,
                  ),
                ),
              _button(pal, Icons.content_copy, 'Copy coordinates', () => _copy(ctx, hit.coordsText)),
              _button(pal, Icons.map_outlined, 'Open in map', () => launchUrl(
                  mapLinkFor(ref.lat, ref.lon, '${ref.ref} ${ref.name}', web: kIsWeb),
                  mode: LaunchMode.externalApplication)),
              if (rule != null)
                _button(pal, Icons.gavel_outlined, 'Rules', () => launchUrl(Uri.parse(rule.rulesUrl),
                    mode: LaunchMode.externalApplication)),
              if (refSources[hit.category] != null)
                _button(pal, Icons.public, 'Program site', () => launchUrl(
                    Uri.parse(refSources[hit.category]!.homepage), mode: LaunchMode.externalApplication)),
            ]),
          ],
        ),
      ),
    );
  }

  Widget _button(Palette pal, IconData icon, String text, VoidCallback onTap) => OutlinedButton.icon(
        onPressed: onTap,
        icon: Icon(icon, size: 18, color: pal.textSecondary),
        label: Text(text, style: TextStyle(color: pal.textSecondary)),
        style: OutlinedButton.styleFrom(
          side: BorderSide(color: pal.border),
          overlayColor: pal.rippleMuted,
        ),
      );
}

/// "Open in map" target: the Android `geo:` intent (any installed map app) on
/// the phone; on the web there is no geo: handler, so an OpenStreetMap page
/// centred on the point instead.
Uri mapLinkFor(double lat, double lon, String label, {required bool web}) => web
    ? Uri.parse('https://www.openstreetmap.org/?mlat=$lat&mlon=$lon#map=15/$lat/$lon')
    : Uri.parse('geo:$lat,$lon?q=$lat,$lon(${Uri.encodeComponent(label)})');
