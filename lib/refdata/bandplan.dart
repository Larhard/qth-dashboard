/// Band plans (phone and web planner): the IARU band plans the app bundles
/// (`assets/bandplan/`), the user's bandplan settings and the pure logic on
/// them — frequency lookup, licence / mode verdicts, the ITU region of a
/// position and the "quick" calling-frequency lines for portable use. Pure
/// Dart (web-safe, Flutter-free); loading and persistence live in
/// `services/bandplan_service.dart`.
///
/// Files:
///  * `assets/bandplan/index.json` — one entry per plan: id, name, ITU region,
///    file, licence preset ids ([BandplanIndex]).
///  * `assets/bandplan/<id>.json` — one plan ([Bandplan]). Frequencies are
///    written in the band's unit (kHz or MHz) as in the source; the parser
///    turns them into integer Hz so comparisons are exact.
///
/// Format of a plan (format 1): `{format, id, region, version, title, source,
/// attribution, disclaimer, modes[{id,label,hint}], types{type:{label,
/// modes[]}}, licences[{id,label,note}], generalNotes[], bands[{id, name,
/// rangeFrom, rangeTo, unit, segments[{from,to,type,label,desc,modes?}],
/// centres[{text,freq?,to?,modes[],emergency?,highlight?}], info, notes?,
/// licence{<presetId>:{allowed,power?}}}]}`. A segment's `modes` overrides
/// its type's default modes. Texts may use `**bold**` (highlight).
library;

import 'dart:convert';
import 'dart:math' as math;

// ── Modes ────────────────────────────────────────────────────────────────────

/// What the user can operate; segments and centres list the modes they suit.
enum BandMode {
  cw('cw', 'CW', 'Morse'),
  ssb('ssb', 'SSB', 'LSB / USB phone'),
  am('am', 'AM', 'AM phone'),
  fm('fm', 'FM', 'FM phone, simplex and repeaters'),
  digital('digital', 'Digital', 'Narrow data: FT8, FT4, PSK, RTTY, WSPR, APRS'),
  digitalWide('digitalWide', 'Wide data', 'Packet, high-speed data, wideband digital'),
  sstv('sstv', 'SSTV', 'Slow-scan TV'),
  dv('dv', 'DV', 'Digital voice: D-STAR, DMR, C4FM, FreeDV'),
  atv('atv', 'ATV', 'Amateur TV, DATV'),
  satellite('satellite', 'Satellite', 'Satellite up- and downlinks, ISS'),
  beacon('beacon', 'Beacons', 'Beacon sub-bands (listen; transmit only as a beacon)');

  final String id;
  final String label;
  final String hint;
  const BandMode(this.id, this.label, this.hint);

  static BandMode? byId(String? id) {
    for (final m in values) {
      if (m.id == id) return m;
    }
    return null;
  }

  static Set<BandMode> parseList(Object? raw) => {
        if (raw is List)
          for (final x in raw)
            if (byId('$x') case final m?) m,
      };
}

// ── Plan ─────────────────────────────────────────────────────────────────────

int _hz(Object? v, int mult) => ((v as num).toDouble() * mult).round();

int _mult(String unit) => switch (unit) {
      'kHz' => 1000,
      'MHz' => 1000000,
      'GHz' => 1000000000,
      _ => throw FormatException('unknown unit $unit'),
    };

class BandSegment {
  final int fromHz;
  final int toHz;

  /// cw | nb | dig | all | fm | rep | bcn | sat | x
  final String type;
  final String label;
  final String desc;

  /// Effective modes (the segment's own list, else its type's).
  final Set<BandMode> modes;
  const BandSegment(this.fromHz, this.toHz, this.type, this.label, this.desc, this.modes);

  bool contains(int hz) => hz >= fromHz && hz < toHz;
}

class BandCentre {
  final String text;
  final int? freqHz;
  final int? toHz;
  final Set<BandMode> modes;
  final bool emergency;
  final bool highlight;

