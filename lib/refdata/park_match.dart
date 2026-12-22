/// Which OpenStreetMap element is THE park (or lake) of a reference — the
/// matcher shared by the PC build of the precomputed zones
/// (tool/park_zones/) and the app's live Overpass lookup
/// (lib/map/park_boundary.dart). Pure Dart, no geometry types of its own:
/// the caller passes the element tests as functions.
///
/// Differences from the first live matcher (park_boundary.dart before S18a):
/// names are compared with diacritics folded ("Mlosino-Lubnia" from a program
/// list = OSM "Młosino-Lubnia"), generic WATER words are ignored too
/// ("Lake", "Jezioro", "Lago" …), and there is a water mode (see
/// [chooseZoneCandidate]).
library;

/// How a reference was matched (mirrors `ParkZoneMatch` of park_zones.dart).
enum ZoneVerdictKind { tag, name, contains, none, ambiguous }

class ZoneVerdict<T> {
  final ZoneVerdictKind kind;

  /// The chosen element(s): all tagged ones for [ZoneVerdictKind.tag], one
  /// otherwise; empty for none / ambiguous.
  final List<T> picked;

  /// Why nothing was chosen ('no candidate', 'too far', 'several contain the
  /// point', 'equally near'); '' when matched.
  final String reason;
  const ZoneVerdict(this.kind, this.picked, [this.reason = '']);

  bool get matched => picked.isNotEmpty;
}

/// Picks the element of a reference among [els] (candidates near its point):
///
/// 1. elements tagged with the reference code ([tagged]) — all of them;
/// 2. else an element whose name matches [refName] ([parkNameScore] over
///    [names]) and that [contains] the point — the best-named one; several
///    equally well named are ambiguous unless they are the same area mapped
///    twice ([sameShape]: the best [rank]ed one is taken);
/// 3. [water] only: else an element that contains the point whatever its
///    name ([containable], e.g. not a river) — exactly one (or duplicates);
/// 4. else the best-named element nearest to the point ([distanceM]) within
///    [nameNearM] (two within 1 m of each other are ambiguous unless
///    duplicates).
ZoneVerdict<T> chooseZoneCandidate<T>(
  List<T> els, {
  required String refName,
  required bool Function(T) tagged,
  required Iterable<String> Function(T) names,
  required bool Function(T) contains,
  required double Function(T) distanceM,
  double nameNearM = 1000,
  bool water = false,
  bool Function(T)? containable,
  int Function(T)? rank,
  bool Function(T, T)? sameShape,
}) {
  final tags = [
    for (final e in els)
      if (tagged(e)) e,
  ];
  if (tags.isNotEmpty) return ZoneVerdict(ZoneVerdictKind.tag, tags);
  final hasName = normaliseParkName(refName).isNotEmpty;
  final score = <T, int>{};
  final bestName = <T, String>{};
  for (final e in els) {
    if (!hasName) break;
    var best = 0;
    var bn = '';
    for (final n in names(e)) {
      final s = parkNameScore(n, refName);
      if (s > best) {
        best = s;
        bn = normaliseParkName(n);
      }
    }
    if (best > 0) {
      score[e] = best;
      bestName[e] = bn;
    }
  }
  final named = score.keys.toList();

  /// The one element of [list]: the best named, then duplicates collapsed
  /// (same outline, or the same name mapped twice: the best [rank]ed); null
  /// when several remain.
  T? single(List<T> list, {bool byScore = true}) {
    if (list.isEmpty) return null;
    var top = list;
    if (byScore) {
      final m = list.map((e) => score[e]!).reduce((a, b) => a > b ? a : b);
      top = [
        for (final e in list)
          if (score[e] == m) e,
      ];
    }
    if (top.length == 1) return top.single;
    final ranked = [...top];
    if (rank != null) {
      // Stable: equal ranks keep their input order.
      final idx = {for (var i = 0; i < ranked.length; i++) ranked[i]: i};
      ranked.sort((a, b) {
        final c = rank(b).compareTo(rank(a));
        return c != 0 ? c : idx[a]!.compareTo(idx[b]!);
      });
    }
    final first = ranked.first;
    if (sameShape != null && ranked.skip(1).every((e) => sameShape(first, e))) return first;
    // One name, mapped twice with different outlines (an old way and the
    // relation): the better ranked one, if it is strictly better.
    if (byScore &&
        rank != null &&
        ranked.every((e) => bestName[e] == bestName[first]) &&
        rank(first) > rank(ranked[1])) {
      return first;
    }
    return null;
  }

  final namedIn = [
    for (final e in named)
      if (contains(e)) e,
  ];
  if (namedIn.isNotEmpty) {
    final pick = single(namedIn);
    return pick == null
        ? ZoneVerdict(ZoneVerdictKind.ambiguous, const [], 'several contain the point')
        : ZoneVerdict(ZoneVerdictKind.name, [pick]);
  }
  if (water) {
    final inside = [
      for (final e in els)
        if ((containable?.call(e) ?? true) && contains(e)) e,
    ];
    if (inside.isNotEmpty) {
      final pick = single(inside, byScore: false);
      return pick == null
          ? ZoneVerdict(ZoneVerdictKind.ambiguous, const [], 'several contain the point')
          : ZoneVerdict(ZoneVerdictKind.contains, [pick]);
    }
  }
  if (named.isEmpty) return ZoneVerdict(ZoneVerdictKind.none, const [], 'no candidate');
  final dist = {for (final e in named) e: distanceM(e)};
  final near = [
    for (final e in named)
      if (dist[e]! <= nameNearM) e,
  ];
  if (near.isEmpty) return ZoneVerdict(ZoneVerdictKind.none, const [], 'too far');
  final m = near.map((e) => score[e]!).reduce((a, b) => a > b ? a : b);
  final best = [
    for (final e in near)
      if (score[e] == m) e,
  ];
  final bestD = best.map((e) => dist[e]!).reduce((a, b) => a < b ? a : b);
  final nearest = [
    for (final e in best)
      if (dist[e]! - bestD < 1) e,
  ];
  final pick = single(nearest, byScore: false);
  if (pick == null) return ZoneVerdict(ZoneVerdictKind.ambiguous, const [], 'equally near');
  return ZoneVerdict(ZoneVerdictKind.name, [pick]);
}

