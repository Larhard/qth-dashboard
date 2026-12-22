// Converts the pocket-calendar band plan (Polish YAML, IARU Region 1 + Polish
// allocations) into the app's English bandplan asset:
//
//   dart run tool/bandplan/convert.dart <ham_hf.yaml> <ham_vhf.yaml> [out.json]
//   (default out: assets/bandplan/iaru_r1.json)
//
// Not part of the app build: the JSON is the shipped artefact, this script
// only documents (and repeats) how it was made. Each `- band: {...}` line of
// the source is a one-line flow mapping that is valid JSON, so no YAML parser
// is needed. Numbers are copied as they are; texts are translated by the
// phrase table below (decimal commas become points first) and the script
// FAILS if any Polish is left (diacritics or a known Polish word), so a new
// source string cannot slip through untranslated.
//
// Left out on purpose: the Krakow-area repeater table and the one local
// repeater centre on 10 m (local lists, not a band plan).
import 'dart:convert';
import 'dart:io';

import 'package:qth_dashboard/refdata/bandplan.dart';

void main(List<String> args) {
  if (args.length < 2) {
    stderr.writeln('usage: dart run tool/bandplan/convert.dart <ham_hf.yaml> <ham_vhf.yaml> [out.json]');
    exit(64);
  }
  final out = args.length > 2 ? args[2] : 'assets/bandplan/iaru_r1.json';
  final bands = <Map<String, Object?>>[];
  for (final f in args.take(2)) {
    for (final line in File(f).readAsLinesSync()) {
      final t = line.trim();
      if (!t.startsWith('- band: ')) continue;
      bands.add(_band(jsonDecode(t.substring(8)) as Map<String, dynamic>));
    }
  }
  bands.addAll(_microwaves());
  final doc = <String, Object?>{
    'format': Bandplan.formatVersion,
    'id': 'iaru_r1',
    'region': 1,
    'version': '2026-11-01',
    'title': 'IARU Region 1 band plan with Polish allocations',
    'source': 'IARU Region 1 HF band plan (effective 16 Oct 2020) and VHF Managers Handbook v10.03 '
        '(Feb 2026); Polish allocations from the KTPC national frequency allocation table (POL.30, '
        'POL.38) and the amateur licence regulation (Dz.U. 2026 poz. 406); centres of activity from '
        'iaru-r1.org, radioklucz.pl/bandplan and the WSJT-X default frequencies. State: 1 Nov 2026.',
    'attribution': 'Band plan: IARU Region 1 (iaru-r1.org). Polish allocations: UKE / KTPC.',
    'disclaimer': 'A quick reference, not the regulation. Band plans are voluntary IARU recommendations; '
        'your licence and national regulations decide what you may transmit. Check them, especially abroad.',
    'modes': [for (final m in BandMode.values) {'id': m.id, 'label': m.label, 'hint': m.hint}],
    'types': segmentTypes,
    'licences': [
      {'id': 'pl_kat1', 'label': 'Poland — category 1', 'note': '500 W on all bands (lower limits where stated); CEPT T/R 61-01.'},
      {'id': 'pl_kat3', 'label': 'Poland — category 3', 'note': '100 W on 160, 80, 40, 30, 20, 17, 15, 12, 10 m, 2 m, 70 cm and 3 cm.'},
    ],
    'generalNotes': [
      'LSB below 10 MHz, USB above (60 m: USB). SSTV on 80 and 40 m in LSB.',
      'No contests on 60, 30, 17 and 12 m.',
      'Emergency (EMCOM) centres: Region 1 3760 and 7110 kHz; global 14300, 18160 and 21360 kHz; '
          'Poland 145.500 MHz FM (busy: move down in 25 kHz steps). Keep them clear while emergency traffic is on.',
      'NCDXF / IARU beacons on 14.100, 18.110, 21.150, 24.930 and 28.200 MHz: 18 stations in a 3-minute '
          'cycle from 00:00 UTC, 10 s each (call at 100 W, then dashes at 100 / 10 / 1 / 0.1 W), moving one band up '
          'every 10 s (ncdxf.org).',
    ],
    'bands': bands,
  };
  final bp = Bandplan.fromJson(doc); // the app's own parser must accept it
  final problems = bp.validate();
  final polish = <String>[];
  void scan(Object? v, String at) {
    if (v is String && polishLeftover(v)) polish.add('$at: $v');
    if (v is Map) v.forEach((k, x) => scan(x, '$at.$k'));
    if (v is List) {
      for (var i = 0; i < v.length; i++) {
        scan(v[i], '$at[$i]');
      }
    }
  }

  scan(doc, r'$');
  if (problems.isNotEmpty || polish.isNotEmpty) {
    stderr.writeln([...problems, ...polish.map((p) => 'untranslated $p')].join('\n'));
    exit(1);
  }
  File(out).writeAsStringSync('${const JsonEncoder.withIndent(' ').convert(doc)}\n');
  stdout.writeln('wrote $out: ${bands.length} bands, '
      '${bands.fold<int>(0, (s, b) => s + (b['segments'] as List).length)} segments, '
      '${bands.fold<int>(0, (s, b) => s + (b['centres'] as List).length)} centres');
}