  /// False: customary or not confirmed in an official plan (shown with an
  /// "unverified" marker).
  final bool verified;
  const BandCentre(this.text, this.freqHz, this.toHz, this.modes,
      {this.emergency = false, this.highlight = false, this.verified = true});

  /// Shown for [modes]: emergency centres and general notes (no modes)
  /// always, others when they share a mode.
  bool visibleFor(Set<BandMode> userModes) => emergency || modes.isEmpty || modes.any(userModes.contains);
}

/// Part of a band a licence may use, and how (US sub-bands by class).
class LicenceRange {
  final int fromHz;
  final int toHz;

  /// "CW and data" …
  final String use;
  final Set<BandMode> modes;
  const LicenceRange(this.fromHz, this.toHz, this.use, this.modes);

  bool contains(int hz) => hz >= fromHz && hz <= toHz;
}

class LicenceGrant {
  final bool allowed;
  final String? power;

  /// Empty: the whole band, every mode.
  final List<LicenceRange> ranges;
  const LicenceGrant(this.allowed, this.power, [this.ranges = const []]);
}

class Band {
  final String id;
  final String name;
  final int fromHz;
  final int toHz;

  /// Display unit of the source (kHz or MHz).
  final String unit;
  final List<BandSegment> segments;
  final List<BandCentre> centres;
  final String info;
  final String? notes;
  final Map<String, LicenceGrant> licence;
  const Band({
    required this.id,
    required this.name,
    required this.fromHz,
    required this.toHz,
    required this.unit,
    required this.segments,
    required this.centres,
    required this.info,
    this.notes,
    required this.licence,
  });

  /// Edges inclusive: the band's top edge belongs to it.
  bool contains(int hz) => hz >= fromHz && hz <= toHz;

  /// The segment at [hz] (a boundary belongs to the upper segment; the
  /// band's top edge to the last one), or null in a gap / outside.
  BandSegment? segmentAt(int hz) {
    for (final s in segments) {
      if (s.contains(hz)) return s;
    }
    if (segments.isNotEmpty && segments.last.toHz == hz) return segments.last;
    return null;
  }

  String format(int hz) => formatFrequency(hz, unit);
}

class LicencePreset {
  final String id;
  final String label;
  final String note;
  const LicencePreset(this.id, this.label, this.note);
}

class SegmentType {
  final String label;
  final Set<BandMode> modes;
  const SegmentType(this.label, this.modes);
}

class Bandplan {
  static const formatVersion = 1;

  final String id;
  final int region;
  final String version;
  final String title;
  final String source;
  final String attribution;
  final String disclaimer;
  final Map<String, SegmentType> types;
  final List<LicencePreset> licences;
  final List<String> generalNotes;
  final List<Band> bands;

  const Bandplan({
    required this.id,
    required this.region,
    required this.version,
    required this.title,
    required this.source,
    required this.attribution,
    required this.disclaimer,
    required this.types,
    required this.licences,
    required this.generalNotes,
    required this.bands,
  });

  static Bandplan parse(String text) => fromJson(jsonDecode(text) as Map<String, dynamic>);