/// Preference among duplicates (higher first): protected areas and national
/// parks, then nature reserves, then other parks; relations before ways.
int parkElementRank(String type, Map<String, String> tags) {
  final b = tags['boundary'], l = tags['leisure'];
  final kind = b == 'national_park' || b == 'protected_area'
      ? 3
      : l == 'nature_reserve' || b == 'nature_reserve'
          ? 2
          : l == 'park'
              ? 1
              : 0;
  return kind * 2 + (type == 'relation' ? 1 : 0);
}

const _nameKeys = {'name', 'name:en', 'official_name', 'alt_name', 'short_name', 'int_name', 'loc_name'};

/// Every name of [tags]: [_nameKeys] plus all `name:<lang>` and
/// `official_name:<lang>` variants (program lists mix languages).
Iterable<String> parkNamesOf(Map<String, String> tags) sync* {
  for (final e in tags.entries) {
    if (_nameKeys.contains(e.key) || e.key.startsWith('name:') || e.key.startsWith('official_name:')) {
      yield e.value;
    }
  }
}

/// Tag keys [parkNamesOf] reads.
bool isParkNameKey(String k) => _nameKeys.contains(k) || k.startsWith('name:') || k.startsWith('official_name:');

/// Generic words of protected-area and water names (several languages,
/// diacritics folded), ignored when comparing the distinctive part of two names.
final Set<String> genericZoneWords = {
  for (final w in const [
    // parks
    'national', 'park', 'parks', 'nature', 'natural', 'reserve', 'preserve', 'area', 'areas', 'protected',
    'conservation', 'wildlife', 'refuge', 'state', 'regional', 'landscape', 'forest', 'recreation', 'the',
    'of', 'and', 'site', 'monument', 'historic', 'historical', 'marine', 'sanctuary', 'natura', '2000',
    'complex', 'narodowy', 'krajobrazowy', 'rezerwat', 'przyrody', 'obszar', 'chronionego', 'krajobrazu',
    'zespół', 'przyrodniczo', 'nationalpark', 'naturpark', 'naturschutzgebiet', 'landschaftsschutzgebiet',
    'biosphärenreservat', 'parc', 'naturel', 'régional', 'réserve', 'naturelle', 'parco', 'nazionale',
    'naturale', 'regionale', 'parque', 'nacional', 'reserva', 'národní', 'národný', 'chráněná', 'krajinná',
    'oblast', 'nemzeti', 'národného', 'nationaal', 'nasjonalpark', 'kansallispuisto',
    // water
    'lake', 'lakes', 'lago', 'laghi', 'lagos', 'lac', 'lacs', 'lacul', 'laguna', 'lagoon', 'lagune', 'lagoa',
    'see', 'badesee', 'stausee', 'teich', 'weiher', 'jezioro', 'jeziora', 'jezero', 'jazero', 'ezero', 'staw',
    'stawy', 'zalew', 'zbiornik', 'wodny', 'retencyjny', 'reservoir', 'embalse', 'represa', 'barragem',
    'presa', 'pond', 'pool', 'loch', 'lough', 'llyn', 'étang', 'tarn', 'mere', 'vodní', 'nádrž', 'meer',
    'plas', 'sjön', 'sjø', 'järvi', 'vatn', 'vatnet', 'gölü', 'ozero', 'озеро', 'water', 'waters',
    // articles, prepositions
    'de', 'del', 'des', 'la', 'le', 'du', 'di', 'der', 'die', 'das', 'y', 'et', 'und', 'i', 'el', 'los', 'las',
    'lo', 'a', 'w', 'nad', 'na', 'ex',
  ])
    foldDiacritics(w),
};

const _foldFrom = 'àáâãäåāăąçćĉċčďđèéêëēĕėęěĝğġģĥħìíîïĩīĭįıĵķĺļľŀłñńņňòóôõöøōŏőŕŗřśŝşšșţťŧțùúûüũūŭůűųŵýÿŷźżžð';
const _foldTo = 'aaaaaaaaacccccddeeeeeeeeegggghhiiiiiiiiijklllllnnnnooooooooorrrsssssttttuuuuuuuuuuwyyyzzzd';

