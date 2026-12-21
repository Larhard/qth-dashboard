import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/map/activation_zone.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/planner/poi_details.dart';
import 'package:qth_dashboard/refdata/activation_rules.dart';
import 'package:qth_dashboard/refdata/program_guides.dart';
import 'package:qth_dashboard/screens/settings_screen.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/poi_service.dart';
import 'package:qth_dashboard/services/program_guide_service.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/utils/formatting.dart';
import 'package:qth_dashboard/widgets/pinned_zones_ui.dart' show pinUnavailableReason;
import 'package:qth_dashboard/widgets/program_guide_screen.dart';
import 'package:qth_dashboard/widgets/ref_detail_sheet.dart';

final _file = File('assets/guides/program_guides.json');

bool _pureRedOrBlack(Color c) {
  final argb = c.toARGB32();
  return ((argb >> 8) & 0xFF) == 0 && (argb & 0xFF) == 0;
}

ProgramGuideService _svc([MemoryGuideStore? store]) =>
    ProgramGuideService(store: store ?? MemoryGuideStore(), loadText: () async => _file.readAsStringSync());

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('bundled guide file', () {
    late ProgramGuides guides;
    setUpAll(() => guides = ProgramGuides.parse(_file.readAsStringSync()));

    test('format, version, one guide per program with an activation rule', () {
      expect(guides.format, 1);
      expect(guides.version, matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
      for (final c in PoiCategory.references) {
        if (activationRules[c] == null) continue;
        expect(guides.of(c), isNotNull, reason: '${c.id} has no guide');
      }
      for (final id in guides.byProgram.keys) {
        expect(PoiCategory.byId(id)?.isReference, isTrue, reason: 'guide $id is not a reference program');
      }
      expect(guides.ordered.length, guides.byProgram.length);
      expect(guides.of(PoiCategory.gia)!.summary, contains('German Islands'));
    });

    test('every item: <= 120 chars, source resolves, unique stable id', () {
      final idPattern = RegExp(r'^(b|o|p|a|c|hut|park|island|lake|lighthouse|volcano)\d+$');
      for (final g in guides.byProgram.values) {
        expect(g.summary, isNotEmpty, reason: g.program);
        expect(g.checked, matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')), reason: g.program);
        expect(g.sources, isNotEmpty, reason: g.program);
        final ids = <String>{};
        for (final i in g.allItems) {
          expect(i.text.length, lessThanOrEqualTo(120), reason: '${g.program} ${i.id}: ${i.text}');
          expect(i.text, isNotEmpty);
          expect(g.source(i.src), isNotNull, reason: '${g.program} ${i.id} src ${i.src}');
          expect(i.id, matches(idPattern), reason: '${g.program} ${i.id}');
          expect(ids.add(i.id), isTrue, reason: '${g.program}: duplicate id ${i.id}');
        }
        for (final s in GuideSection.values) {
          expect(g.section(s), isNotEmpty, reason: '${g.program} ${s.key}');
        }
        expect(g.chaser, isNotEmpty, reason: g.program);
        for (final u in [...g.links.values, ...g.sources.map((s) => s.url)]) {
          expect(u, matches(RegExp(r'^https?://\S+$')), reason: '${g.program}: $u');
          expect(u, isNot(contains('cqgma.org')), reason: 'cqgma.org redirects to gma.rocks');
        }
      }
    });

    test('raw file: no null / empty links, explicit ids on every item', () {
      final j = jsonDecode(_file.readAsStringSync()) as Map<String, dynamic>;
      for (final p in j['programs'] as List) {
        for (final v in (p['links'] as Map).values) {
          expect(v, isA<String>());
          expect((v as String).trim(), isNotEmpty);
        }
      }
      expect(_file.readAsStringSync(), isNot(contains('"verified": null')));
    });

    test('ZLOTA: every asset type has its block; the ref prefix picks one', () {
      final z = guides.of(PoiCategory.zlota)!;
      expect(z.perType.keys.toSet(), zlotaTypeLabels.keys.toSet());
      expect(zlotaAssetType('ZLH/HB-072'), 'hut');
      expect(zlotaAssetType('zli/ak-001'), 'island');
      expect(zlotaAssetType('ZLX/1'), isNull);
      expect(zlotaAssetType(null), isNull);
      final all = z.activatorItems().length;
      final hut = z.activatorItems(type: 'hut').length;
      expect(hut, all - z.perType.entries.where((e) => e.key != 'hut').fold<int>(0, (n, e) => n + e.value.length));
    });

    test('decode + parse of the full file stays small (UI thread, once per session)', () {
      final bytes = _file.readAsBytesSync();
      expect(bytes.length, lessThan(200 * 1024));
      final sw = Stopwatch()..start();
      ProgramGuides.parse(utf8.decode(bytes));
      sw.stop();
      // Generous bound for slow CI; typically ~2-5 ms on the PC.
      expect(sw.elapsedMilliseconds, lessThan(100));
    });
  });

  group('parser', () {
    test('unknown format and malformed input are rejected', () {
      expect(() => ProgramGuides.parse('{"format":2,"programs":[]}'), throwsFormatException);
      expect(() => ProgramGuides.parse('[]'), throwsFormatException);
      expect(() => ProgramGuides.parse('{"format":1}'), throwsFormatException);
    });

    test('tolerant fields: null both-log, empty links dropped, verified default true', () {
      final g = ProgramGuides.parse(jsonEncode({
        'format': 1,
        'version': '2026-12-21',
        'programs': [
          {
            'program': 'bota',
            'checked': '2026-12-21',
            'sources': [
              {'id': 'r', 'title': 'Rules', 'url': 'https://example.org/r'}
            ],
            'summary': ' S ',
            'activator': {
              'before': [
                {'id': 'b1', 'text': 'T', 'src': 'r'},
                {'text': 'no id: skipped', 'src': 'r'},
              ],
              'onSite': [
                {'id': 'o1', 'text': 'U', 'src': 'r', 'verified': false}
              ],
            },
            'chaser': {'items': []},
            'logging': {'bothMustLog': null, 'matching': ''},
            'links': {'rules': 'https://example.org/r', 'alerts': null, 'map': ''},
            'perType': {'bogus': []},
          }
        ],
      })).of(PoiCategory.bota)!;
      expect(g.summary, 'S');
      expect(g.section(GuideSection.before).map((i) => i.id), ['b1']);
      expect(g.section(GuideSection.before).single.verified, isTrue);
      expect(g.section(GuideSection.onSite).single.verified, isFalse);
      expect(g.section(GuideSection.after), isEmpty);
      expect(g.logging.bothMustLog, isNull);
      expect(g.logging.matching, isNull);
      expect(g.links, {'rules': 'https://example.org/r'});
      expect(g.perType, isEmpty);
      expect(g.source('r')!.title, 'Rules');
      expect(g.source('x'), isNull);
    });
  });

  group('ticks', () {
    final t0 = DateTime(2026, 12, 10, 9);
    test('first tick sets the start; last untick clears it', () {
      var t = GuideTicks.empty.toggled('b1', t0);
      expect(t.ids, {'b1'});
      expect(t.started, t0);
      t = t.toggled('o2', DateTime(2026, 12, 11));
      expect(t.started, t0, reason: 'start kept while anything is ticked');
      t = t.toggled('b1', t0).toggled('o2', t0);
      expect(t.isEmpty, isTrue);
      expect(t.started, isNull);
    });

    test('json round trip; junk decodes to empty', () {
      final t = GuideTicks.empty.toggled('b1', t0).toggled('c3', t0);
      final back = GuideTicks.fromJson(jsonDecode(jsonEncode(t.toJson())));
      expect(back.ids, {'b1', 'c3'});
      expect(back.started, t0);
      expect(GuideTicks.fromJson(null).isEmpty, isTrue);
      expect(GuideTicks.fromJson({'t': 'x'}).isEmpty, isTrue);
      expect(GuideTicks.fromJson({'t': [1, '', 'a1']}).ids, {'a1'});
    });

    test('reset offer: an activation logged on/after the first tick day', () {
      final t = GuideTicks.empty.toggled('b1', DateTime(2026, 12, 10, 18));
      expect(t.activatedSinceStart(null), isFalse);
      expect(t.activatedSinceStart(DateTime(2026, 12, 9)), isFalse, reason: 'an older trip');
      expect(t.activatedSinceStart(DateTime(2026, 12, 10)), isTrue, reason: 'same day counts');
      expect(t.activatedSinceStart(DateTime(2027, 1, 2)), isTrue);
      expect(GuideTicks.empty.activatedSinceStart(DateTime(2027)), isFalse);
    });

    test('service: persisted per reference (case-insensitive), reset, other refs untouched', () {
      final store = MemoryGuideStore();
      final s = _svc(store);
      s.toggle(PoiCategory.sota, 'SP/BZ-001', 'b1', now: t0);
      s.toggle(PoiCategory.sota, 'sp/bz-001', 'o1', now: t0);
      s.toggle(PoiCategory.sota, 'SP/BZ-002', 'b1', now: t0);
      s.toggle(PoiCategory.gma, 'SP/BZ-001', 'b2', now: t0);
      // A fresh service on the same store (app restart) sees the same ticks.
      final again = _svc(store);
      expect(again.ticksFor(PoiCategory.sota, 'SP/BZ-001').ids, {'b1', 'o1'});
      expect(again.ticksFor(PoiCategory.sota, 'SP/BZ-001').started, t0);
      again.reset(PoiCategory.sota, 'SP/BZ-001');
      expect(again.ticksFor(PoiCategory.sota, 'SP/BZ-001').isEmpty, isTrue);
      expect(again.ticksFor(PoiCategory.sota, 'SP/BZ-002').ids, {'b1'});
      expect(again.ticksFor(PoiCategory.gma, 'SP/BZ-001').ids, {'b2'});
      // Unticking the last item removes the entry (no empty records pile up).
      again.toggle(PoiCategory.sota, 'SP/BZ-002', 'b1');
      expect((store.values[ProgramGuideService.ticksKey] as Map).containsKey('sota:SP/BZ-002'), isFalse);
    });

    test('service: the file is read once, also for concurrent callers; a failure is retried', () async {
      var reads = 0;
      var fail = true;
      final s = ProgramGuideService(
          store: MemoryGuideStore(),
          loadText: () async {
            reads++;
            if (fail) throw StateError('no asset');
            return _file.readAsStringSync();
          });
      await expectLater(s.load(), throwsStateError);
      fail = false;
      final a = s.load(), b = s.load();
      expect(identical(await a, await b), isTrue);
      await s.load();
      expect(reads, 2);
      expect(s.loads, 2);
    });

    test('progress counts the role (and ZLOTA type) only', () {
      final g = ProgramGuides.parse(_file.readAsStringSync()).of(PoiCategory.zlota)!;
      final t = GuideTicks.empty.toggled('b1', t0).toggled('c1', t0).toggled('hut1', t0).toggled('lake1', t0);
      final act = guideProgress(g, t, GuideRole.activator, type: 'hut');
      expect(act.done, 2); // b1 + hut1 (lake1 belongs to another type)
      expect(act.total, g.activatorItems(type: 'hut').length);
      expect(guideProgress(g, t, GuideRole.chaser).done, 1);
    });
  });

  group('rule corrections (research 2026-12-21)', () {
    test('ZLOTA per type', () {
      final island = ruleFor(PoiCategory.zlota, 'ZLI/AK-001')!;
      expect(island.minQsos, 1);
      expect(island.note, contains('intertidal'));
      expect(island.note, contains('moored'));
      expect(island.verified, isTrue);
      final volcano = ruleFor(PoiCategory.zlota, 'ZLV/AK-001')!;
      expect(volcano.zone, ZoneKind.unknown, reason: 'text only: no zone may be drawn');
      expect(volcano.note, contains('800 m'));
      expect(zonePlanFor(PoiCategory.zlota, 'ZLV/AK-001'), isNull);
      expect(pinUnavailableReason(PoiCategory.zlota, 'ZLV/AK-001'), 'No zone shape — the zone varies per reference');
      final light = ruleFor(PoiCategory.zlota, 'ZLB/AK-001')!;
      expect(light.note, contains('1–70 km'));
      expect(zonePlanFor(PoiCategory.zlota, 'ZLB/AK-001'), isNull);
      for (final p in ['ZLH/', 'ZLL/', 'ZLI/', 'ZLP/', 'ZLV/', 'ZLB/']) {
        final r = ruleFor(PoiCategory.zlota, '${p}XX-001')!;
        expect(r.verified, isTrue, reason: p);
        expect(r.rulesUrl, 'https://ontheair.nz/topics/45');
      }
      expect(ruleFor(PoiCategory.zlota, 'ZLH/HB-072')!.note, contains('camping'));
      expect(ruleFor(PoiCategory.zlota)!.verified, isFalse, reason: 'unknown type: no numbers');
    });

    test('BOTA: 1 km circle still drawn, zone size marked not official', () {
      final b = activationRules[PoiCategory.bota]!;
      expect(b.zoneMeters, 1000);
      expect(b.zoneVerified, isFalse);
      expect(b.verified, isTrue, reason: 'the QSO numbers are confirmed');
      expect(b.note, contains('not defined officially'));
      expect(b.rulesUrl, 'https://wwbota.net/awardsnew/');
      final plan = zonePlanFor(PoiCategory.bota, 'B/SP-0001')!;
      expect(plan.source, ZoneSource.circle);
      expect(plan.radiusM, 1000);
      for (final c in PoiCategory.references.where((c) => c != PoiCategory.bota)) {
        expect(activationRules[c]!.zoneVerified, isTrue, reason: c.id);
      }
    });

    test('notes and rules pages', () {
      String note(PoiCategory c) => activationRules[c]!.note;
      expect(note(PoiCategory.wlota), contains('No QSO minimum for ordinary activations'));
      expect(note(PoiCategory.wlota), contains('100 valid QSOs within 2 months'));
      expect(note(PoiCategory.wlota), contains('12 months'));
      expect(note(PoiCategory.iota), contains('200 multi-op'));
      expect(note(PoiCategory.iota), contains('own island'));
      expect(note(PoiCategory.iota), contains('printed QSL'));
      expect(note(PoiCategory.hema), contains('no satellites'));
      expect(note(PoiCategory.hema), contains('Unique'));
      expect(note(PoiCategory.hema), contains('Qualified'));
      expect(note(PoiCategory.sota), contains('typically within 25 m'));
      expect(note(PoiCategory.sota), contains('association'));
      expect(note(PoiCategory.wwff), contains('National rules may be stricter'));
      expect(note(PoiCategory.wwff), contains('vehicle'));
      expect(note(PoiCategory.arlhs), contains('2 stations exchanging calls'));
      expect(note(PoiCategory.arlhs), contains('QSL'));
      expect(activationRules[PoiCategory.gma]!.rulesUrl, startsWith('https://www.gma.rocks/'));
      expect(activationRules[PoiCategory.sbw]!.rulesUrl, 'http://www.dl2lto.de/sbw/sc/SBW_ausschreibung.htm');
      expect(PoiCategory.gia.label, contains('German Islands'));
    });
  });

  group('screens', () {
    final tmp = Directory.systemTemp.createTempSync('qth_guide_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

    setUpAll(() async {
      await GetStorage.init();
      await GetStorage().erase();
      ActivationService.instance.init();
    });
    setUp(() => GetStorage().remove(ProgramGuideService.ticksKey));

    final hit = PoiHit.ref(
        PoiCategory.sota, HamRef(ref: 'SP/BZ-005', name: 'Turbacz', lat: 49.54, lon: 20.11), 49.54, 20.11);

    Future<void> tall(WidgetTester t) async {
      t.view.physicalSize = const Size(1080, 6000);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
    }

    Future<void> openFromSummary(WidgetTester t) async {
      await t.ensureVisible(find.byKey(const ValueKey('ruleGuide')));
      await t.tap(find.byKey(const ValueKey('ruleGuide')));
      await t.pumpAndSettle();
    }

    testWidgets('phone sheet: tapping the rule summary opens the tickable guide', (t) async {
      await tall(t);
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: RefDetailSheet(
            hit: hit,
            dayMode: true,
            position: null,
            speedUnit: SpeedUnit.metric,
            coordFormat: CoordFormat.degDec,
            locatorType: LocatorType.maidenhead,
          ),
        ),
      ));
      expect(find.textContaining('Checklist ›'), findsOneWidget);
      await openFromSummary(t);
      expect(find.byType(ProgramGuideScreen), findsOneWidget);
      expect(find.text('SOTA guide · SP/BZ-005'), findsOneWidget);
      expect(find.byKey(const ValueKey('guideProgress')), findsOneWidget);

      // Tick an item: persisted for this reference.
      await t.tap(find.byKey(const ValueKey('guideItem_b1')));
      await t.pump();
      final ticks = ProgramGuideService.instance.ticksFor(PoiCategory.sota, 'SP/BZ-005');
      expect(ticks.ids, {'b1'});
      final g = ProgramGuideService.instance.guides!.of(PoiCategory.sota)!;
      expect(find.text('1/${g.activatorItems().length} done'), findsOneWidget);
      expect(t.widget<Checkbox>(find.byKey(const ValueKey('guideCheck_b1'))).value, isTrue);

      // Reset asks first; Cancel keeps, Reset clears.
      await t.tap(find.byKey(const ValueKey('guideReset')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('guideResetCancel')));
      await t.pumpAndSettle();
      expect(ProgramGuideService.instance.ticksFor(PoiCategory.sota, 'SP/BZ-005').ids, {'b1'});
      await t.tap(find.byKey(const ValueKey('guideReset')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('guideResetConfirm')));
      await t.pumpAndSettle();
      expect(ProgramGuideService.instance.ticksFor(PoiCategory.sota, 'SP/BZ-005').isEmpty, isTrue);
      expect(t.widget<Checkbox>(find.byKey(const ValueKey('guideCheck_b1'))).value, isFalse);
    });

    testWidgets('planner POI details: the same summary opens the guide', (t) async {
      await tall(t);
      await t.pumpWidget(MaterialApp(
        home: Scaffold(body: PlannerPoiDetails(hit: hit, dayMode: true, onAddWaypoint: () {})),
      ));
      await openFromSummary(t);
      expect(find.byType(ProgramGuideScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('guideCheck_b1')), findsOneWidget);
    });

    Future<void> pumpGuide(WidgetTester t,
        {String? ref = 'SP/BZ-005',
        PoiCategory c = PoiCategory.sota,
        bool day = true,
        ProgramGuideService? svc,
        DateTime? last}) async {
      await tall(t);
      await t.pumpWidget(MaterialApp(
        home: ProgramGuideScreen(
            category: c, ref: ref, dayMode: day, service: svc ?? _svc(), lastActivation: () => last),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('Activator / Chaser switch, unverified marker, source on long-press', (t) async {
      await pumpGuide(t);
      final g = ProgramGuides.parse(_file.readAsStringSync()).of(PoiCategory.sota)!;
      final before = g.section(GuideSection.before).first.text;
      final chaser = g.chaser.first.text;
      expect(find.text(before), findsOneWidget);
      expect(find.text(chaser), findsNothing);
      // SOTA proof p3 ("keep a GPS track…") is not required by the rules.
      expect(g.section(GuideSection.proof)[2].verified, isFalse);
      expect(find.byKey(const ValueKey('guideUnverified_p3')), findsOneWidget);
      expect(find.byKey(const ValueKey('guideUnverified_b1')), findsNothing);
      expect(find.text('BOTH LOG?'), findsNothing);
      expect(find.text('Both log?'), findsOneWidget);
      expect(find.text('Yes — activator and chaser each log'), findsOneWidget);

      await t.tap(find.byKey(const ValueKey('guideRole_chaser')));
      await t.pumpAndSettle();
      expect(find.text(chaser), findsOneWidget);
      expect(find.text(before), findsNothing);
      expect(find.text('0/${g.chaser.length} done'), findsOneWidget);

      await t.longPress(find.byKey(const ValueKey('guideItem_c1')));
      await t.pumpAndSettle();
      expect(find.descendant(of: find.byType(AlertDialog), matching: find.text(g.source(g.chaser.first.src)!.title)),
          findsOneWidget);
      expect(find.byKey(const ValueKey('guideSourceOpen')), findsOneWidget);
    });

    testWidgets('ZLOTA from a reference: only its asset type; from the list: all types', (t) async {
      await pumpGuide(t, c: PoiCategory.zlota, ref: 'ZLH/HB-072');
      expect(find.text('HUT — ZONE AND MINIMUM'), findsOneWidget);
      expect(find.text('ISLAND — ZONE AND MINIMUM'), findsNothing);
      await pumpGuide(t, c: PoiCategory.zlota, ref: null);
      for (final l in zlotaTypeLabels.values) {
        expect(find.text('${l.toUpperCase()} — ZONE AND MINIMUM'), findsOneWidget);
      }
    });

    testWidgets('reset offer once the reference is logged as activated since the first tick', (t) async {
      final store = MemoryGuideStore();
      final svc = _svc(store);
      svc.toggle(PoiCategory.sota, 'SP/BZ-005', 'b1', now: DateTime(2026, 12, 10));
      await pumpGuide(t, svc: svc, last: DateTime(2026, 12, 1));
      expect(find.byKey(const ValueKey('guideResetOffer')), findsNothing);
      await pumpGuide(t, svc: svc, last: DateTime(2026, 12, 12));
      expect(find.byKey(const ValueKey('guideResetOffer')), findsOneWidget);
      expect(svc.ticksFor(PoiCategory.sota, 'SP/BZ-005').ids, {'b1'}, reason: 'never cleared by itself');
    });

    testWidgets('Programs list: read-only guides (no ticks); tap shows the source', (t) async {
      await tall(t);
      final svc = _svc();
      await t.pumpWidget(MaterialApp(home: ProgramListScreen(dayMode: true, service: svc)));
      await t.pumpAndSettle();
      for (final c in PoiCategory.references) {
        expect(find.byKey(ValueKey('programGuide_${c.id}')), findsOneWidget, reason: c.id);
      }
      await t.tap(find.byKey(const ValueKey('programGuide_wwff')));
      await t.pumpAndSettle();
      expect(find.text('WWFF guide'), findsOneWidget);
      expect(find.byType(Checkbox), findsNothing);
      expect(find.byKey(const ValueKey('guideProgress')), findsNothing);
      expect(find.byKey(const ValueKey('guideDisclaimer')), findsOneWidget);
      expect(find.byKey(const ValueKey('guideRules')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('guideItem_b1')));
      await t.pumpAndSettle();
      expect(find.text('Source'), findsOneWidget);
      expect(svc.loads, 1);
    });

    testWidgets('night mode: every text, icon and checkbox colour is pure red or black', (t) async {
      final svc = _svc();
      svc.toggle(PoiCategory.sota, 'SP/BZ-005', 'b1');
      await pumpGuide(t, day: false, svc: svc, last: DateTime.now());
      void check() {
        for (final w in t.widgetList<Text>(find.byType(Text))) {
          final c = w.style?.color;
          if (c != null) expect(_pureRedOrBlack(c), isTrue, reason: '"${w.data}" $c');
        }
        for (final w in t.widgetList<RichText>(find.byType(RichText))) {
          final c = w.text.style?.color;
          if (c != null) expect(_pureRedOrBlack(c), isTrue, reason: '${w.text.toPlainText()} $c');
        }
        for (final w in t.widgetList<Icon>(find.byType(Icon))) {
          final c = w.color;
          if (c != null) expect(_pureRedOrBlack(c), isTrue, reason: '${w.icon} $c');
        }
        for (final w in t.widgetList<Checkbox>(find.byType(Checkbox))) {
          for (final s in [<WidgetState>{}, {WidgetState.selected}]) {
            expect(_pureRedOrBlack(w.fillColor!.resolve(s)!), isTrue);
          }
          expect(_pureRedOrBlack(w.checkColor!), isTrue);
          expect(_pureRedOrBlack(w.side!.color), isTrue);
        }
        for (final w in t.widgetList<Scaffold>(find.byType(Scaffold))) {
          expect(_pureRedOrBlack(w.backgroundColor!), isTrue);
        }
      }

      check();
      await t.tap(find.byKey(const ValueKey('guideRole_chaser')));
      await t.pumpAndSettle();
      check();
      await t.longPress(find.byKey(const ValueKey('guideItem_c1')));
      await t.pumpAndSettle();
      check();
      expect(_pureRedOrBlack(t.widget<AlertDialog>(find.byType(AlertDialog)).backgroundColor!), isTrue);
    });

    testWidgets('Settings: Programs tile opens the programs list', (t) async {
      await tall(t);
      PoiService.instance.init();
      await t.pumpWidget(const MaterialApp(home: SettingsScreen(dayMode: false)));
      await t.pump();
      final tile = find.byKey(const ValueKey('settingsProgramGuides'));
      await t.ensureVisible(tile);
      await t.tap(tile);
      await t.pumpAndSettle();
      expect(find.byType(ProgramListScreen), findsOneWidget);
    });

    testWidgets('BOTA sheet: zone labelled not official', (t) async {
      await tall(t);
      final bota = PoiHit.ref(
          PoiCategory.bota, HamRef(ref: 'B/SP-0001', name: 'Bunker', lat: 52, lon: 18), 52, 18);
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: RefDetailSheet(
              hit: bota,
              dayMode: true,
              position: null,
              speedUnit: SpeedUnit.metric,
              coordFormat: CoordFormat.degDec,
              locatorType: LocatorType.maidenhead),
        ),
      ));
      expect(find.text('Within 1000 m of the object (size not official)'), findsOneWidget);
      expect(find.text('1 km?'), findsOneWidget);
    });
  });
}