  static Bandplan fromJson(Map<String, dynamic> j) {
    final format = j['format'];
    if (format != formatVersion) throw FormatException('unsupported bandplan format $format');
    final types = <String, SegmentType>{
      for (final e in (j['types'] as Map).entries)
        '${e.key}': SegmentType('${(e.value as Map)['label']}', BandMode.parseList((e.value as Map)['modes'])),
    };
    final bands = <Band>[];
    for (final b in (j['bands'] as List).cast<Map>()) {
      final unit = '${b['unit']}';
      final m = _mult(unit);
      bands.add(Band(
        id: '${b['id']}',
        name: '${b['name']}',
        fromHz: _hz(b['rangeFrom'], m),
        toHz: _hz(b['rangeTo'], m),
        unit: unit,
        segments: [
          for (final s in (b['segments'] as List).cast<Map>())
            BandSegment(
              _hz(s['from'], m),
              _hz(s['to'], m),
              '${s['type']}',
              '${s['label'] ?? ''}',
              '${s['desc'] ?? ''}',
              s['modes'] != null
                  ? BandMode.parseList(s['modes'])
                  : (types['${s['type']}']?.modes ?? const <BandMode>{}),
            ),
        ],
        centres: [
          for (final c in (b['centres'] as List).cast<Map>())
            BandCentre(
              '${c['text']}',
              c['freq'] == null ? null : _hz(c['freq'], m),
              c['to'] == null ? null : _hz(c['to'], m),
              BandMode.parseList(c['modes']),
              emergency: c['emergency'] == true,
              highlight: c['highlight'] == true,
              verified: c['verified'] != false,
            ),
        ],
        info: '${b['info'] ?? ''}',
        notes: b['notes'] as String?,
        licence: {
          for (final e in ((b['licence'] as Map?) ?? const {}).entries)
            '${e.key}': LicenceGrant(
                (e.value as Map)['allowed'] == true,
                (e.value as Map)['power'] as String?,
                [
                  for (final r in (((e.value as Map)['ranges'] as List?) ?? const []).cast<Map>())
                    LicenceRange(_hz(r['from'], m), _hz(r['to'], m), '${r['use'] ?? ''}', BandMode.parseList(r['modes'])),
                ]),
        },
      ));
    }
    return Bandplan(
      id: '${j['id'] ?? ''}',
      region: (j['region'] as num?)?.toInt() ?? 0,
      version: '${j['version'] ?? ''}',
      title: '${j['title'] ?? ''}',
      source: '${j['source'] ?? ''}',
      attribution: '${j['attribution'] ?? ''}',
      disclaimer: '${j['disclaimer'] ?? ''}',
      types: types,
      licences: [
        for (final l in ((j['licences'] as List?) ?? const []).cast<Map>())
          LicencePreset('${l['id']}', '${l['label']}', '${l['note'] ?? ''}'),
      ],
      generalNotes: [for (final n in ((j['generalNotes'] as List?) ?? const [])) '$n'],
      bands: bands,
    );
  }

  Band? bandById(String id) {
    for (final b in bands) {
      if (b.id == id) return b;
    }
    return null;
  }

  LicencePreset? preset(String id) {
    for (final l in licences) {
      if (l.id == id) return l;
    }
    return null;
  }

  /// Bands containing [hz] (normally one).
  Band? bandAt(int hz) {
    for (final b in bands) {
      if (b.contains(hz)) return b;
    }
    return null;
  }

  /// Structural problems (empty when the plan is sound): bands ordered and
  /// non-overlapping, segments ordered, non-overlapping and inside their
  /// band (gaps allowed — the source has guard gaps), known segment types,
  /// centres inside their band, licence presets declared.
  List<String> validate() {
    final p = <String>[];
    if (bands.isEmpty) p.add('no bands');
    final ids = <String>{};
    Band? prev;
    for (final b in bands) {
      if (!ids.add(b.id)) p.add('${b.id}: duplicate id');
      if (b.fromHz >= b.toHz) p.add('${b.id}: empty range');
      if (prev != null && b.fromHz <= prev.toHz) p.add('${b.id}: overlaps or precedes ${prev.id}');
      prev = b;
      var at = b.fromHz;
      for (final s in b.segments) {
        if (s.fromHz < at) p.add('${b.id}: segment ${s.fromHz} overlaps the previous one or starts below the band');
        if (s.toHz <= s.fromHz) p.add('${b.id}: segment ${s.fromHz} is empty');
        if (s.toHz > b.toHz) p.add('${b.id}: segment ${s.fromHz} ends above the band');
        if (!types.containsKey(s.type)) p.add('${b.id}: unknown segment type ${s.type}');
        at = s.toHz;
      }
      for (final c in b.centres) {
        final f = c.freqHz;
        if (f != null && !b.contains(f)) p.add('${b.id}: centre "${c.text}" outside the band');
        final t = c.toHz;
        if (t != null && (f == null || t < f || !b.contains(t))) p.add('${b.id}: centre "${c.text}" bad range');
      }
      for (final e in b.licence.entries) {
        if (preset(e.key) == null) p.add('${b.id}: licence ${e.key} not declared');
        for (final r in e.value.ranges) {
          if (r.fromHz >= r.toHz || !b.contains(r.fromHz) || !b.contains(r.toHz)) {
            p.add('${b.id}: licence ${e.key} range ${r.fromHz} outside the band');
          }
        }
      }
    }
    return p;
  }
}

