import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/screens/settings_screen.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/anchor_service.dart';
import 'package:qth_dashboard/services/bandplan_service.dart';
import 'package:qth_dashboard/services/poi_service.dart';
import 'package:qth_dashboard/services/program_guide_service.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/theme/material_theme.dart';
import 'package:qth_dashboard/theme/palette.dart';
import 'package:qth_dashboard/utils/formatting.dart';
import 'package:qth_dashboard/widgets/anchor_alarm_overlay.dart';
import 'package:qth_dashboard/widgets/anchor_card.dart';
import 'package:qth_dashboard/widgets/bandplan_screen.dart';
import 'package:qth_dashboard/widgets/program_guide_screen.dart';
import 'package:qth_dashboard/widgets/ref_detail_sheet.dart';

import 'night_pixel_support.dart';

// Night mode, pixel level (CONSTITUTION §4): the real screens rendered with the
// app's night theme, every pixel read back — pure red (G = B = 0) and no large
// kN0-level areas. The dashboard, the map and the waypoints menu have their own
// pixel checks next to their harnesses (dashboard_glance_test, map_screen_test,
// waypoints_screen_test).

const _size = Size(360, 760);

Map<String, Object> _anchorSnap({int level = 0, int drag = 0, int battLvl = 0, int batt = 80, double dist = 10}) => {
      'active': true,
      'level': level,
      'distanceM': dist,
      'bearingDeg': 90.0,
      'gpsLossSeconds': 0,
      'muted': false,
      'hasFix': true,
      'positionAgeS': 0,
      'positionStale': false,
      'soundOk': true,
      'watchFailed': false,
      'batteryPct': batt,
      'charging': false,
      'dragLevel': drag,
      'gpsLevel': 0,
      'battLevel': battLvl,
      'mutedDrag': false,
      'mutedGps': false,
      'mutedBatt': false,
      'posLevel': 0,
      'mutedPos': false,
      'posAccuracyM': 0.0,
      'testing': false,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final tmp = Directory.systemTemp.createTempSync('qth_night_pixels_test');
  messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
  messenger.setMockMethodCallHandler(const MethodChannel('qth_helper/anchor_alarm'), (_) async => null);

  const night = Palette(false);

  setUpAll(() async {
    await loadNightTestFonts();
    await GetStorage.init();
    await GetStorage().erase();
    ActivationService.instance.init();
    PoiService.instance.init();
  });

  Future<void> pumpNight(WidgetTester t, Widget home, {Size size = _size}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(debugShowCheckedModeBanner: false, theme: paletteTheme(night), home: home));
  }

  group('Material defaults on the night theme', () {
    // Widgets WITHOUT explicit colours: whatever Material picks must resolve to
    // the red ramp (no grey ripples, white hints, purple selections) and no
    // default may light a large area at kN0.
    final text = TextEditingController(text: 'Selected text in a field');
    Widget gallery() => Scaffold(
          appBar: AppBar(title: const Text('Gallery'), actions: [
            IconButton(icon: const Icon(Icons.more_vert), tooltip: 'More', onPressed: () {}),
          ]),
          body: ListView(padding: const EdgeInsets.all(8), children: [
            ListTile(
                leading: const Icon(Icons.map_outlined),
                title: const Text('List tile'),
                subtitle: const Text('Subtitle'),
                trailing: Switch(value: true, onChanged: (_) {})),
            SwitchListTile(value: false, onChanged: (_) {}, title: const Text('Switch off')),
            CheckboxListTile(value: true, onChanged: (_) {}, title: const Text('Checked')),
            CheckboxListTile(value: false, onChanged: (_) {}, title: const Text('Unchecked')),
            Slider(value: 0.4, divisions: 5, onChanged: (_) {}),
            Wrap(spacing: 6, children: [
              const Chip(label: Text('Chip')),
              FilterChip(label: const Text('Filter'), selected: true, onSelected: (_) {}),
              ChoiceChip(label: const Text('Choice'), selected: true, onSelected: (_) {}),
              const Chip(label: Text('Disabled')),
            ]),
            Wrap(spacing: 6, runSpacing: 6, children: [
              FilledButton(onPressed: () {}, child: const Text('Filled')),
              FilledButton.icon(onPressed: () {}, icon: const Icon(Icons.navigation_outlined), label: const Text('Go')),
              FilledButton.tonal(onPressed: () {}, child: const Text('Tonal')),
              const FilledButton(onPressed: null, child: Text('Disabled')),
              ElevatedButton(onPressed: () {}, child: const Text('Elevated')),
              OutlinedButton(onPressed: () {}, child: const Text('Outlined')),
              TextButton(onPressed: () {}, child: const Text('Text')),
            ]),
            TextField(
                key: const ValueKey('field'),
                controller: text,
                decoration: const InputDecoration(labelText: 'Label', helperText: 'Helper')),
            const TextField(decoration: InputDecoration(hintText: 'Hint only', filled: true)),
            const TextField(enabled: false, decoration: InputDecoration(labelText: 'Disabled field')),
            const SizedBox(height: 8),
            const LinearProgressIndicator(value: 0.5),
            const SizedBox(height: 8),
            const Center(child: CircularProgressIndicator(value: 0.6)),
            const Divider(),
            // DropdownButton hard-codes a grey underline (#BDBDBD) and a white70
            // arrow that no theme reaches: the app always sets both (as here;
            // enforced by the static scan in palette_scan_test).
            DropdownButton<int>(
                value: 1,
                underline: Container(height: 1, color: night.border),
                iconEnabledColor: night.textSecondary,
                iconDisabledColor: night.textFaint,
                items: const [DropdownMenuItem(value: 1, child: Text('One')), DropdownMenuItem(value: 2, child: Text('Two'))],
                onChanged: (_) {}),
            const ExpansionTile(title: Text('Expansion'), children: [Text('Inside')]),
            const Tooltip(message: 'A tooltip', child: Text('Tooltip target', key: ValueKey('tipTarget'))),
          ]),
        );

    testWidgets('controls, buttons, fields, progress, chips', (t) async {
      await pumpNight(t, gallery(), size: const Size(360, 1100));
      await t.pump();
      await expectNightSafe(t, 'gallery');
      // Focus + selection: cursor, selection highlight, focused border.
      await t.tap(find.byKey(const ValueKey('field')));
      text.selection = const TextSelection(baseOffset: 0, extentOffset: 13);
      await t.pump(const Duration(milliseconds: 100));
      await expectNightSafe(t, 'gallery: focused field with a selection');
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pump();
      // Pressed state (ripple / highlight) mid-animation.
      final g = await t.startGesture(t.getCenter(find.text('List tile')));
      await t.pump(const Duration(milliseconds: 150));
      await expectNightSafe(t, 'gallery: ripple');
      await g.up();
      await t.pumpAndSettle();
      // Tooltip.
      await t.longPress(find.byKey(const ValueKey('tipTarget')));
      await t.pump(const Duration(milliseconds: 300));
      expect(find.text('A tooltip'), findsOneWidget);
      await expectNightSafe(t, 'gallery: tooltip');
      await t.pumpAndSettle(const Duration(seconds: 3));
    });

    testWidgets('dialog, snackbar, bottom sheet, popup and dropdown menus', (t) async {
      late BuildContext ctx;
      await pumpNight(
          t,
          Scaffold(
            appBar: AppBar(title: const Text('Overlays'), actions: [
              PopupMenuButton<int>(
                key: const ValueKey('popup'),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 1, child: Text('First')),
                  PopupMenuItem(value: 2, child: Text('Second')),
                  CheckedPopupMenuItem(value: 3, checked: true, child: Text('Checked')),
                ],
              ),
            ]),
            body: Builder(builder: (c) {
              ctx = c;
              return const Center(child: Text('Body'));
            }),
          ));
      await t.pump();

      showDialog<void>(
          context: ctx,
          builder: (d) => AlertDialog(
                title: const Text('Delete everything?'),
                content: const Text('This cannot be undone.'),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
                  FilledButton(onPressed: () => Navigator.pop(d), child: const Text('Delete')),
                ],
              ));
      await t.pumpAndSettle();
      await expectNightSafe(t, 'dialog');
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();

      ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
        content: const Text('A default snackbar with an action'),
        action: SnackBarAction(label: 'UNDO', onPressed: () {}),
        showCloseIcon: true,
      ));
      await t.pumpAndSettle();
      await expectNightSafe(t, 'snackbar (theme defaults)');
      ScaffoldMessenger.of(ctx).clearSnackBars();
      await t.pumpAndSettle();

      showModalBottomSheet<void>(
          context: ctx,
          builder: (_) => const SizedBox(height: 200, child: Center(child: Text('Bottom sheet'))));
      await t.pumpAndSettle();
      await expectNightSafe(t, 'bottom sheet');
      Navigator.pop(ctx);
      await t.pumpAndSettle();

      await t.tap(find.byKey(const ValueKey('popup')));
      await t.pumpAndSettle();
      await expectNightSafe(t, 'popup menu');
      await t.tapAt(const Offset(10, 700));
      await t.pumpAndSettle();
    });
  });

  group('screens', () {
    testWidgets('bandplan: quick list with EMCOM tags, 20m detail, lookup with [[x]]', (t) async {
      final svc = BandplanService(store: MemoryGuideStore(), loadText: (p) async => File(p).readAsStringSync());
      await pumpNight(t, BandplanScreen(dayMode: false, service: svc, lat: 50.06, lon: 19.94));
      await t.pumpAndSettle();
      final emcom = find.byKey(const ValueKey('bandQuickEmcom_20m_0'));
      expect(emcom, findsOneWidget);
      // EMCOM at night: kN0 text + kN0 outline on the dim card fill.
      final box = t.widget<Container>(find.descendant(of: emcom, matching: find.byType(Container)).first);
      final deco = box.decoration! as BoxDecoration;
      expect(deco.color, night.emergencyTagFill);
      expect(deco.color, isNot(kN0), reason: 'no solid full-brightness tag at night');
      expect((deco.border! as Border).top.color, kN0);
      await expectNightSafe(t, 'bandplan quick list');

      final list =
          find.descendant(of: find.byKey(const ValueKey('bandplanList')), matching: find.byType(Scrollable)).first;
      await t.scrollUntilVisible(find.byKey(const ValueKey('bandRow_20m')), 150, scrollable: list);
      await t.pumpAndSettle();
      await t.tapAt(t.getTopLeft(find.byKey(const ValueKey('bandRow_20m'))) + const Offset(20, 20));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('bandDetail_20m')), findsOneWidget);
      await t.drag(list, const Offset(0, -400)); // the detail (bar, segments, EMCOM centre) fills the screen
      await t.pumpAndSettle();
      expect(find.byWidgetPredicate((w) => '${w.key}'.contains('bandEmcom_20m_')), findsWidgets);
      await expectNightSafe(t, 'bandplan 20m detail');

      await t.scrollUntilVisible(find.byKey(const ValueKey('bandplanLookup')), -200, scrollable: list);
      await t.enterText(find.byKey(const ValueKey('bandplanLookup')), '14.300');
      await t.pump(const Duration(milliseconds: 100));
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pumpAndSettle();
      // `[[14300]]` in the segment text: kN0 on the dim fill, not black on kN0.
      final spans = <TextSpan>[
        for (final r in t.widgetList<RichText>(find.byType(RichText)))
          ...() {
            final out = <TextSpan>[];
            r.text.visitChildren((s) {
              if (s is TextSpan && s.style?.backgroundColor != null) out.add(s);
              return true;
            });
            return out;
          }(),
      ];
      expect(spans, isNotEmpty, reason: 'the [[x]] emergency marker is on screen');
      for (final s in spans) {
        expect(s.style!.backgroundColor, night.emergencyTagFill);
        expect(s.style!.color, kN0);
      }
      await expectNightSafe(t, 'bandplan lookup 14.300');
    });

    testWidgets('POI detail sheet and the program guide', (t) async {
      final hit = PoiHit.ref(
          PoiCategory.sota, HamRef(ref: 'SP/BZ-005', name: 'Turbacz', lat: 49.54, lon: 20.11), 49.54, 20.11);
      await pumpNight(
          t,
          Scaffold(
            body: RefDetailSheet(
              hit: hit,
              dayMode: false,
              position: null,
              speedUnit: SpeedUnit.metric,
              coordFormat: CoordFormat.degDec,
              locatorType: LocatorType.maidenhead,
            ),
          ));
      await t.pumpAndSettle();
      await expectNightSafe(t, 'ref detail sheet');

      final guides = ProgramGuideService(
          store: MemoryGuideStore(), loadText: () async => File('assets/guides/program_guides.json').readAsStringSync());
      await pumpNight(
          t,
          ProgramGuideScreen(
              category: PoiCategory.sota, ref: 'SP/BZ-005', dayMode: false, service: guides, lastActivation: () => null));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('guideItem_b1')));
      await t.pumpAndSettle();
      await expectNightSafe(t, 'program guide (one item ticked)');
    });

    testWidgets('settings', (t) async {
      await pumpNight(t, const SettingsScreen(dayMode: false));
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      await expectNightSafe(t, 'settings (top)');
      await t.drag(find.byType(Scrollable).first, const Offset(0, -1500));
      await t.pump(const Duration(milliseconds: 100));
      await expectNightSafe(t, 'settings (scrolled)');
    });
  });

  group('anchor', () {
    final svc = AnchorService.instance;
    setUp(svc.debugReset);
    tearDown(svc.debugReset);

    testWidgets('card and warning banner', (t) async {
      svc.debugSetActive();
      svc.applySnapshot(_anchorSnap(level: 1, battLvl: 1, batt: 18, dist: 30));
      final mute = AnimationController(vsync: const TestVSync(), duration: const Duration(seconds: 3));
      addTearDown(mute.dispose);
      await pumpNight(
          t,
          Scaffold(
            body: const Column(children: [
              SizedBox(height: 40),
              AnchorCard(dayMode: false, portrait: true, heading: 0),
            ]),
            bottomNavigationBar: AnchorWarningBanner(dayMode: false, muteController: mute),
          ));
      await t.pump();
      expect(find.text('ANCHOR WARNING'), findsOneWidget);
      await expectNightSafe(t, 'anchor card + warning banner');
    });

    // ALARM: obvious but never a full-screen kN0 fill — black ↔ kN4 with kN0
    // text. A ringing alarm may light more than a normal screen (big kN0 title
    // and icon), but must stay far from a lit screen.
    for (final phase in [0.0, 1.0]) {
      testWidgets('alarm overlay, strobe phase $phase', (t) async {
        svc.debugSetActive();
        svc.applySnapshot(_anchorSnap(level: 2, drag: 2, dist: 63));
        final mute = AnimationController(vsync: const TestVSync(), duration: const Duration(seconds: 3));
        addTearDown(mute.dispose);
        await pumpNight(
            t,
            Stack(children: [
              const Scaffold(body: Center(child: Text('Dashboard'))),
              AnchorAlarmOverlay(dayMode: false, strobe: AlwaysStoppedAnimation(phase), muteController: mute),
            ]));
        await t.pump();
        final bg = t.widget<Container>(find.byKey(const ValueKey('anchorAlarmOverlay'))).color;
        expect(bg, isNot(kN0), reason: 'no full-screen kN0 fill');
        expect(t.widget<Text>(find.text('ANCHOR ALARM')).style!.color, kN0, reason: 'alarm text stays brightest');
        final s = await expectNightSafe(t, 'anchor alarm phase $phase', maxBright: 0.10);
        expect(s.meanRed, lessThan(0.35), reason: 'the whole screen must not glow: $s');
      });
    }
  });
}
