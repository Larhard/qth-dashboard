// Builds the IARU Region 2 and Region 3 band plans of the app from the
// research file (a JSON digest of the IARU R2 plan Sep 2020, the IARU R3
// plan R3-004 Rev.2 Nov 2024, the WSJT-X frequency list, 47 CFR part 97 and
// the NCDXF beacon list):
//
//   dart run tool/bandplan/convert_regions.dart <bandplan-research.json> [outDir]
//   (default outDir: assets/bandplan)
//
// Not part of the app build: the JSON files are the shipped artefacts. The
// research digest is already English; numbers are copied as they are. Each
// plan is checked with the app's own parser + Bandplan.validate() and the
// script fails on any problem. Caveats of the sources stay visible in the
// band / plan notes; centres the research marks unverified carry
// `verified: false`.
import 'dart:convert';
import 'dart:io';

import 'package:qth_dashboard/refdata/bandplan.dart';

import 'convert.dart' show customaryCentres, segmentTypes;

void main(List<String> args) {
  if (args.isEmpty) {
    stderr.writeln('usage: dart run tool/bandplan/convert_regions.dart <bandplan-research.json> [outDir]');
    exit(64);
  }
  final r = jsonDecode(File(args[0]).readAsStringSync()) as Map<String, dynamic>;
  final outDir = args.length > 1 ? args[1] : 'assets/bandplan';
  var failed = false;
  for (final n in [2, 3]) {
    final doc = _plan(r, n);
    final problems = Bandplan.fromJson(doc).validate();
    if (problems.isNotEmpty) {
      stderr.writeln('iaru_r$n:\n${problems.join('\n')}');
      failed = true;
      continue;
    }
    final out = '$outDir/iaru_r$n.json';
    File(out).writeAsStringSync('${const JsonEncoder.withIndent(' ').convert(doc)}\n');
    final bands = doc['bands'] as List;
    stdout.writeln('wrote $out: ${bands.length} bands, '
        '${bands.fold<int>(0, (s, b) => s + ((b as Map)['segments'] as List).length)} segments, '
        '${bands.fold<int>(0, (s, b) => s + ((b as Map)['centres'] as List).length)} centres');
  }
  if (failed) exit(1);
}

const _allModes = ['cw', 'ssb', 'am', 'digital', 'sstv', 'dv'];

String _id(String name) => name.replaceAll(' ', '');

String _fmt(num f, String unit) => unit == 'MHz' ? f.toStringAsFixed(3) : (f == f.truncate() ? '${f.toInt()}' : '$f');

/// Segment modes where the type default does not fit (VHF+ "all modes"
/// includes FM; DX windows are CW/SSB; ATV blocks).
List<String>? _segModes(String unit, String type, String desc) {
  if (RegExp(r'^(CW/SSB|weak signal CW/SSB)').hasMatch(desc)) return ['cw', 'ssb'];
  if (unit == 'MHz' && RegExp(r'^CW, (SSB|phone), digital').hasMatch(desc)) return ['cw', 'ssb', 'digital'];
  if (type == 'bcn' && desc.startsWith('CW')) return ['cw', 'beacon'];
  if (type == 'x' && desc.contains('ATV')) return ['atv'];
  if (type == 'x' && desc.contains('broadband')) return ['digitalWide', 'atv'];
  if (unit == 'MHz' && type == 'all') return [..._allModes, 'fm', if (desc.contains('ATV') || desc.contains('wideband')) 'atv'];
  return null;
}

/// US licence "use" codes → label and modes.
const _uses = <String, (String, List<String>)>{
  'cw': ('CW only', ['cw']),
  'cw_data': ('CW and data', ['cw', 'digital', 'digitalWide']),
  'cw_phone_image': ('CW, phone and image', ['cw', 'ssb', 'am', 'fm', 'sstv', 'dv', 'atv']),
  'cw_ssb': ('CW and SSB', ['cw', 'ssb']),
  'all': ('all modes', ['cw', 'ssb', 'am', 'fm', 'digital', 'digitalWide', 'sstv', 'dv', 'atv', 'satellite', 'beacon']),
  'phone_rtty_data_cw': ('USB phone, RTTY, data, CW', ['cw', 'ssb', 'digital']),
};

String _usPower(String licence, String band) {
  if (band == '60m') return '9.15 W ERP';
  if (licence == 'us_technician') return const {'80m', '40m', '15m', '10m'}.contains(band) ? '200 W PEP' : '1500 W PEP';
  return band == '30m' ? '200 W PEP' : '1500 W PEP';
}