// ── Index ────────────────────────────────────────────────────────────────────

class BandplanIndexEntry {
  final String id;
  final String name;
  final int region;
  final String file;
  final List<String> licences;
  const BandplanIndexEntry(this.id, this.name, this.region, this.file, this.licences);
}

class BandplanIndex {
  final List<BandplanIndexEntry> plans;
  const BandplanIndex(this.plans);

  static BandplanIndex parse(String text) {
    final j = jsonDecode(text) as Map<String, dynamic>;
    return BandplanIndex([
      for (final p in (j['plans'] as List).cast<Map>())
        BandplanIndexEntry('${p['id']}', '${p['name']}', (p['region'] as num).toInt(), '${p['file']}',
            [for (final l in ((p['licences'] as List?) ?? const [])) '$l']),
    ]);
  }

  /// The first plan for [region], or null.
  BandplanIndexEntry? forRegion(int region) {
    for (final p in plans) {
      if (p.region == region) return p;
    }
    return null;
  }
}

// ── ITU region ───────────────────────────────────────────────────────────────

// Lines A, B and C of ITU Radio Regulations Art. 5 (Nos. 5.2–5.6) as
// reproduced in 47 CFR 2.104(b), points [lat, lon] from north to south with
// the great-circle arcs densified (longitude is interpolated linearly in
// latitude). The former-USSR / Mongolia / Turkey southern edge east of line A
// and Iran west of line A are hand-digitised outlines (tens of km error).
const _lineA = <List<double>>[[90, 40], [40, 40], [36.18, 45.73], [32.11, 50.91], [27.85, 55.64], [23.44, 60], [-90, 60]];
const _lineB = <List<double>>[
  [90, -10], [72, -10], [68.9, -20.58], [65.31, -28.39], [61.42, -34.26], [57.32, -38.8], [53.1, -42.41],
  [48.79, -45.37], [44.42, -47.86], [40, -50], [35.29, -45.9], [30.46, -42.25], [25.53, -38.96], [20.54, -35.92],
  [15.5, -33.08], [10.42, -30.38], [5.32, -27.76], [0.21, -25.19], [-4.9, -22.61], [-10, -20], [-90, -20],
];
const _lineC = <List<double>>[
  [90, -168.97], [65.5, -168.97], [63.34, -175.11], [60.95, 179.65], [58.39, 175.16], [55.69, 171.3],
  [52.89, 167.94], [50, 165], [45.35, 169.71], [40.53, 173.69], [35.59, 177.13], [30.57, -179.83],
  [25.49, -177.1], [20.35, -174.59], [15.19, -172.24], [10, -170], [10, -120], [-90, -120],
];
const _r1SouthEdgeEastOfA = <List<double>>[
  [37.1, 40], [37.1, 42.4], [37.2, 44.8], [38.4, 44.4], [39.7, 44.8], [38.9, 46], [38.4, 48], [38.4, 48.9],
  [39, 50], [37.3, 53.9], [38.2, 57.3], [36.6, 61.2], [35.6, 61.3], [37.3, 66.5], [37.2, 69], [36.7, 71.5],
  [37.2, 75], [39.6, 73.8], [40.4, 76], [42, 80], [45, 80.2], [47, 83], [49.2, 87.8], [46.5, 91], [42.7, 96],
  [41.6, 105], [43.5, 111], [46.6, 117], [47.8, 120], [49.5, 117.8], [53.4, 121], [53.4, 123.5], [50, 127.5],
  [47.7, 131], [48.4, 135], [45, 131], [42.3, 130.7], [42, 133], [45.7, 141], [43.3, 146], [50, 157], [50, 165],
];
const _iranWestOfA = <List<double>>[
  [39.7, 44.8], [38.9, 46], [38.4, 48], [38.4, 48.9], [37.5, 50], [37.3, 53.9], [38.2, 57.3], [36.6, 61.2],
  [25, 61.6], [25.3, 57.5], [26.7, 56], [27, 52], [30, 48.5], [33, 46], [35.9, 45.4], [37.2, 44.8],
];