// ── Segment types → modes ────────────────────────────────────────────────────

const _all = ['cw', 'ssb', 'am', 'digital', 'sstv', 'dv'];

const segmentTypes = <String, Object?>{
  'cw': {'label': 'CW', 'modes': ['cw']},
  'nb': {'label': 'Narrow digital', 'modes': ['cw', 'digital']},
  'dig': {'label': 'Digital / unattended', 'modes': ['cw', 'digital', 'digitalWide']},
  'all': {'label': 'All modes (SSB)', 'modes': _all},
  'fm': {'label': 'FM', 'modes': ['fm', 'dv']},
  'rep': {'label': 'Repeaters', 'modes': ['fm', 'dv']},
  'bcn': {'label': 'Beacons', 'modes': ['beacon']},
  'sat': {'label': 'Satellites', 'modes': ['satellite']},
  'x': {'label': 'Special', 'modes': <String>[]},
};

/// Segment modes that differ from their type's default, by "band@from".
const _segModes = <String, List<String>>{
  '2200m@135.7': ['cw', 'digital'],
  '60m@5354': ['cw', 'ssb', 'digital'],
  '10m@29000': [..._all, 'fm'],
  '10m@29200': ['digital', 'digitalWide'],
  '6m@50.1': ['cw', 'ssb'],
  '6m@50.2': ['cw', 'ssb'],
  '6m@50.3': ['cw', 'digital'],
  '6m@50.9': ['digitalWide'],
  '6m@51.4': ['fm', 'dv'],
  '4m@70.1': ['cw', 'ssb', 'digital'],
  '4m@70.25': ['am', 'fm', 'digital'],
  '2m@144.15': ['cw', 'ssb', 'digital'],
  '2m@144.5': [..._all, 'fm', 'atv'],
  '2m@144.794': ['digital', 'dv'],
  '70cm@430': ['digital', 'dv'],
  '70cm@432': ['cw', 'ssb', 'digital'],
  '70cm@432.5': [..._all, 'fm'],
  '70cm@438': ['digital', 'dv'],
  '70cm@439.6': ['digital', 'dv'],
  '23cm@1240': ['cw', 'digital', 'fm'],
  '23cm@1241': ['cw', 'ssb', 'fm', 'digital', 'digitalWide', 'dv'],
  '23cm@1243.25': ['atv'],
  '23cm@1272': ['atv'],
  '23cm@1291.494': [..._all, 'fm', 'atv'],
  '23cm@1296': ['cw', 'digital'],
  '23cm@1296.15': ['cw', 'ssb', 'digital'],
  '23cm@1298': ['fm', 'digital', 'dv'],
  '23cm@1299': ['digitalWide'],
};

/// Polish category 3 bands (licence regulation; also in the source's notes).
const _kat3 = {'160m', '80m', '40m', '30m', '20m', '17m', '15m', '12m', '10m', '2m', '70cm', '3cm'};

String _id(String name) => name.replaceAll(' ', '').replaceAll(',', '.');

String _num(num v) => v == v.truncate() ? '${v.toInt()}' : '$v';

Map<String, Object?> _band(Map<String, dynamic> b) {
  final name = (b['name'] as String).replaceAll(',', '.');
  final id = _id(name);
  final range = (b['range'] as List).cast<num>();
  final unit = b['unit'] as String;
  final info = tr(b['info'] as String);
  final eirp = RegExp(r'(\d+ W EIRP)').firstMatch(info)?.group(1);
  return {
    'id': id,
    'name': name,
    'rangeFrom': range[0],
    'rangeTo': range[1],
    'unit': unit,
    'segments': [
      for (final s in (b['segments'] as List).cast<List>())
        {
          'from': s[0],
          'to': s[1],
          'type': s[2],
          'label': tr(s[3] as String),
          'desc': tr(s[4] as String),
          if (_segModes['$id@${_num(s[0] as num)}'] case final m?) 'modes': m,
        },
    ],
    'centres': [
      for (final c in (b['centres'] as List).cast<String>())
        if (!c.startsWith('SR9RT')) _centre(c, range, unit),
      ...customaryCentres(id),
    ],
    'info': info,
    if (b['notes'] != null) 'notes': tr(b['notes'] as String),
    'licence': {
      'pl_kat1': {'allowed': true, 'power': eirp ?? '500 W'},
      'pl_kat3': {'allowed': _kat3.contains(id), if (_kat3.contains(id)) 'power': '100 W'},
    },
  };
}