final Map<int, String> _fold = () {
  final m = <int, String>{};
  for (var i = 0; i < _foldFrom.length; i++) {
    m[_foldFrom.codeUnitAt(i)] = _foldTo[i];
  }
  m['ß'.codeUnitAt(0)] = 'ss';
  m['æ'.codeUnitAt(0)] = 'ae';
  m['œ'.codeUnitAt(0)] = 'oe';
  m['þ'.codeUnitAt(0)] = 'th';
  return m;
}();

/// Lower case with Latin diacritics folded ("Młosino" → "mlosino").
String foldDiacritics(String s) {
  final lower = s.toLowerCase();
  StringBuffer? b;
  for (var i = 0; i < lower.length; i++) {
    final r = _fold[lower.codeUnitAt(i)];
    if (r != null) {
      b ??= StringBuffer(lower.substring(0, i));
      b.write(r);
    } else {
      b?.writeCharCode(lower.codeUnitAt(i));
    }
  }
  return b?.toString() ?? lower;
}

final _nonWord = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

/// Folded, lower case, words separated by single spaces.
String normaliseParkName(String s) => foldDiacritics(s).replaceAll(_nonWord, ' ').trim();

Set<String> _distinctiveWords(String normalised) =>
    normalised.split(' ').where((w) => w.isNotEmpty && !genericZoneWords.contains(w)).toSet();

/// Designations named in protected-area names (folded, normalised phrases).
/// Two names that both state one and state different ones never match
/// ("Poleski Protected Landscape Area" ≠ "Poleski Park Narodowy").
const _designations = <String, List<String>>{
  'np': ['national park', 'park narodowy', 'nationalpark', 'parc national', 'parco nazionale', 'parque nacional',
    'narodni park', 'nemzeti park', 'kansallispuisto', 'nasjonalpark', 'narodny park'],
  'lp': ['landscape park', 'park krajobrazowy'],
  'pla': ['protected landscape area', 'obszar chronionego krajobrazu', 'landschaftsschutzgebiet',
    'chranena krajinna oblast'],
  'nr': ['nature reserve', 'rezerwat', 'naturschutzgebiet', 'reserve naturelle', 'riserva naturale',
    'reserva natural'],
  'n2k': ['natura 2000'],
  'nlc': ['nature and landscape complex', 'zespol przyrodniczo krajobrazowy'],
};

Set<String> _designationsOf(String normalised) {
  final padded = ' $normalised ';
  return {
    for (final e in _designations.entries)
      if (e.value.any((p) => padded.contains(' $p '))) e.key,
  };
}

/// How well two names match, 0 (not at all) to 9: twice the kind of match —
/// 1 the distinctive words of one are a subset of the other's, 2 one
/// contains the other as whole words, 3 the same distinctive words, 4 the
/// same name — plus 1 when both state the same designation ("Jezioro Orchowe
/// Nature Reserve" prefers "Rezerwat Jezioro Orchowe" to "Jezioro Orchowe").
/// Names stating different designations never match. See [parkNamesMatch].
int parkNameScore(String a, String b) {
  final x = normaliseParkName(a), y = normaliseParkName(b);
  if (x.isEmpty || y.isEmpty) return 0;
  if (x == y) return 8;
  final gx = _designationsOf(x), gy = _designationsOf(y);
  final both = gx.isNotEmpty && gy.isNotEmpty;
  if (both && gx.intersection(gy).isEmpty) return 0;
  final bonus = both ? 1 : 0;
  final dx = _distinctiveWords(x), dy = _distinctiveWords(y);
  final strong = dx.isNotEmpty && dy.isNotEmpty;
  final (ds, dl) = dx.length <= dy.length ? (dx, dy) : (dy, dx);
  if (strong && ds.length == dl.length && dl.containsAll(ds)) {
    // A word of 5+ letters; or, when both state the same designation, 4+
    // letters in all ("Jezioro Iłgi Nature Reserve" = "Rezerwat Jezioro Iłgi").
    if (ds.any((w) => w.length >= 5) || (both && ds.fold<int>(0, (n, w) => n + w.length) >= 4)) return 6 + bonus;
  }
  final (s, l) = x.length <= y.length ? (x, y) : (y, x);
  if (s.length >= 8 && ' $l '.contains(' $s ')) return 4 + bonus;
  if (strong && dl.containsAll(ds) && ds.any((w) => w.length >= 5)) return 2 + bonus;
  return 0;
}

/// Same name; or one contains the other as whole words (the shorter at least
/// 8 characters — "Park" alone never matches); or, ignoring generic words
/// ("National Park", "Park Narodowy", "Lake", "Jezioro" …), the distinctive
/// words of one are all in the other and include a word of at least 5
/// letters ("Tatrzański National Park" = "Tatrzański Park Narodowy"); and
/// the two do not state different designations (national park, landscape
/// park, protected landscape area, nature reserve, Natura 2000 …).
bool parkNamesMatch(String a, String b) => parkNameScore(a, b) > 0;