double _to360(double lon) => lon < 0 ? lon + 360 : lon;

/// Longitude of [line] at [lat] (0..360 when [in360]).
double _lineLon(List<List<double>> line, double lat, {bool in360 = false}) {
  double lonOf(List<double> p) => in360 ? _to360(p[1]) : p[1];
  for (var i = 0; i + 1 < line.length; i++) {
    final a = line[i], b = line[i + 1];
    if (lat <= a[0] && lat >= b[0]) {
      if (a[0] == b[0]) return lonOf(a);
      final t = (a[0] - lat) / (a[0] - b[0]);
      return lonOf(a) + (lonOf(b) - lonOf(a)) * t;
    }
  }
  return lonOf(line.last);
}

/// Ray casting in (lon, lat), longitudes 0..360.
bool _inPolygon(List<List<double>> poly, double lat, double lon360) {
  var inside = false;
  for (var i = 0, j = poly.length - 1; i < poly.length; j = i++) {
    final yi = poly[i][0], xi = _to360(poly[i][1]), yj = poly[j][0], xj = _to360(poly[j][1]);
    if ((yi > lat) != (yj > lat) && lon360 < (xj - xi) * (lat - yi) / (yj - yi) + xi) inside = !inside;
  }
  return inside;
}

/// Region 1 east of line A: north of the former-USSR / Mongolia / Turkey
/// southern edge, closed by line C (Bering Strait) and the North Pole.
final List<List<double>> _r1EastOfA = [
  ..._r1SouthEdgeEastOfA,
  for (final p in _lineC.take(8).toList().reversed)
    if (p[0] > 50) p,
  const [90, -168.97],
  const [90, 40],
];

/// ITU region (1, 2 or 3) of a position, from the treaty lines A, B and C
/// and APPROXIMATE country outlines (former USSR, Mongolia, Turkey, Iran —
/// tens of km near those borders): users can always pick the region by hand.
/// Region 2 lies between lines B and C; Region 1 between B and A (Iran
/// excepted) plus the former USSR / Mongolia / Turkey east of A; Region 3
/// the rest.
int ituRegion(double lat, double lon) {
  lon = ((lon + 180) % 360 + 360) % 360 - 180; // [-180, 180)
  final lon360 = _to360(lon);
  final b = _to360(_lineLon(_lineB, lat));
  final c = _lineLon(_lineC, lat, in360: true);
  if (lon360 > c && lon360 < b) return 2;
  final a = _lineLon(_lineA, lat);
  if (lon >= _lineLon(_lineB, lat) && lon <= a) return _inPolygon(_iranWestOfA, lat, lon360) ? 3 : 1;
  return _inPolygon(_r1EastOfA, lat, lon360) ? 1 : 3;
}

// ── Frequencies ──────────────────────────────────────────────────────────────

/// "14074 kHz" / "145.500 MHz" (MHz with at least 3 decimals; trailing
/// zeros beyond that trimmed).
String formatFrequency(int hz, String unit) {
  if (unit == 'kHz') {
    final s = (hz / 1000).toStringAsFixed(3);
    return '${_trim(s, 0)} kHz';
  }
  final s = (hz / 1000000).toStringAsFixed(6);
  return '${_trim(s, 3)} MHz';
}

String _trim(String s, int keep) {
  final dot = s.indexOf('.');
  var end = s.length;
  while (end > dot + keep + 1 && s[end - 1] == '0') {
    end--;
  }
  if (end == dot + 1) end = dot; // no decimals left
  return s.substring(0, end);
}

