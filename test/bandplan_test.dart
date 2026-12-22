import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/refdata/bandplan.dart';
import 'package:qth_dashboard/screens/settings_screen.dart';
import 'package:qth_dashboard/services/bandplan_service.dart';
import 'package:qth_dashboard/services/poi_service.dart';
import 'package:qth_dashboard/theme/palette.dart';
import 'package:qth_dashboard/widgets/bandplan_screen.dart';

String _read(String path) => File(path).readAsStringSync();

Bandplan _plan(String id) => Bandplan.parse(_read('assets/bandplan/$id.json'));

BandplanService _svc([MemoryGuideStore? store]) =>
    BandplanService(store: store ?? MemoryGuideStore(), loadText: (p) async => _read(p));

bool _pureRedOrBlack(Color c) {
  final argb = c.toARGB32();
  return ((argb >> 8) & 0xFF) == 0 && (argb & 0xFF) == 0;
}

int _mhz(num v) => (v * 1e6).round();
int _khz(num v) => (v * 1e3).round();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final r1 = _plan('iaru_r1'), r2 = _plan('iaru_r2'), r3 = _plan('iaru_r3');
  final plans = {'iaru_r1': r1, 'iaru_r2': r2, 'iaru_r3': r3};

  group('bundled plans', () {
    test('index lists one plan per region; every plan parses, is valid and matches its entry', () {
      final idx = BandplanIndex.parse(_read('assets/bandplan/index.json'));
      expect(idx.plans.map((p) => p.region), [1, 2, 3]);
      for (final e in idx.plans) {
        final p = plans[e.id]!;
        expect(File('assets/bandplan/${e.file}').existsSync(), isTrue);
        expect(p.region, e.region);
        expect(p.validate(), isEmpty, reason: e.id);
        expect(p.licences.map((l) => l.id), e.licences, reason: e.id);
        expect(p.bands.length, greaterThan(10), reason: e.id);
        expect(p.disclaimer, contains('national regulations'));
        expect(p.source, isNotEmpty);
        expect(p.attribution, contains('IARU'));
      }
    });

    test('decode + parse is cheap enough for the UI thread (measured)', () {
      for (final id in plans.keys) {
        final text = _read('assets/bandplan/$id.json');
        final sw = Stopwatch()..start();
        for (var i = 0; i < 20; i++) {
          Bandplan.parse(text);
        }
        final ms = sw.elapsedMicroseconds / 20 / 1000;
        // ignore: avoid_print
        print('$id: ${text.length} bytes, parse ${ms.toStringAsFixed(2)} ms');
        expect(text.length, lessThan(100 * 1024));
        expect(ms, lessThan(100)); // wall clock, loose: CI / busy PCs (typ. 1–5 ms)
      }
    });

    test('every text is English (no Polish leftovers)', () {
      expect(polishLeftover('wszystkie'), isTrue);
      expect(polishLeftover('przemienniki wej.'), isTrue);
      expect(polishLeftover('wąskie'), isTrue);
      expect(polishLeftover('all modes · narrow digital'), isFalse);
      for (final id in plans.keys) {
        void scan(Object? v, String at) {
          if (v is String) expect(polishLeftover(v), isFalse, reason: '$id $at: $v');
          if (v is Map) v.forEach((k, x) => scan(x, '$at.$k'));
          if (v is List) {
            for (var i = 0; i < v.length; i++) {
              scan(v[i], '$at[$i]');
            }
          }
        }

        scan(jsonDecode(_read('assets/bandplan/$id.json')), r'$');
      }
    });

    test('segments ordered inside their band; centres inside; numbers kept exact', () {
      for (final p in plans.values) {
        for (final b in p.bands) {
          for (var i = 1; i < b.segments.length; i++) {
            expect(b.segments[i].fromHz, greaterThanOrEqualTo(b.segments[i - 1].toHz), reason: '${p.id} ${b.id}');
          }
        }
      }
      // Spot checks against the source (R1 YAML / research digest).
      final m2 = r1.bandById('2m')!;
      expect(m2.segments.firstWhere((s) => s.fromHz == _mhz(144.794)).toHz, _mhz(144.9625));
      expect(r1.bandById('60m')!.fromHz, _khz(5351.5));
      expect(r1.bandById('40m')!.centres.any((c) => c.freqHz == _khz(7047.5)), isTrue);
      expect(r2.bandById('80m')!.toHz, _khz(4000));
      expect(r3.bandById('80m')!.toHz, _khz(3900));
    });

    test('Region 1 presets: category 1 = every band, category 3 = the listed bands at 100 W', () {
      final kat3 = {'160m', '80m', '40m', '30m', '20m', '17m', '15m', '12m', '10m', '2m', '70cm', '3cm'};
      for (final b in r1.bands) {
        expect(b.licence['pl_kat1']!.allowed, isTrue, reason: b.id);
        expect(b.licence['pl_kat3']!.allowed, kat3.contains(b.id), reason: b.id);
        if (kat3.contains(b.id)) expect(b.licence['pl_kat3']!.power, '100 W');
      }
      expect(r1.bandById('20m')!.licence['pl_kat1']!.power, '500 W');
      expect(r1.bandById('60m')!.licence['pl_kat1']!.power, '15 W EIRP');
      expect(r1.bandById('6m')!.licence['pl_kat1']!.power, '100 W EIRP');
      expect(r1.bandById('2200m')!.licence['pl_kat1']!.power, '1 W EIRP');
    });

    test('Region 2 US classes: sub-bands per class; Region 3 has no presets', () {
      expect(r2.licences.map((l) => l.id), containsAll(['us_technician', 'us_general', 'us_extra']));
      final g20 = r2.bandById('20m')!.licence['us_general']!;
      expect(g20.ranges.map((r) => (r.fromHz, r.toHz)), [(_khz(14025), _khz(14150)), (_khz(14225), _khz(14350))]);
      expect(r2.bandById('20m')!.licence['us_technician']!.allowed, isFalse);
      expect(r2.bandById('30m')!.licence['us_extra']!.power, '200 W PEP');
      expect(r2.bandById('60m')!.licence['us_extra']!.power, '9.15 W ERP');
      expect(r2.bandById('2m')!.licence['us_technician']!.allowed, isTrue);
      expect(r3.licences, isEmpty);
    });

    test('emergency centres, unverified markers and source caveats are kept', () {
      List<int> emg(Bandplan p) => [for (final b in p.bands) for (final c in b.centres) if (c.emergency) c.freqHz!];
      expect(emg(r1), containsAll([_khz(3760), _khz(7110), _khz(14300), _khz(18160), _khz(21360), _mhz(145.5)]));
      expect(emg(r2), containsAll([_khz(3750), _khz(3985), _khz(7060), _khz(7240), _khz(7275), _khz(14300)]));
      expect(emg(r3), containsAll([_khz(3600), _khz(7110), _khz(14300)]));
      // Customary SOTA / POTA frequencies (all regions) and JA / VK calling channels: unverified.
      for (final p in plans.values) {
        final c = p.bandById('20m')!.centres.firstWhere((c) => c.freqHz == _khz(14062));
        expect(c.verified, isFalse, reason: p.id);
        expect(c.text, contains('customary'));
      }
      final unverified = [for (final b in r3.bands) for (final c in b.centres) if (!c.verified) c.text];
      expect(unverified.where((t) => t.contains('Japan') || t.contains('Australia')).length, 4);
      expect(r3.bandById('23cm')!.notes, contains('Unverified'));
      // Caveats of the sources stay visible.
      expect(r2.bandById('80m')!.notes, contains('3625'));
      expect(r2.bandById('6m')!.notes, contains('500 kHz'));
      expect(r3.bandById('30m')!.notes, contains('10100'));
      expect(r3.bandById('10m')!.notes, contains('29590'));
      expect(r2.bandById('60m')!.notes, contains('91 FR 1430'));
      // Local repeaters left out.
      expect(_read('assets/bandplan/iaru_r1.json'), isNot(contains('SR9')));
    });
  });

  group('frequency parsing', () {
    test('unit rules', () {
      expect(frequencyCandidates('14.074').first, _mhz(14.074));
      expect(frequencyCandidates('14,074').first, _mhz(14.074));
      expect(frequencyCandidates('7074').first, _khz(7074));
      expect(frequencyCandidates('145.500').first, _mhz(145.5));
      expect(frequencyCandidates('14074 kHz'), [_khz(14074)]);
      expect(frequencyCandidates('14.074MHz'), [_mhz(14.074)]);
      expect(frequencyCandidates('10.368 G'), [(10.368e9).round()]);
      expect(frequencyCandidates('14 074'), [_khz(14074), _mhz(14074)]);
      expect(frequencyCandidates(''), isEmpty);
      expect(frequencyCandidates('abc'), isEmpty);
      expect(frequencyCandidates('0'), isEmpty);
    });

    test('formatting', () {
      expect(formatFrequency(_khz(14074), 'kHz'), '14074 kHz');
      expect(formatFrequency(_khz(7047.5), 'kHz'), '7047.5 kHz');
      expect(formatFrequency(_mhz(145.5), 'MHz'), '145.500 MHz');
      expect(formatFrequency(_mhz(144.9625), 'MHz'), '144.9625 MHz');
    });
  });

  group('lookup (Region 1, defaults: category 1, common modes)', () {
    final v = BandplanView(r1, BandplanConfig.defaults);

    test('in a segment, allowed', () {
      final l = v.lookup('14.074');
      expect(l.band!.id, '20m');
      expect(l.segment!.type, 'nb');
      expect(l.usableModes, contains(BandMode.digital));
      expect(l.ok, isTrue);
      expect(l.power, '500 W');
      expect(l.nearby.first.text, contains('FT8 14074'));
      expect(v.lookup('7074').band!.id, '40m');
      expect(v.lookup('145.500').nearby.first.emergency, isTrue);
    });

    test('edges, gaps, outside, other unit', () {
      expect(v.lookup('14000').segment!.fromHz, _khz(14000));
      expect(v.lookup('14060').segment!.fromHz, _khz(14060), reason: 'a boundary belongs to the upper segment');
      expect(v.lookup('14350').segment!.toHz, _khz(14350), reason: 'the top edge belongs to the band');
      final gap = v.lookup('144.4905');
      expect(gap.band!.id, '2m');
      expect(gap.segment, isNull);
      expect(gap.ok, isFalse);
      final out = v.lookup('14.3505');
      expect(out.inBand, isFalse);
      expect(out.nearestBand!.id, '20m');
      expect(v.lookup('xyz').valid, isFalse);
      final amb = v.lookup('10120');
      expect(amb.band!.id, '30m');
      expect(amb.alternatives.map((b) => b.id), ['3cm']);
      expect(v.lookup('10368.2').band!.id, '3cm');
      expect(v.lookup('24.048').band!.id, '1.2cm', reason: 'GHz reading when MHz / kHz miss');
      expect(v.lookup('5760').band!.id, '6cm');
    });

    test('licence and mode verdicts', () {
      final kat3 = BandplanView(r1, BandplanConfig.defaults.withLicence('iaru_r1', 'pl_kat3'));
      expect(kat3.lookup('50.150').inLicence, isFalse);
      expect(kat3.lookup('50.150').ok, isFalse);
      expect(kat3.lookup('14.285').power, '100 W');
      final ssbOnly = BandplanView(r1, BandplanConfig.defaults.copyWith(modes: {BandMode.ssb}));
      expect(ssbOnly.lookup('14.074').usableModes, isEmpty);
      expect(ssbOnly.lookup('14.074').ok, isFalse);
      expect(ssbOnly.lookup('14.285').ok, isTrue);
    });

    test('US General: sub-bands decide (Region 2)', () {
      final g = BandplanView(r2, BandplanConfig.defaults.withLicence('iaru_r2', 'us_general'));
      expect(g.lookup('14.200').inLicence, isFalse, reason: 'Extra-only phone segment');
      expect(g.lookup('14.250').ok, isTrue);
      expect(g.lookup('14.250').licenceRange!.use, 'CW, phone and image');
      final ft8 = g.lookup('14.074');
      expect(ft8.licenceRange!.use, 'CW and data');
      expect(ft8.usableModes, {BandMode.cw, BandMode.digital});
      final t = BandplanView(r2, BandplanConfig.defaults.withLicence('iaru_r2', 'us_technician'));
      expect(t.available(r2.bandById('20m')!), isFalse);
      expect(t.lookup('28.400').ok, isTrue);
      expect(t.lookup('28.600').inLicence, isFalse);
    });

    test('quick centres follow the modes; emergency centres apart and always visible', () {
      final q = v.quickCentres(r1.bandById('20m')!).map((c) => c.text).toList();
      expect(q, containsAll(['QRP CW 14060', 'FT8 14074', 'QRP SSB 14285']));
      expect(q.any((t) => t.contains('EMCOM')), isFalse);
      expect(q.length, lessThanOrEqualTo(5));
      final cw = BandplanView(r1, BandplanConfig.defaults.copyWith(modes: {BandMode.cw}));
      final qc = cw.quickCentres(r1.bandById('20m')!).map((c) => c.text);
      expect(qc.any((t) => t.contains('SSB')), isFalse);
      expect(qc, contains('QRP CW 14060'));
      final none = BandplanView(r1, BandplanConfig.defaults.copyWith(modes: {}));
      expect(none.centres(r1.bandById('20m')!).where((c) => c.emergency), isNotEmpty);
      expect(none.emergencyCentres(r1.bandById('20m')!).single.text, 'EMCOM 14300');
    });

    test('available bands per licence choice', () {
      expect(v.availableBands.length, r1.bands.length);
      final kat3 = BandplanView(r1, BandplanConfig.defaults.withLicence('iaru_r1', 'pl_kat3'));
      expect(kat3.availableBands.map((b) => b.id), isNot(contains('60m')));
      final custom = BandplanView(
          r1, BandplanConfig.defaults.withLicence('iaru_r1', BandplanConfig.custom).copyWith(customBands: {'20m', '2m'}));
      expect(custom.availableBands.map((b) => b.id), ['20m', '2m']);
      expect(custom.power(r1.bandById('20m')!), isNull);
      // A plan without a stored choice: every band.
      final r3all = BandplanView(r3, BandplanConfig.defaults);
      expect(r3all.isAll, isTrue);
      expect(r3all.availableBands.length, r3.bands.length);
    });
  });

  group('ITU region', () {
    // Test cases of the research digest (47 CFR 2.104(b) lines + outlines).
    const cases = <(String, double, double, int)>[
      ('Warsaw', 52.23, 21.01, 1), ('Reykjavik', 64.15, -21.9, 1), ('Azores', 38.7, -27.2, 1),
      ('Cape Verde', 14.9, -23.5, 1), ('Madeira', 32.7, -16.9, 1), ('Nuuk', 64.2, -51.7, 2),
      ('Daneborg E Greenland', 74.3, -20.2, 2), ('Jan Mayen', 71, -8.5, 1), ('Ascension', -7.9, -14.4, 1),
      ('Fernando de Noronha', -3.85, -32.4, 2), ('New York', 40.7, -74, 2), ('Santiago', -33.4, -70.6, 2),
      ('Honolulu', 21.3, -157.9, 2), ('Anchorage', 61.2, -149.9, 2), ('Attu', 52.9, 173.2, 2),
      ('Midway', 28.2, -177.4, 2), ('Easter Is', -27.1, -109.3, 2), ('Tahiti', -17.5, -149.6, 3),
      ('Kiritimati', 1.9, -157.4, 3), ('Samoa', -13.8, -171.8, 3), ('Auckland', -36.8, 174.8, 3),
      ('Sydney', -33.9, 151.2, 3), ('Tokyo', 35.7, 139.7, 3), ('Sapporo', 43.06, 141.35, 3),
      ('Beijing', 39.9, 116.4, 3), ('Mohe China', 52.97, 122.5, 3), ('Harbin', 45.8, 126.6, 3),
      ('Urumqi', 43.8, 87.6, 3), ('Delhi', 28.6, 77.2, 3), ('Karachi', 24.9, 67, 3), ('Kabul', 34.5, 69.2, 3),
      ('Tehran', 35.7, 51.4, 3), ('Tabriz', 38.1, 46.3, 3), ('Mashhad', 36.3, 59.6, 3), ('Seoul', 37.6, 127, 3),
      ('Baku', 40.4, 49.9, 1), ('Tbilisi', 41.7, 44.8, 1), ('Yerevan', 40.2, 44.5, 1), ('Van', 38.5, 43.4, 1),
      ('Baghdad', 33.3, 44.4, 1), ('Riyadh', 24.7, 46.7, 1), ('Dubai', 25.2, 55.3, 1), ('Muscat', 23.6, 58.4, 1),
      ('Ashgabat', 37.95, 58.4, 1), ('Tashkent', 41.3, 69.3, 1), ('Dushanbe', 38.56, 68.8, 1),
      ('Bishkek', 42.9, 74.6, 1), ('Almaty', 43.2, 76.9, 1), ('Ulaanbaatar', 47.9, 106.9, 1),
      ('Vladivostok', 43.1, 131.9, 1), ('Yuzhno-Sakhalinsk', 46.96, 142.7, 1), ('Petropavlovsk', 53, 158.6, 1),
      ('Anadyr', 64.7, 177.5, 1), ('Novosibirsk', 55, 83, 1), ('Mauritius', -20.2, 57.5, 1), ('Male', 4.2, 73.5, 3),
    ];
    for (final (name, lat, lon, region) in cases) {
      test('$name → Region $region', () => expect(ituRegion(lat, lon), region));
    }
    test('longitude wrap and poles', () {
      expect(ituRegion(52.23, 21.01 + 360), 1);
      expect(ituRegion(40.7, -74 - 360), 2);
      expect(ituRegion(89.9, 0), 1);
      expect(ituRegion(-89.9, 100), 3);
    });

    test('resolveRegion: chosen, automatic from a position, last used without one', () {
      const c = BandplanConfig.defaults;
      expect(resolveRegion(c.copyWith(region: 3)).region, 3);
      final auto = resolveRegion(c, lat: 40.7, lon: -74);
      expect(auto.region, 2);
      expect(auto.reason, 'Auto: Region 2 from your position');
      final none = resolveRegion(c.copyWith(lastRegion: 3));
      expect(none.region, 3);
      expect(none.reason, contains('last used'));
    });
  });

  group('settings', () {
    test('JSON round trip; damaged values fall back field by field', () {
      final c = BandplanConfig.defaults.copyWith(
          region: 2, lastRegion: 2, customBands: {'20m'}, modes: {BandMode.cw}).withLicence('iaru_r2', 'us_general');
      expect(BandplanConfig.fromJson(jsonDecode(jsonEncode(c.toJson()))), c);
      expect(BandplanConfig.fromJson(null), BandplanConfig.defaults);
      final bad = BandplanConfig.fromJson({'region': 9, 'modes': ['cw', 'nope'], 'licences': 'x'});
      expect(bad.region, 0);
      expect(bad.modes, {BandMode.cw});
      expect(bad.licences, BandplanConfig.defaults.licences);
    });

    test('service persists, notifies, re-reads; files load once', () async {
      final store = MemoryGuideStore();
      final s = _svc(store);
      var notified = 0;
      s.config.addListener(() => notified++);
      s.setConfig(s.config.value.copyWith(modes: {BandMode.cw}));
      expect(notified, 1);
      s.setConfig(s.config.value.copyWith(modes: {BandMode.cw}));
      expect(notified, 1, reason: 'no change, no write');
      expect(_svc(store).config.value.modes, {BandMode.cw}, reason: 'a new reader sees the stored settings');

      final a = await s.resolve(lat: 52.2, lon: 21);
      expect(a.plan.id, 'iaru_r1');
      expect(a.reason, 'Auto: Region 1 from your position');
      final b = await s.resolve(lat: 40.7, lon: -74);
      expect(b.plan.id, 'iaru_r2');
      expect(s.config.value.lastRegion, 2, reason: 'automatic choice remembered');
      final c = await s.resolve();
      expect(c.plan.id, 'iaru_r2');
      await s.resolve(lat: 40.7, lon: -74);
      expect(s.loads, 3, reason: 'index + two plans, each read once');
    });

    test('a region without a plan falls back to Region 1 with a note', () async {
      final s = BandplanService(
          store: MemoryGuideStore(),
          loadText: (p) async => p.endsWith('index.json')
              ? '{"format":1,"plans":[{"id":"iaru_r1","name":"R1","region":1,"file":"iaru_r1.json"}]}'
              : _read(p));
      s.setConfig(s.config.value.copyWith(region: 3));
      final r = await s.resolve();
      expect(r.plan.id, 'iaru_r1');
      expect(r.fallback, contains('No Region 3 plan yet'));
    });
  });

  test('night palette: band segment colours are pure red', () {
    const night = Palette(false);
    for (final t in ['cw', 'nb', 'dig', 'all', 'fm', 'rep', 'bcn', 'sat', 'x', '?']) {
      expect(_pureRedOrBlack(night.bandSegment(t)), isTrue, reason: t);
      expect(_pureRedOrBlack(night.bandSegment(t).withValues(alpha: 0.3)), isTrue, reason: t);
    }
  });

  group('screens', () {
    final tmp = Directory.systemTemp.createTempSync('qth_bandplan_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    setUpAll(() async {
      await GetStorage.init();
      await GetStorage().erase();
    });

    Future<BandplanService> pump(WidgetTester t,
        {bool dayMode = true, BandplanConfig? config, Size size = const Size(360, 3000), double? lat, double? lon}) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final s = _svc();
      if (config != null) s.setConfig(config);
      await t.pumpWidget(MaterialApp(home: BandplanScreen(dayMode: dayMode, service: s, lat: lat, lon: lon)));
      await t.pumpAndSettle();
      return s;
    }

    String rowText(WidgetTester t, String band) => t
        .widgetList<RichText>(find.descendant(of: find.byKey(ValueKey('bandRow_$band')), matching: find.byType(RichText)))
        .map((r) => r.text.toPlainText())
        .join(' | ');

    testWidgets('quick view: one line per band with calling / QRP / FT8 centres, EMCOM in warning style',
        (t) async {
      await pump(t, lat: 50.06, lon: 19.94);
      expect(find.textContaining('Auto: Region 1 from your position'), findsOneWidget);
      expect(rowText(t, '20m'), allOf(contains('QRP CW 14060'), contains('FT8 14074'), contains('QRP SSB 14285')));
      final emcom = find.byKey(const ValueKey('bandQuickEmcom_20m_0'));
      expect(emcom, findsOneWidget);
      final box = t.widget<Container>(find.descendant(of: emcom, matching: find.byType(Container)).first);
      expect((box.decoration as BoxDecoration).color, Palette.of(true).emergency);
      expect(find.byKey(const ValueKey('bandplanShowAll')), findsNothing, reason: 'category 1: every band');
    });

    testWidgets('every band row shows its numeric range', (t) async {
      await pump(t);
      expect(rowText(t, '20m'), contains('14000–14350 kHz'));
      expect(rowText(t, '2m'), contains('144–146 MHz'));
    });

    test('bar boundary labels: numeric, edges always shown, no overlaps, at 360 dp', () {
      double measure(String s) => s.length * 6.5; // ~11 px tabular figures
      for (final b in r1.bands) {
        expect(BandSegmentBarPainter.label(b, b.fromHz), isNot(contains(' ')));
        final l = BandSegmentBarPainter.layoutLabels(b, 336, measure);
        final hz = {for (final x in l) x.hz};
        expect(hz, containsAll([b.fromHz, b.toHz]), reason: b.id);
        for (final a in l) {
          expect(a.x, greaterThanOrEqualTo(0));
          expect(a.x + a.width, lessThanOrEqualTo(336 + 0.01));
          for (final o in l) {
            if (identical(a, o) || a.row != o.row) continue;
            expect(a.x + a.width <= o.x || o.x + o.width <= a.x, isTrue, reason: '${b.id} ${a.hz}/${o.hz}');
          }
        }
        if (b.segments.length >= 3) expect(l.length, greaterThan(3), reason: '${b.id}: inner boundaries labelled');
      }
      final m2 = r1.bands.firstWhere((b) => b.id == '2m');
      expect(BandSegmentBarPainter.label(m2, 144150000), '144.15');
      expect(BandSegmentBarPainter.label(m2, 144000000), '144');
      final m20 = r1.bands.firstWhere((b) => b.id == '20m');
      expect(BandSegmentBarPainter.label(m20, 14070000), '14070');
    });

    testWidgets('category 3 hides other bands behind "Show all bands"', (t) async {
      await pump(t, config: BandplanConfig.defaults.withLicence('iaru_r1', 'pl_kat3'));
      expect(find.byKey(const ValueKey('bandRow_60m')), findsNothing);
      await t.ensureVisible(find.byKey(const ValueKey('bandplanShowAll')));
      await t.tap(find.byKey(const ValueKey('bandplanShowAll')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('bandRow_60m')), findsOneWidget);
    });

    testWidgets('lookup field: band, segment and verdict', (t) async {
      await pump(t);
      await t.enterText(find.byKey(const ValueKey('bandplanLookup')), '14.074');
      await t.pump();
      final result = find.byKey(const ValueKey('bandplanLookupResult'));
      expect(find.descendant(of: result, matching: find.textContaining('20 m')), findsOneWidget);
      expect(find.descendant(of: result, matching: find.textContaining('OK for you')), findsOneWidget);
      await t.enterText(find.byKey(const ValueKey('bandplanLookup')), '27.5');
      await t.pump();
      expect(find.textContaining('outside the amateur bands'), findsOneWidget);
    });

    testWidgets('modes filter the quick view and dim segments; follows a change made elsewhere', (t) async {
      final s = await pump(t);
      s.setConfig(s.config.value.copyWith(modes: {BandMode.cw}));
      await t.pumpAndSettle();
      expect(rowText(t, '20m'), isNot(contains('QRP SSB')));
      await t.tap(find.byKey(const ValueKey('bandRow_20m')));
      await t.pumpAndSettle();
      Color? colorOf(String key) => t
          .widget<RichText>(find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(RichText)).first)
          .text
          .style
          ?.color;
      const p = Palette(true);
      expect(colorOf('bandSeg_20m_0'), p.textPrimary, reason: 'CW segment usable');
      expect(colorOf('bandSeg_20m_4'), p.textFaint, reason: 'beacon segment dimmed');
    });

    testWidgets('night mode: everything on screen is pure red', (t) async {
      await pump(t, dayMode: false, size: const Size(411, 3000));
      await t.tap(find.byKey(const ValueKey('bandRow_20m')));
      await t.enterText(find.byKey(const ValueKey('bandplanLookup')), '145.5');
      await t.pumpAndSettle();
      final leaks = <String>[];
      void check(Color? c, String what) {
        if (c != null && !_pureRedOrBlack(c)) leaks.add('$what ${c.toARGB32().toRadixString(16)}');
      }

      for (final r in t.widgetList<RichText>(find.byType(RichText))) {
        r.text.visitChildren((s) {
          check(s.style?.color, 'text "${(s as TextSpan).text}"');
          check(s.style?.backgroundColor, 'text bg');
          return true;
        });
      }
      for (final i in t.widgetList<Icon>(find.byType(Icon))) {
        check(i.color, 'icon ${i.icon}');
      }
      for (final c in t.widgetList<Container>(find.byType(Container))) {
        final d = c.decoration;
        if (d is BoxDecoration) check(d.color, 'box');
        check(c.color, 'container');
      }
      expect(leaks, isEmpty);
    });

    testWidgets('settings: modes, bands (switch to Custom), region with US classes', (t) async {
      t.view.physicalSize = const Size(411, 2400);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final s = _svc();
      await t.pumpWidget(MaterialApp(home: BandplanSettingsScreen(dayMode: false, service: s)));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('bandplanMode_satellite')));
      await t.pumpAndSettle();
      expect(s.config.value.modes, contains(BandMode.satellite));
      await t.tap(find.byKey(const ValueKey('bandplanLicence_pl_kat3')));
      await t.pumpAndSettle();
      expect(s.config.value.licenceFor('iaru_r1'), 'pl_kat3');
      await t.tap(find.byKey(const ValueKey('bandplanBand_60m')));
      await t.pumpAndSettle();
      expect(s.config.value.licenceFor('iaru_r1'), BandplanConfig.custom);
      expect(s.config.value.customBands, containsAll(['60m', '20m', '2m']));
      expect(s.config.value.customBands, isNot(contains('6m')));
      await t.tap(find.byKey(const ValueKey('bandplanRegion_2')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('bandplanLicence_us_general')), findsOneWidget);
      expect(find.byKey(const ValueKey('bandplanLicence_pl_kat3')), findsNothing);
      expect(find.byKey(const ValueKey('bandplanLicence_all')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('bandplanLicence_us_general')));
      await t.pumpAndSettle();
      expect(s.config.value.licenceFor('iaru_r2'), 'us_general');
      expect(s.config.value.licenceFor('iaru_r1'), BandplanConfig.custom, reason: 'per plan');
    });

    testWidgets('Settings: Bandplan tiles open the reference and its settings', (t) async {
      t.view.physicalSize = const Size(1080, 6000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      PoiService.instance.init();
      await t.pumpWidget(const MaterialApp(home: SettingsScreen(dayMode: false)));
      await t.pump();
      final tile = find.byKey(const ValueKey('settingsBandplan'));
      await t.ensureVisible(tile);
      await t.tap(tile);
      await t.pumpAndSettle();
      expect(find.byType(BandplanScreen), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('bandplanSettings')));
      await t.pumpAndSettle();
      expect(find.byType(BandplanSettingsScreen), findsOneWidget);
    });
  });
}