final _numRe = RegExp(r'(?<![\w.])(\d+(?:\.\d+)?)(?:–(\d+(?:\.\d+)?))?');

Map<String, Object?> _centre(String raw, List<num> range, String unit) {
  final emergency = raw.contains('[[');
  final highlight = raw.contains('**');
  final text = tr(raw.replaceAll('[[', '').replaceAll(']]', '').replaceAll('**', ''));
  num? freq, to;
  for (final m in _numRe.allMatches(text)) {
    final f = num.parse(m.group(1)!);
    if (f < range[0] || f > range[1]) continue;
    freq = f;
    if (m.group(2) case final t?) to = num.parse(t);
    break;
  }
  return {
    'text': text,
    if (freq != null) 'freq': freq,
    if (to != null) 'to': to,
    'modes': freq == null ? const <String>[] : _centreModes(text),
    if (emergency) 'emergency': true,
    if (highlight) 'highlight': true,
  };
}

List<String> _centreModes(String t) {
  final m = <String>{};
  bool has(String re) => RegExp(re).hasMatch(t);
  if (has(r'\bEMCOM\b') && !has(r'\bFM\b')) return const [];
  if (has(r'\b(CW|QRS)\b')) m.add('cw');
  if (has(r'\b(SSB|LSB|USB|DXped)\b')) m.add('ssb');
  if (has(r'\b(FT8|FT4|WSPR|MSK144|APRS|MGM|RTTY)\b')) m.add('digital');
  if (has(r'\bNB\b')) m.addAll(['cw', 'ssb', 'digital']);
  if (has(r'^DX \d')) m.addAll(['cw', 'ssb']);
  if (has(r'\bAM\b')) m.add('am');
  if (has(r'\bFM\b')) m.add('fm');
  if (has(r'\bSSTV\b')) m.add('sstv');
  if (has(r'\bDV\b')) m.add('dv');
  if (has(r'\bATV\b')) m.add('atv');
  if (has(r'\b(ISS|QO-100)\b')) m.addAll(['satellite', 'fm']);
  if (has(r'\bNCDXF\b')) m.add('beacon');
  if (has(r'[Rr]epeater')) m.addAll(['fm', 'dv']);
  return [for (final x in BandMode.values) if (m.contains(x.id)) x.id];
}

/// Commonly used SOTA / POTA portable frequencies (kHz) — community
/// practice only, no official list (shown as unverified). The SSB ones
/// (7090, 14285) are already the plans' QRP SSB centres.
const _customary = <String, List<(num, String)>>{
  '40m': [(7032, 'cw')],
  '20m': [(14062, 'cw')],
};

List<Map<String, Object?>> customaryCentres(String bandId) => [
      for (final (f, m) in _customary[bandId] ?? const <(num, String)>[])
        {'text': 'SOTA/POTA ${m.toUpperCase()} $f (customary)', 'freq': f, 'modes': [m], 'verified': false},
    ];

// ── Microwaves (table in the source; no segment detail) ─────────────────────