/// The frequencies [input] may mean, most likely first (Hz). An explicit
/// unit (k / kHz, M / MHz, G / GHz) gives one; a bare number gives several:
/// below 1000 it is read as MHz, then kHz, then GHz ("14.074", "136",
/// "10.368"); from 1000 as kHz, then MHz ("7074", "1296.2"). Decimal comma
/// and spaces are accepted. Empty or not a number: empty list.
List<int> frequencyCandidates(String input) {
  final m = RegExp(r'^\s*([0-9][0-9 ]*(?:[.,][0-9]*)?)\s*([kKmMgG])?(?:[hH][zZ])?\s*$').firstMatch(input);
  if (m == null) return const [];
  final x = double.tryParse(m.group(1)!.replaceAll(' ', '').replaceAll(',', '.'));
  if (x == null || x <= 0) return const [];
  int hz(int mult) => (x * mult).round();
  switch (m.group(2)?.toLowerCase()) {
    case 'k':
      return [hz(1000)];
    case 'm':
      return [hz(1000000)];
    case 'g':
      return [hz(1000000000)];
  }
  return x < 1000 ? [hz(1000000), hz(1000), hz(1000000000)] : [hz(1000), hz(1000000)];
}

// ── Settings ────────────────────────────────────────────────────────────────

/// The user's bandplan settings (persisted as JSON; shared by every screen).
class BandplanConfig {
  /// 0 = automatic (ITU region of the position), else 1 / 2 / 3.
  final int region;

  /// Region last used (automatic choice with a position, or a manual pick):
  /// used by "automatic" when there is no position.
  final int lastRegion;

  /// Licence per plan id: a preset id of that plan, [custom] or [all].
  /// Plans without an entry use [all].
  final Map<String, String> licences;

  /// Band ids available with [custom] (shared by the plans; band ids such as
  /// "20m" are the same in every region).
  final Set<String> customBands;
  final Set<BandMode> modes;

  static const custom = 'custom';
  static const all = 'all';

  /// Defaults: automatic region (Region 1 until a position is known); Region
  /// 1: Polish category 1, other regions: every band; the common portable
  /// modes (CW, SSB, AM, FM, Digital, SSTV, DV).
  static const defaultModes = {
    BandMode.cw,
    BandMode.ssb,
    BandMode.am,
    BandMode.fm,
    BandMode.digital,
    BandMode.sstv,
    BandMode.dv,
  };
  static const defaults = BandplanConfig(
      region: 0, lastRegion: 1, licences: {'iaru_r1': 'pl_kat1'}, customBands: {}, modes: defaultModes);

  const BandplanConfig({
    required this.region,
    required this.lastRegion,
    required this.licences,
    required this.customBands,
    required this.modes,
  });

  String licenceFor(String planId) => licences[planId] ?? all;

  BandplanConfig withLicence(String planId, String licence) =>
      copyWith(licences: {...licences, planId: licence});

  BandplanConfig copyWith(
          {int? region, int? lastRegion, Map<String, String>? licences, Set<String>? customBands, Set<BandMode>? modes}) =>
      BandplanConfig(
        region: region ?? this.region,
        lastRegion: lastRegion ?? this.lastRegion,
        licences: licences ?? this.licences,
        customBands: customBands ?? this.customBands,
        modes: modes ?? this.modes,
      );

  Map<String, Object?> toJson() => {
        'region': region,
        'lastRegion': lastRegion,
        'licences': licences,
        'bands': [...customBands]..sort(),
        'modes': [for (final m in BandMode.values) if (modes.contains(m)) m.id],
      };