Map<String, Object?> _plan(Map<String, dynamic> r, int n) {
  final reg = (r['regions'] as Map)['r$n'] as Map<String, dynamic>;
  final notes = r['notes'] as Map<String, dynamic>;
  final us = notes['us'] as Map<String, dynamic>;
  final usLic = n == 2 ? (us['licences'] as List).cast<Map<String, dynamic>>() : const <Map<String, dynamic>>[];
  final centres = (reg['centres'] as List).cast<Map<String, dynamic>>();
  final national = [for (final x in (notes['national_unverified'] as List)) '$x'];
  final bands = <Map<String, Object?>>[];
  for (final b in (reg['bands'] as List).cast<Map<String, dynamic>>()) {
    final name = b['name'] as String;
    final id = _id(name);
    final unit = b['unit'] as String;
    final extraNotes = <String>[
      if (b['notes'] != null) '${b['notes']}',
      if (n == 3 && id == '10m') 'Boundary between repeater inputs and FM simplex taken as 29590 kHz here.',
      if (n == 3 && id == '23cm') 'Unverified: the Region 3 23 cm detail was not checked against national plans.',
      if (n == 2 && id == '60m')
        'US: 9.15 W ERP in 5351.5–5366.5 kHz (2.8 kHz max) plus four 100 W ERP channels, centres '
            '${(us['channels60m'] as List).map((c) => (c as Map)['center']).join(', ')} kHz '
            '(91 FR 1430, 14 Jan 2026; effective date not checked).',
    ];
    bands.add({
      'id': id,
      'name': name,
      'rangeFrom': (b['range'] as List)[0],
      'rangeTo': (b['range'] as List)[1],
      'unit': unit,
      'segments': [
        for (final s in (b['segments'] as List).cast<List>())
          {
            'from': s[0],
            'to': s[1],
            'type': s[2],
            'label': s[3],
            'desc': s[4],
            if (_segModes(unit, s[2] as String, s[4] as String) case final m?) 'modes': m,
          },
      ],
      'centres': [
        for (final c in centres)
          if (c['band'] == name)
            {
              'text': '${c['text']} ${_fmt(c['freq'] as num, unit)}',
              'freq': c['freq'],
              'modes': c['emergency'] == true ? const <String>[] : c['modes'],
              if (c['emergency'] == true) 'emergency': true,
              if (c['highlight'] == true) 'highlight': true,
              if (c['source'] == 'unverified') 'verified': false,
            },
        ...customaryCentres(id),
      ],
      'info': b['info'] ?? '',
      if (extraNotes.isNotEmpty) 'notes': extraNotes.join(' '),
      'licence': {
        for (final l in usLic)
          l['id'] as String: {
            'allowed': (l['ranges'] as Map).containsKey(name),
            if ((l['ranges'] as Map).containsKey(name)) ...{
              'power': _usPower(l['id'] as String, id),
              'ranges': [
                for (final x in ((l['ranges'] as Map)[name] as List).cast<Map>())
                  {
                    'from': x['from'],
                    'to': x['to'],
                    'use': _uses[(x['use'] as String).split(';').first]!.$1,
                    'modes': _uses[(x['use'] as String).split(';').first]!.$2,
                  },
              ],
            },
          },
      },
    });
  }
  final ncdxf = (r['activity'] as Map)['ncdxf'] as Map;
  return {
    'format': Bandplan.formatVersion,
    'id': 'iaru_r$n',
    'region': n,
    'version': '${reg['effective']}',
    'title': n == 2 ? 'IARU Region 2 band plan' : 'IARU Region 3 band plan',
    'source': '${reg['source']} (${reg['effective']}, ${reg['url']}); FT8 / FT4 from the WSJT-X frequency list'
        '${n == 2 ? '; US licence classes from ${us['source']}' : ''}; NCDXF beacons from ncdxf.org. Checked 22 Dec 2026.',
    'attribution': n == 2
        ? 'Band plan: IARU Region 2 (iaru-r2.org). US privileges: 47 CFR part 97 (eCFR).'
        : 'Band plan: IARU Region 3 (iaru-r3.org).',
    'disclaimer': 'A quick reference, not the regulation. Band plans are voluntary IARU recommendations; '
        'your licence and national regulations decide what you may transmit. Check them, especially abroad.',
    'modes': [for (final m in BandMode.values) {'id': m.id, 'label': m.label, 'hint': m.hint}],
    'types': segmentTypes,
    'licences': [
      for (final l in usLic)
        {
          'id': l['id'],
          'label': l['label'],
          'note': '${l['power']}; sub-bands by class (47 CFR 97.301, 97.305, 97.313). Advanced and Novice not covered.',
        },
    ],
    'generalNotes': [
      for (final g in (notes['general'] as List)) '$g',
      if (n == 2) ...[for (final x in (us['notes'] as List)) 'US: $x', ...national.where((x) => x.startsWith('Canada'))],
      if (n == 3) ...national.where((x) => !x.startsWith('Canada')),
      'NCDXF / IARU beacons on ${(ncdxf['freqs_kHz'] as List).join(', ')} kHz: ${ncdxf['schedule']} (ncdxf.org).',
      'SOTA / POTA "customary" frequencies are community practice, not an official list (unverified); '
          'stay just off the exact QRP centres.',
    ],
    'bands': bands,
  };
}