List<Map<String, Object?>> _microwaves() {
  Map<String, Object?> mw(String name, num from, num to, String nb, {String? notes, List<Map<String, Object?>> extra = const [], String? power}) {
    final id = _id(name);
    return {
      'id': id,
      'name': name,
      'rangeFrom': from,
      'rangeTo': to,
      'unit': 'MHz',
      'segments': <Object?>[],
      'centres': [
        {'text': 'NB centre of activity $nb', 'freq': num.parse(nb), 'modes': ['cw', 'ssb', 'digital'], 'highlight': true},
        ...extra,
      ],
      'info': '${power == null ? '' : '$power · '}cat. 1${_kat3.contains(id) ? ', 3' : ''} · Polish range',
      if (notes != null) 'notes': notes,
      'licence': {
        'pl_kat1': {'allowed': true, 'power': power ?? '500 W'},
        'pl_kat3': {'allowed': _kat3.contains(id), if (_kat3.contains(id)) 'power': '100 W'},
      },
    };
  }

  const qo = 'QO-100 (Es\'hail-2) narrowband: uplink 2400.000–2400.500 MHz (RHCP) → downlink 10489.500–10490.000 '
      '(+8089.500 MHz). CW 2400.005–.040 · digital .040–.150 · SSB .150–.245 and .255–.350 · emergency 2400.360 / '
      '10489.860 · mixed .365–.490. Beacons 10489.500 / .750 / 10490.000. No FM, C4FM or D-STAR; stay below the '
      'beacon level; full duplex. Wideband (DATV): 2401.5–2409.5 → 10491–10499. QO-100: category 1 only in Poland.';
  return [
    mw('13 cm', 2300, 2450, '2320.200',
        notes: '2400–2450 MHz satellites (QO-100 uplink). $qo',
        extra: [
          {'text': 'QO-100 NB uplink 2400.000–2400.500', 'freq': 2400.000, 'to': 2400.500, 'modes': ['satellite', 'cw', 'ssb', 'digital']},
          {'text': 'QO-100 EMCOM uplink 2400.360', 'freq': 2400.360, 'modes': <String>[], 'emergency': true},
        ]),
    mw('9 cm', 3400, 3410, '3400.100', power: '20 W EIRP', notes: 'Also EME.'),
    mw('6 cm', 5650, 5850, '5760.200',
        notes: 'Satellite uplink 5668.2 MHz.',
        extra: [
          {'text': 'Satellite uplink 5668.2', 'freq': 5668.2, 'modes': ['satellite']},
        ]),
    mw('3 cm', 10000, 10500, '10368.200',
        notes: '10450–10500 MHz satellites (QO-100 downlink). $qo',
        extra: [
          {'text': 'QO-100 NB downlink 10489.500–10490.000', 'freq': 10489.500, 'to': 10490.000, 'modes': ['satellite', 'cw', 'ssb', 'digital']},
          {'text': 'QO-100 EMCOM downlink 10489.860', 'freq': 10489.860, 'modes': <String>[], 'emergency': true},
        ]),
    mw('1.2 cm', 24000, 24250, '24048.200'),
    mw('6 mm', 47000, 47200, '47088.200'),
    mw('4 mm', 76000, 81000, '77500.200', notes: '75.5–76 GHz is not available in Poland.'),
    mw('2.5 mm', 122250, 123000, '122250'),
    mw('2 mm', 134000, 141000, '134930'),
    mw('1.2 mm', 241000, 250000, '248000'),
  ];
}

// ── Translation ─────────────────────────────────────────────────────────────

/// Whole strings that read badly phrase by phrase (keys after decimal-comma
/// conversion).
const _whole = <String, String>{
  'NB / latarnie / FM (rezerwa)': 'NB / beacons / FM (reserve)',
  'przem. RM0–19 wyj. 1297.000–1297.475 (−6 MHz)': 'Repeaters RM0–19 out 1297.000–1297.475 (−6 MHz)',
  'przemienniki RH1–8: wyj. 29620–29690, wej. −100 kHz': 'Repeaters RH1–8: out 29620–29690, in −100 kHz',
  'ISS 145.800 (wej. 145.200)': 'ISS 145.800 (uplink 145.200)',
  'satelity + DATV · ISS 437.800': 'satellites + DATV · ISS 437.800',
  'regionalne: linki, przem. dig. wej.': 'regional: links, digital repeater inputs',
  'dig. · wyj. przem. dig. 438.2–.525': 'digital · digital repeater outputs 438.2–.525',
  'wszystkie oprócz SSB, dig.': 'all modes except SSB, digital',
  'FM/DV przem. wyj. RM0–19 (−6 MHz)': 'FM/DV repeater outputs RM0–19 (−6 MHz)',
  'przem. RS wej., dig.': 'RS repeater inputs, digital',
  '1850–2000 kHz: przypis RR 5.96 ogranicza moc średnią do 10 W – sprawdź z UKE/PZK.':
      '1850–2000 kHz: footnote RR 5.96 limits mean power to 10 W — check with UKE / PZK.',
  '70.300–70.500 (kanały FM IARU) niedostępne w PL.': '70.300–70.500 (IARU FM channels) is not available in Poland.',
  'PL: każda emisja **oprócz F3E** (bez analogowego FM; wyjątek: przemiennik SR9RT).':
      'Poland: any emission **except F3E** (no analogue FM, apart from individually licensed repeaters).',
  'PL: przemienniki wyj. 438.650–439.5875, wej. **−7.6 MHz**. Simpleks FM 433.400–433.575 (25 kHz). 433.05–434.79 = ISM/LPD.':
      'Poland: repeater outputs 438.650–439.5875, inputs **−7.6 MHz**. FM simplex 433.400–433.575 (25 kHz). 433.05–434.79 = ISM / LPD.',
  'Przemienniki RV46–63: wyj. 145.575–145.7875, wej. −600 kHz. Kanały V: V00 = 145.000, co 12.5 kHz (V40 = 145.500).':
      'Repeaters RV46–63: out 145.575–145.7875, in −600 kHz. V channels: V00 = 145.000, every 12.5 kHz (V40 = 145.500).',
};