  /// Unknown or damaged values fall back to [defaults] field by field.
  static BandplanConfig fromJson(Object? raw) {
    if (raw is! Map) return defaults;
    int reg(Object? v, int min, int fb) => v is num && v.toInt() >= min && v.toInt() <= 3 ? v.toInt() : fb;
    final lic = raw['licences'];
    return BandplanConfig(
      region: reg(raw['region'], 0, defaults.region),
      lastRegion: reg(raw['lastRegion'], 1, defaults.lastRegion),
      licences: lic is Map
          ? {for (final e in lic.entries) if (e.value is String && '${e.value}'.isNotEmpty) '${e.key}': e.value as String}
          : defaults.licences,
      customBands: {if (raw['bands'] is List) for (final b in raw['bands'] as List) '$b'},
      modes: raw['modes'] is List ? BandMode.parseList(raw['modes']) : defaults.modes,
    );
  }

  static bool _sameMap(Map<String, String> a, Map<String, String> b) =>
      a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

  @override
  bool operator ==(Object other) =>
      other is BandplanConfig &&
      other.region == region &&
      other.lastRegion == lastRegion &&
      _sameMap(other.licences, licences) &&
      other.customBands.length == customBands.length &&
      other.customBands.containsAll(customBands) &&
      other.modes.length == modes.length &&
      other.modes.containsAll(modes);

  @override
  int get hashCode => Object.hash(region, lastRegion, licences.length, customBands.length, modes.length);
}

/// Which region the settings pick, and why ("Auto: Region 1 from your position").
({int region, String reason}) resolveRegion(BandplanConfig c, {double? lat, double? lon, String from = 'your position'}) {
  if (c.region != 0) return (region: c.region, reason: 'Region ${c.region} (chosen)');
  if (lat != null && lon != null) {
    final r = ituRegion(lat, lon);
    return (region: r, reason: 'Auto: Region $r from $from');
  }
  return (region: c.lastRegion, reason: 'Auto: Region ${c.lastRegion} (last used — no position)');
}

/// The settings applied to one plan.
class BandplanView {
  final Bandplan plan;
  final BandplanConfig config;
  const BandplanView(this.plan, this.config);

  String get licence => config.licenceFor(plan.id);
  bool get isCustom => licence == BandplanConfig.custom;

  /// Every band (no licence preset) — also when the stored preset is not
  /// one of this plan's.
  bool get isAll => !isCustom && preset == null;

  /// The licence preset in use, or null (custom / all bands).
  LicencePreset? get preset => plan.preset(licence);

  /// One-line name of the licence choice.
  String get licenceLabel => isCustom ? 'Custom bands' : (preset?.label ?? 'All bands');

  bool available(Band b) {
    if (isCustom) return config.customBands.contains(b.id);
    final p = preset;
    if (p == null) return true;
    return b.licence[p.id]?.allowed ?? false;
  }

  LicenceGrant? grant(Band b) {
    final p = preset;
    return p == null ? null : b.licence[p.id];
  }

  String? power(Band b) => grant(b)?.power;

  List<Band> get availableBands => [for (final b in plan.bands) if (available(b)) b];

  bool usable(BandSegment s) => s.modes.any(config.modes.contains);

  List<BandCentre> centres(Band b) => [for (final c in b.centres) if (c.visibleFor(config.modes)) c];

  /// Up to [max] centres with a frequency for the quick view, for the user's
  /// modes: highlighted (calling / QRP) first, then FT8 / FT4, then other
  /// plan centres, then customary (unverified) ones; shown in frequency
  /// order. Emergency centres are listed separately ([emergencyCentres]).
  List<BandCentre> quickCentres(Band b, {int max = 5}) {
    int rank(BandCentre c) =>
        c.highlight ? 0 : (RegExp(r'\bFT[48]\b').hasMatch(c.text) ? 1 : (c.verified ? 2 : 3));
    final list = [
      for (final c in b.centres)
        if (c.freqHz != null && !c.emergency && c.modes.isNotEmpty && c.modes.any(config.modes.contains)) c
    ]..sort((a, z) {
        final r = rank(a) - rank(z);
        return r != 0 ? r : a.freqHz!.compareTo(z.freqHz!);
      });
    return list.take(max).toList()..sort((a, z) => a.freqHz!.compareTo(z.freqHz!));
  }

  List<BandCentre> emergencyCentres(Band b) => [for (final c in b.centres) if (c.emergency) c];

