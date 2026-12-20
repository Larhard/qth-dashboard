import 'dart:convert';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/activation_import.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';

/// ADIF field with a character-count length.
String f(String name, String v) => '<$name:${v.length}>$v';

bool allKnown(PoiCategory c, String ref) => true;

final today = DateTime(2026, 6, 15);

List<DateTime> dates(ActivationImportResult r, PoiCategory c, String ref) => r.log.datesFor(c, ref);

void main() {
  group('detectActivationImportFormat', () {
    test('json, adif with / without header, unknown', () {
      expect(detectActivationImportFormat('\uFEFF  {"format":1}'), ActivationImportFormat.json);
      expect(detectActivationImportFormat('Log export\n<ADIF_VER:5>3.1.4<EOH>\n<CALL:4>SP9X<EOR>'),
          ActivationImportFormat.adif);
      expect(detectActivationImportFormat('<call:4>SP9X <eor>'), ActivationImportFormat.adif);
      expect(detectActivationImportFormat('ref,date\nSP/BT-001,2025-01-01'), ActivationImportFormat.unknown);
      expect(detectActivationImportFormat(''), ActivationImportFormat.unknown);
    });

    test('unknown content → warning, nothing imported', () {
      final s = scanActivationImport('hello world');
      expect(s.format, ActivationImportFormat.unknown);
      expect(s.log.isEmpty, isTrue);
      expect(s.warnings, isNotEmpty);
    });
  });

  group('parseAdif', () {
    test('header skipped, case-insensitive tags, optional type, activator refs per program', () {
      final text = 'Exported by X <not a tag>\n<ADIF_VER:5>3.1.4 <PROGRAMID:4>Test\n<EOH>\n'
          '<call:5>SP9AB <qso_date:8:D>20250714 <my_sota_ref:9>sp/bt-001 <eor>\n'
          '${f('CALL', 'DL1X')}${f('QSO_DATE', '20250714')}${f('MY_POTA_REF', 'PL-0001')}<EOR>\n'
          '${f('CALL', 'G4X')}${f('QSO_DATE', '20250801')}${f('MY_WWFF_REF', 'SPFF-0001')}<EOR>\n'
          '${f('CALL', 'G4X')}${f('QSO_DATE', '20250802')}${f('MY_IOTA', 'eu005')}<EOR>\n';
      final r = parseAdif(text, knownRef: allKnown, today: today);
      expect(r.format, ActivationImportFormat.adif);
      expect(r.records, 4);
      expect(dates(r, PoiCategory.sota, 'SP/BT-001'), [DateTime(2025, 7, 14)]);
      expect(dates(r, PoiCategory.pota, 'PL-0001'), [DateTime(2025, 7, 14)]);
      expect(dates(r, PoiCategory.wwff, 'SPFF-0001'), [DateTime(2025, 8, 1)]);
      expect(dates(r, PoiCategory.iota, 'EU-005'), [DateTime(2025, 8, 2)], reason: 'IOTA normalised');
      expect(r.refs, 4);
      expect(r.activationDays, 4);
      expect(r.perProgram, {PoiCategory.sota: 1, PoiCategory.pota: 1, PoiCategory.wwff: 1, PoiCategory.iota: 1});
      expect(r.warnings, isEmpty);
    });

    test('a file without header (starts with a tag) is read from the start', () {
      final text = '${f('QSO_DATE', '20250101')}${f('MY_SOTA_REF', 'OE/TI-001')}<EOR>';
      final r = parseAdif(text, knownRef: allKnown, today: today);
      expect(r.records, 1);
      expect(r.log.isActivated(PoiCategory.sota, 'OE/TI-001'), isTrue);
    });

    test('many QSOs on one day → one activation day', () {
      final b = StringBuffer();
      for (var i = 0; i < 30; i++) {
        b.write('${f('CALL', 'X$i')}${f('QSO_DATE', '20250714')}${f('MY_SOTA_REF', 'SP/BT-001')}<EOR>\n');
      }
      final r = parseAdif(b.toString(), knownRef: allKnown, today: today);
      expect(r.records, 30);
      expect(r.activationDays, 1);
      expect(r.refs, 1);
    });

    test('two-fers split on , and ; with @ suffix stripped', () {
      final text = '${f('QSO_DATE', '20250501')}${f('MY_POTA_REF', 'US-0001@US-CA, US-0002@US-NV;US-0003')}<EOR>'
          '${f('QSO_DATE', '20250502')}${f('MY_SIG', 'pota')}${f('MY_SIG_INFO', 'us-0004@US-CA,US-0001')}<EOR>';
      final r = parseAdif(text, knownRef: allKnown, today: today);
      expect(r.log.refsFor(PoiCategory.pota), {'US-0001', 'US-0002', 'US-0003', 'US-0004'});
      expect(dates(r, PoiCategory.pota, 'US-0001'), [DateTime(2025, 5, 1), DateTime(2025, 5, 2)]);
      expect(r.activationDays, 5);
    });

    test('MY_SIG generic: program names by id / tag / label abbreviation; unsupported warned', () {
      final text = '${f('QSO_DATE', '20250501')}${f('MY_SIG', 'GMA')}${f('MY_SIG_INFO', 'dl/al-001')}<EOR>'
          '${f('QSO_DATE', '20250501')}${f('MY_SIG', 'COTA')}${f('MY_SIG_INFO', '3A-00001')}<EOR>'
          '${f('QSO_DATE', '20250501')}${f('MY_SIG', 'wca')}${f('MY_SIG_INFO', '3A-00002')}<EOR>'
          '${f('QSO_DATE', '20250501')}${f('MY_SIG', 'SiOTA')}${f('MY_SIG_INFO', 'VK-ABN2')}<EOR>'
          '${f('QSO_DATE', '20250501')}${f('MY_SIG', 'WWFF')}${f('MY_SIG_INFO', 'SPFF-0002')}<EOR>'
          '${f('QSO_DATE', '20250501')}${f('MY_SIG', 'FOOTA')}${f('MY_SIG_INFO', 'X-1')}<EOR>'
          '${f('QSO_DATE', '20250501')}${f('MY_SIG', 'FOOTA')}${f('MY_SIG_INFO', 'X-2')}<EOR>';
      final r = parseAdif(text, knownRef: allKnown, today: today);
      expect(r.log.refsFor(PoiCategory.gma), {'DL/AL-001'});
      expect(r.log.refsFor(PoiCategory.wca), {'3A-00001', '3A-00002'});
      expect(r.log.refsFor(PoiCategory.siota), {'VK-ABN2'});
      expect(r.log.refsFor(PoiCategory.wwff), {'SPFF-0002'});
      expect(r.warnings.single, contains('FOOTA'));
      expect(r.warnings.single, contains('2 QSOs'));
      expect(adifSigProgram(' llota '), PoiCategory.llota);
      expect(adifSigProgram('nope'), isNull);
    });

    test('other-station fields are never read (chaser QSOs)', () {
      final text = '${f('QSO_DATE', '20250501')}${f('SOTA_REF', 'SP/BT-001')}${f('POTA_REF', 'PL-0001')}'
          '${f('WWFF_REF', 'SPFF-0001')}${f('IOTA', 'EU-005')}${f('SIG', 'POTA')}${f('SIG_INFO', 'PL-0002')}<EOR>';
      final r = parseAdif(text, knownRef: allKnown, today: today);
      expect(r.records, 1);
      expect(r.recordsWithoutRef, 1);
      expect(r.isEmpty, isTrue);
      expect(r.summary(), contains('no activations found'));
    });

    test('future dates dropped (tomorrow kept: UTC may be a day ahead)', () {
      final text = '${f('QSO_DATE', '20260616')}${f('MY_SOTA_REF', 'SP/BT-001')}<EOR>'
          '${f('QSO_DATE', '20260617')}${f('MY_SOTA_REF', 'SP/BT-002')}<EOR>'
          '${f('QSO_DATE', '20270101')}${f('MY_SOTA_REF', 'SP/BT-003')}<EOR>';
      final r = parseAdif(text, knownRef: allKnown, today: DateTime(2026, 6, 15, 23));
      expect(r.log.refsFor(PoiCategory.sota), {'SP/BT-001'});
      expect(r.futureDropped, 2);
      expect(r.summary(), contains('2 QSOs dated in the future skipped'));
    });

    test('unknown refs counted with a sorted sample, not imported', () {
      final b = StringBuffer();
      for (var i = 0; i < 14; i++) {
        b.write('${f('QSO_DATE', '20250501')}${f('MY_SOTA_REF', 'XX/YY-${(100 + i)}')}<EOR>');
      }
      b.write('${f('QSO_DATE', '20250501')}${f('MY_SOTA_REF', 'SP/BT-001')}<EOR>');
      final r = parseAdif(b.toString(), knownRef: (c, ref) => ref == 'SP/BT-001', today: today);
      expect(r.refs, 1);
      expect(r.unknownRefCount, 14);
      expect(r.unknownRefs, hasLength(ActivationImportResult.unknownSampleSize));
      expect(r.unknownRefs.first, 'SOTA XX/YY-100');
      expect(r.log.isActivated(PoiCategory.sota, 'XX/YY-100'), isFalse);
      expect(r.summary(), contains('14 unknown references (not imported): SOTA XX/YY-100'));
      expect(r.summary(), contains(', …'));
    });

    test('unchecked programs (no reference list) are imported with a warning', () {
      final scan = scanAdif('${f('QSO_DATE', '20250501')}${f('MY_SOTA_REF', 'SP/BT-001')}<EOR>', today: today);
      final r = finishActivationImport(scan, knownRef: (c, ref) => false, unchecked: {PoiCategory.sota});
      expect(r.refs, 1);
      expect(r.unknownRefCount, 0);
      expect(r.warnings.single, contains('no reference list'));
    });

    test('lengths: multibyte values counted in characters', () {
      // "Łódź Kraków" = 11 characters (15 UTF-8 bytes).
      const name = 'Łódź Kraków';
      final text = '<NAME:11>$name<QSO_DATE:8>20250501<MY_SOTA_REF:9>SP/BT-001<EOR>';
      final r = parseAdif(text, knownRef: allKnown, today: today);
      expect(r.log.isActivated(PoiCategory.sota, 'SP/BT-001'), isTrue);
      expect(r.warnings, isEmpty);
    });

    test('lengths: UTF-8 byte counts from other loggers do not swallow the next tag', () {
      const name = 'Łódź Kraków'; // 15 bytes
      final bytes = utf8.encode(name).length;
      final text = '<NAME:$bytes>$name<QSO_DATE:8>20250501<MY_SOTA_REF:9>SP/BT-001<EOR>'
          '<COMMENT:${utf8.encode('😀 x').length}>😀 x<QSO_DATE:8>20250502<MY_SOTA_REF:9>SP/BT-002<EOR>';
      final r = parseAdif(text, knownRef: allKnown, today: today);
      expect(r.log.refsFor(PoiCategory.sota), {'SP/BT-001', 'SP/BT-002'});
      expect(r.warnings, isEmpty);
    });

    test('a byte-counted multibyte value at the end of the file is not "truncated"', () {
      final text = '<QSO_DATE:8>20250501<MY_SOTA_REF:9>SP/BT-001<EOR><NAME:${utf8.encode('Żółw').length}>Żółw';
      final s = scanAdif(text, today: today);
      expect(s.warnings.any((w) => w.contains('truncated')), isFalse);
    });

    test('malformed input → warnings, never a throw', () {
      const cases = [
        '<EOH>',
        '<',
        '<CALL:abc>SP9X<EOR>',
        '<CALL:999>SP9X',
        '<QSO_DATE:8>20250501<MY_SOTA_REF:9>SP/BT-001', // no EOR
        '<QSO_DATE:8>2025XX01<MY_SOTA_REF:9>SP/BT-001<EOR>',
        '<QSO_DATE:8>20250231<MY_SOTA_REF:9>SP/BT-001<EOR>',
        'a < b <QSO_DATE:8>20250501<MY_SOTA_REF:9>SP/BT-002<EOR>',
        '<:5>abcde<EOR>',
        '<MY_SOTA_REF:-1>x<EOR>',
      ];
      for (final t in cases) {
        expect(() => parseAdif(t, knownRef: allKnown, today: today), returnsNormally, reason: t);
      }
      expect(parseAdif('<CALL:abc>SP9X<EOR>', knownRef: allKnown, today: today).warnings.single,
          contains('malformed'));
      expect(parseAdif('<CALL:999>SP9X', knownRef: allKnown, today: today).warnings.join(),
          contains('truncated'));
      final noEor = parseAdif(cases[4], knownRef: allKnown, today: today);
      expect(noEor.log.isActivated(PoiCategory.sota, 'SP/BT-001'), isTrue);
      expect(noEor.warnings.single, contains('<EOR>'));
      final badDate = parseAdif(cases[6], knownRef: allKnown, today: today);
      expect(badDate.isEmpty, isTrue);
      expect(badDate.warnings.single, contains('QSO_DATE'));
      final stray = parseAdif(cases[7], knownRef: allKnown, today: today);
      expect(stray.log.isActivated(PoiCategory.sota, 'SP/BT-002'), isTrue);
    });
  });

  group('JSON backup', () {
    test('export → import round-trip, refs restored unchecked', () {
      final log = ActivationLog()
        ..add(PoiCategory.sota, 'SP/BT-001', DateTime(2025, 7, 14))
        ..add(PoiCategory.sota, 'SP/BT-001', DateTime(2024, 6, 1))
        ..add(PoiCategory.pota, 'PL-0001', DateTime(2025, 1, 1));
      final r = parseActivationJson(log.encode());
      expect(r.format, ActivationImportFormat.json);
      expect(r.log.toJson(), log.toJson());
      expect(r.records, 2);
      expect(r.refs, 2);
      expect(r.activationDays, 3);
      expect(r.perProgram, {PoiCategory.sota: 1, PoiCategory.pota: 1});
      expect(r.summary(), startsWith('Backup: 3 activation days on 2 references (SOTA 1, POTA 1).'));
      expect(r.summary(), isNot(contains('UTC')));
      // Auto-detect goes the same way, and a knownRef never drops backup refs.
      final s = scanActivationImport(log.encode());
      expect(finishActivationImport(s, knownRef: (c, ref) => false).refs, 2);
    });

    test('broken / newer JSON → warning, empty', () {
      expect(parseActivationJson('{"format":').warnings.single, contains('not valid JSON'));
      expect(parseActivationJson('{"format":99,"activations":[]}').warnings.single, contains('Unsupported'));
      expect(parseActivationJson('{"format":99}').isEmpty, isTrue);
    });
  });

  test('preview summary for an ADIF import', () {
    final b = StringBuffer();
    for (var i = 0; i < 1234; i++) {
      final day = 1 + i % 28;
      b.write('${f('QSO_DATE', '202501${day.toString().padLeft(2, '0')}')}'
          '${f('MY_SOTA_REF', 'SP/BT-00${i % 3}')}<EOR>');
    }
    final r = parseAdif(b.toString(), knownRef: allKnown, today: today);
    expect(r.records, 1234);
    expect(r.refs, 3);
    expect(r.activationDays, 84); // 28 days × 3 refs (28 and 3 are coprime)
    expect(
        r.summary(),
        '1,234 QSOs → 84 activation days on 3 references (SOTA 3).\n'
        'Dates are UTC from the log.\n'
        'Importing only adds dates.');
  });

  test('export file name', () {
    expect(activationExportFileName(DateTime(2026, 3, 7, 23, 59)), 'qth_activations_20260307.json');
  });

  test('normalizeActivationRef', () {
    expect(normalizeActivationRef(PoiCategory.sota, '  sp/bt-001 '), 'SP/BT-001');
    expect(normalizeActivationRef(PoiCategory.pota, 'us-0001@US-CA'), 'US-0001');
    expect(normalizeActivationRef(PoiCategory.wlota, 'l  0504'), 'L 0504');
    expect(normalizeActivationRef(PoiCategory.iota, 'EU-5'), 'EU-005');
    expect(normalizeActivationRef(PoiCategory.iota, 'na 123'), 'NA-123');
    expect(normalizeActivationRef(PoiCategory.sota, ' @x'), isNull);
  });

  test('a big log scans in a background isolate (result is sendable)', () async {
    final b = StringBuffer('<ADIF_VER:5>3.1.4<EOH>\n');
    for (var i = 0; i < 20000; i++) {
      b.write('<CALL:5>SP9AB<QSO_DATE:8>2025${(1 + i % 12).toString().padLeft(2, '0')}01'
          '<MY_SOTA_REF:9>SP/BT-00${i % 10}<MY_POTA_REF:7>PL-0001<EOR>\n');
    }
    final text = b.toString();
    final scan = await Isolate.run(() => scanActivationImport(text, today: DateTime(2026, 1, 1)));
    final r = finishActivationImport(scan, knownRef: allKnown);
    expect(r.records, 20000);
    expect(r.refs, 11);
    expect(r.activationDays, 10 * 12 ~/ 2 + 12); // i%10 and i%12 share factor 2 → 60 pairs; POTA 12 days
  });
}