/// Phrase table, applied in order (longer phrases first).
const _phrases = <(String, String)>[
  ('wszystkie (dig. wyjątkowo)', 'all modes (digital by exception)'),
  ('wszystkie (wej. przem. ATV)', 'all modes (ATV repeater inputs)'),
  ('wszystkie, szerokie emisje', 'all modes, wide emissions'),
  ('wszystkie · przem. RS wyj.', 'all modes · RS repeater outputs'),
  ('wszystkie', 'all modes'),
  ('wąskie dig., bezobsługowe', 'narrow digital, unattended'),
  ('wąskie dig., bezobsł.', 'narrow digital, unattended'),
  ('wąskie dig.', 'narrow digital'),
  ('wąskie', 'narrow'),
  ('dig., bezobsługowe', 'digital, unattended'),
  ('bezobsł.', 'unattended'),
  ('zawody SSB', 'SSB contests'),
  ('zawody CW', 'CW contests'),
  ('priorytet DX', 'DX priority'),
  ('tylko latarnie IBP', 'IBP beacons only'),
  ('tylko latarnie', 'beacons only'),
  ('latarnie MGM osobiste', 'personal MGM beacons'),
  ('latarnie osobiste', 'personal beacons'),
  ('latarnie regionalne', 'regional beacons'),
  ('latarnie ciągłe', 'continuous beacons'),
  ('latarnie NCDXF', 'NCDXF beacons'),
  ('uwaga na radiolatarnie NDB', 'beware of NDB beacons'),
  ('uwaga NDB', 'beware of NDBs'),
  ('latarnie', 'beacons'),
  ('przemienniki wej.', 'repeater inputs'),
  ('przemienniki wyj.', 'repeater outputs'),
  ('przem. wej.', 'repeater inputs'),
  ('przemienniki', 'repeaters'),
  ('wywoł.', 'calling'),
  ('wyw.', 'calling'),
  ('simpleks', 'simplex'),
  ('kanały', 'channels'),
  ('kanałów', 'channels'),
  ('papuga', 'parrot'),
  ('satelity (tylko odbiór)', 'satellites (receive only)'),
  ('satelity (tylko w górę)', 'satellites (uplink only)'),
  ('tylko satelity', 'satellites only'),
  ('łącza satelitarne', 'satellite links'),
  ('łączność kosmiczna', 'space communication'),
  ('pasmo ochronne', 'guard band'),
  ('linki dig.', 'digital links'),
  ('eksperymenty dig. szerokopasm.', 'wideband digital experiments'),
  ('szybkie dane', 'high-speed data'),
  ('słabe sygnały', 'weak signals'),
  ('max nośna', 'highest carrier'),
  ('najwyższa nośna', 'highest carrier'),
  ('międzynar.', 'international'),
  ('ogólne', 'general'),
  ('tylko CW i dig., bez zawodów', 'CW and digital only, no contests'),
  ('tylko CW', 'CW only'),
  ('bez zawodów, bez długich rozmów', 'no contests, no long QSOs'),
  ('bez zawodów', 'no contests'),
  ('(nie w Europie)', '(not in Europe)'),
  ('(zwyczajowo)', '(customary)'),
  ('LSB od', 'LSB from'),
  ('bramki DV', 'DV gateways'),
  ('analog/dig.', 'analogue / digital'),
  ('FM simplex', 'FM simplex'),
  ('dig.', 'digital'),
  ('pierwotny', 'primary'),
  ('pierw.', 'primary'),
  ('wtórny', 'secondary'),
  ('kat.', 'cat.'),
  ('wej.', 'in'),
  ('wyj.', 'out'),
];

String tr(String s) {
  final t = s.replaceAllMapped(RegExp(r',(?=\d)'), (_) => '.');
  final w = _whole[t];
  if (w != null) return w;
  var r = t;
  for (final (pl, en) in _phrases) {
    r = r.replaceAll(pl, en);
  }
  // "≈" stays; capitalise nothing — labels are shown as they are.
  return r;
}