  /// Looks [input] up: the most likely reading that falls in a band (see
  /// [frequencyCandidates]); if none does, the first reading.
  FrequencyLookup lookup(String input) {
    final cands = frequencyCandidates(input);
    if (cands.isEmpty) return const FrequencyLookup.invalid();
    final inBand = [for (final hz in cands) if (plan.bandAt(hz) case final b?) (hz: hz, band: b)];
    if (inBand.isEmpty) {
      final hz = cands.first;
      Band? nearest;
      var best = 0;
      for (final b in plan.bands) {
        final d = hz < b.fromHz ? b.fromHz - hz : hz - b.toHz;
        if (nearest == null || d < best) {
          nearest = b;
          best = d;
        }
      }
      return FrequencyLookup(hz: hz, nearestBand: nearest);
    }
    final hit = inBand.first;
    final b = hit.band;
    final seg = b.segmentAt(hit.hz);
    final g = grant(b);
    LicenceRange? range;
    if (g != null) {
      for (final r in g.ranges) {
        if (r.contains(hit.hz)) range = r;
      }
    }
    final inLicence = available(b) && (g == null || g.ranges.isEmpty || range != null);
    final near = [
      for (final c in b.centres)
        if (c.freqHz != null && c.visibleFor(config.modes)) c
    ]..sort((a, z) => _dist(a, hit.hz).compareTo(_dist(z, hit.hz)));
    return FrequencyLookup(
      hz: hit.hz,
      band: b,
      segment: seg,
      inLicence: inLicence,
      licenceRange: range,
      power: power(b),
      usableModes: seg == null
          ? const {}
          : {
              for (final m in BandMode.values)
                if (seg.modes.contains(m) && config.modes.contains(m) && (range == null || range.modes.contains(m))) m
            },
      nearby: near.take(3).toList(),
      alternatives: [for (final a in inBand.skip(1)) a.band],
    );
  }

  static int _dist(BandCentre c, int hz) {
    final f = c.freqHz!, t = c.toHz ?? f;
    if (hz >= f && hz <= t) return 0;
    return math.min((hz - f).abs(), (hz - t).abs());
  }
}

class FrequencyLookup {
  /// Null: [input] is not a frequency.
  final int? hz;
  final Band? band;

  /// Null inside a band: a gap between segments (or no segment detail).
  final BandSegment? segment;
  final bool inLicence;

  /// The licence's sub-band at [hz] (licences with sub-bands, e.g. US classes).
  final LicenceRange? licenceRange;
  final String? power;

  /// Modes of [segment] you have configured (and your licence allows there).
  final Set<BandMode> usableModes;
  final List<BandCentre> nearby;

  /// Other bands the same number could mean (other unit).
  final List<Band> alternatives;

  /// Outside every band: the closest one.
  final Band? nearestBand;

  const FrequencyLookup({
    this.hz,
    this.band,
    this.segment,
    this.inLicence = false,
    this.licenceRange,
    this.power,
    this.usableModes = const {},
    this.nearby = const [],
    this.alternatives = const [],
    this.nearestBand,
  });
  const FrequencyLookup.invalid() : this();

  bool get valid => hz != null;
  bool get inBand => band != null;

  /// In a band of your licence and in a segment for one of your modes.
  bool get ok => inBand && inLicence && usableModes.isNotEmpty;
}

/// True when [s] still holds Polish (diacritics or a common Polish band-plan
/// word): the bundled texts must be English.
bool polishLeftover(String s) {
  if (RegExp('[ąćęłńóśźżĄĆĘŁŃÓŚŹŻ]').hasMatch(s)) return true;
  return RegExp(
          r'\b(wszystkie|tylko|latarnie|przemienniki|przem|wej|wyj|wąskie|bezobsł\w*|zawody|pasmo|kanały|wywoł|simpleks|satelity|pierwotny|wtórny|kat|oraz|bez|uwaga|sprawdź|emisja|oprócz|niedostępne)\b',
          caseSensitive: false)
      .hasMatch(s);
}
