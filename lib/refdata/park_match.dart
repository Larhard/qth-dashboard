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
///    a [broadWater] element (a bay: its outline is partly an arbitrary
///    closing line across open water) only when no other water contains it;
/// 4. else the best-named element nearest to the point ([distanceM]) within
///    [nameNearM] (two within 1 m of each other are ambiguous unless
///    duplicates).
///
/// [designations] gives what an element's protection tags state
/// ([parkTagDesignations]); names are then scored with them
/// (see [parkNameScore]).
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
  bool Function(T)? broadWater,
  int Function(T)? rank,
  bool Function(T, T)? sameShape,
  TagDesignations Function(T)? designations,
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
    final d = designations?.call(e) ?? TagDesignations.none;
    for (final n in names(e)) {
      final s = parkNameScore(n, refName, tagDesignations: d);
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
    var inside = [
      for (final e in els)
        if ((containable?.call(e) ?? true) && contains(e)) e,
    ];
    if (inside.length > 1 && broadWater != null) {
      final narrow = [
        for (final e in inside)
          if (!broadWater(e)) e,
      ];
      if (narrow.isNotEmpty) inside = narrow;
    }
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
    // bays (matched like lakes)
    'bay', 'zatoka', 'bucht', 'baie', 'bahia', 'zaliv',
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

/// Designations named in protected-area names and in the protection tags
/// `protection_title` / `designation` (folded, normalised phrases). Two
/// names that both state one and state different ones never match
/// ("Poleski Protected Landscape Area" ≠ "Poleski Park Narodowy").
const _designations = <String, List<String>>{
  'np': ['national park', 'park narodowy', 'nationalpark', 'parc national', 'parco nazionale', 'parque nacional',
    'narodni park', 'nemzeti park', 'kansallispuisto', 'nasjonalpark', 'narodny park'],
  'lp': ['landscape park', 'park krajobrazowy', 'parkow krajobrazowych'],
  'pla': ['protected landscape area', 'obszar chronionego krajobrazu', 'landschaftsschutzgebiet',
    'chranena krajinna oblast'],
  'nr': ['nature reserve', 'rezerwat', 'naturschutzgebiet', 'reserve naturelle', 'riserva naturale',
    'reserva natural', 'prirodna rezervacia', 'prirodni rezervace'],
  'n2k': ['natura 2000', 'natura2000', 'special area of conservation', 'special protection area',
    'special protected area', 'site of community importance', 'specjalny obszar ochrony',
    'obszar specjalnej ochrony', 'obszar specjalne ochrony', 'dyrektywa ptasia', 'dyrektywa siedliskowa'],
  'nlc': ['nature and landscape complex', 'zespol przyrodniczo krajobrazowy', 'landscape nature protected complex'],
};

/// A Natura 2000 site code as a word ("PLH020041", "DE4450401").
final _natura2000Code = RegExp(r'(?:^| )[a-z]{2}[a-z0-9][0-9]{6}(?= |$)');

Set<String> _designationsOf(String normalised) {
  final padded = ' $normalised ';
  return {
    for (final e in _designations.entries)
      if (e.value.any((p) => padded.contains(' $p '))) e.key,
    if (_natura2000Code.hasMatch(normalised)) 'n2k',
  };
}

/// Words of Natura 2000 site names that say what kind of site it is, not
/// which ("Gaja – specjalny obszar ochrony"): ignored when a Natura 2000
/// reference is compared with an element TAGGED as one. Not "Ostoja",
/// "Puszcza", "ptasi": in Poland they tell a habitat site from the bird
/// site of the same area ("Ostoja Napiwodzko-Ramucka" PLH280052 ≠ "Puszcza
/// Napiwodzko-Ramucka" PLB280007).
final Set<String> _natura2000Words = {
  for (final w in const ['specjalny', 'specjalnej', 'specjalne', 'ochrony', 'special', 'protection', 'protected',
    'conservation', 'community', 'importance'])
    foldDiacritics(w),
};

/// Tag keys [parkTagDesignations] reads (the build's tag whitelist keeps them).
bool isParkDesignationKey(String k) =>
    k == 'protect_class' ||
    k == 'protection_title' ||
    k == 'designation' ||
    k == 'site' ||
    k == 'boundary' ||
    k.startsWith('natura2000') ||
    k.startsWith('ref:natura2000');

/// What an element's protection tags say about its designation (keys of
/// [_designations]: np, lp, pla, nr, n2k, nlc).
class TagDesignations {
  /// Stated: `protection_title`, `designation` and `site` read as phrases
  /// ("Obszar Natura 2000", "Rezerwat przyrody", `landscape_park`,
  /// `site=natura2000` …), and Natura 2000 for any `natura2000*` /
  /// `ref:natura2000` key. Counted together with the element's name.
  final Set<String> stated;

  /// From `boundary=national_park` and `protect_class` (2 national park;
  /// 1, 1a, 1b, 4 reserve; 5 protected landscape — landscape park, protected
  /// landscape area, nature-and-landscape complex, or a national park as in
  /// the UK; 97 international, in Europe Natura 2000). Broad: used only when
  /// neither [stated] nor the name says anything. Other classes and
  /// `leisure=nature_reserve` (in Poland also every ecological site) say
  /// nothing.
  final Set<String> byClass;
  const TagDesignations(this.stated, this.byClass);
  static const none = TagDesignations({}, {});

  /// The designations of an element whose name states [named].
  Set<String> withName(Set<String> named) {
    final g = {...named, ...stated};
    return g.isEmpty ? byClass : g;
  }

  @override
  String toString() => 'stated $stated, by class $byClass';
}

/// The designations of an element's protection tags ([TagDesignations]).
TagDesignations parkTagDesignations(Map<String, String> tags) {
  final stated = <String>{};
  for (final k in const ['protection_title', 'designation', 'site']) {
    final v = tags[k];
    if (v != null) stated.addAll(_designationsOf(normaliseParkName(v)));
  }
  if (tags.keys.any((k) => k.startsWith('natura2000') || k.startsWith('ref:natura2000'))) stated.add('n2k');
  final byClass = <String>{};
  if (tags['boundary'] == 'national_park') byClass.add('np');
  switch ((tags['protect_class'] ?? '').trim().toLowerCase()) {
    case '2':
      byClass.add('np');
    case '1' || '1a' || '1b' || '4':
      byClass.add('nr');
    case '5':
      byClass.addAll(const ['lp', 'pla', 'nlc', 'np']);
    case '97':
      byClass.add('n2k');
  }
  if (stated.isEmpty && byClass.isEmpty) return TagDesignations.none;
  return TagDesignations(stated, byClass);
}

/// How well two names match, 0 (not at all) to 9: twice the kind of match —
/// 1 the distinctive words of one are a subset of the other's, 2 one
/// contains the other as whole words, 3 the same distinctive words, 4 the
/// same name — plus 1 when both state the same designation ("Jezioro Orchowe
/// Nature Reserve" prefers "Rezerwat Jezioro Orchowe" to "Jezioro Orchowe").
/// Names stating different designations never match. See [parkNamesMatch].
///
/// [tagDesignations]: what the protection tags of the element named [a] say
/// ([parkTagDesignations]). Stated ones count as if [a] stated them too;
/// the broad protect_class ones only when nothing is stated (so a name
/// "… Park Krajobrazowy" stays a landscape park whatever its class). A
/// reference whose name states a designation never matches an element whose
/// tags say only others ("X Natura 2000" ≠ an element "X" tagged as a
/// reserve), and agreement raises the score. A Natura 2000 reference and an
/// element tagged Natura 2000 also ignore words naming the kind of site
/// ("specjalny obszar ochrony", "Special Area of Conservation" …).
int parkNameScore(String a, String b, {TagDesignations tagDesignations = TagDesignations.none}) {
  final x = normaliseParkName(a), y = normaliseParkName(b);
  if (x.isEmpty || y.isEmpty) return 0;
  if (x == y) return 8;
  final gx = tagDesignations.withName(_designationsOf(x)), gy = _designationsOf(y);
  final both = gx.isNotEmpty && gy.isNotEmpty;
  if (both && gx.intersection(gy).isEmpty) return 0;
  final bonus = both ? 1 : 0;
  var dx = _distinctiveWords(x), dy = _distinctiveWords(y);
  final taggedN2k = tagDesignations.stated.contains('n2k') ||
      (tagDesignations.stated.isEmpty && tagDesignations.byClass.contains('n2k'));
  if (taggedN2k && gx.contains('n2k') && gy.contains('n2k')) {
    bool keep(String w) => !_natura2000Words.contains(w) && !_natura2000Code.hasMatch(w);
    dx = dx.where(keep).toSet();
    dy = dy.where(keep).toSet();
  }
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
