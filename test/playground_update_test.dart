// S13: Settings → Playgrounds "Update" (catalogue check + install through the
// POI-pack pipeline, no real network), the shared "Private playgrounds"
// switch, and their night-mode colours.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/download_http.dart';
import 'package:qth_dashboard/services/map_download_service.dart';
import 'package:qth_dashboard/services/poi_pack_updater.dart';
import 'package:qth_dashboard/services/reference_service.dart';
import 'package:qth_dashboard/widgets/activation_filter_chip.dart';
import 'package:qth_dashboard/widgets/playground_data_tile.dart';

const _catalogUrl = 'https://example.test/maps/catalog.json';

class _Http implements DownloadHttp {
  final files = <String, Uint8List>{};
  final requested = <String>[];
  Object? throwOnGet;
  @override
  Future<DownloadResponse> get(Uri url, {int rangeStart = 0}) async {
    requested.add(url.toString());
    if (throwOnGet != null) throw throwOnGet!;
    final d = files[url.toString()];
    if (d == null) return DownloadResponse(statusCode: 404, body: const Stream.empty());
    return DownloadResponse(statusCode: 200, contentLength: d.length, body: Stream.value(d));
  }

  @override
  void close() {}
}

class _Registry implements PoiPackRegistry {
  final packs = <InstalledPoiPack>[];
  ({String packId, PoiDataStamp stamp})? bundled =
      (packId: 'playground-europe', stamp: (date: DateTime.utc(2026, 12, 20), version: 2026122012));

  @override
  List<InstalledPoiPack> installedPacks(PoiCategory c) => [for (final p in packs) if (p.categoryId == c.id) p];
  @override
  ({String packId, PoiDataStamp stamp})? bundledPack(PoiCategory c) => c == PoiCategory.playground ? bundled : null;
  @override
  Future<void> removePack(PoiCategory c, String packId) async {
    packs.removeWhere((p) => p.id == packId);
    revision.value++;
  }

  @override
  final ValueNotifier<int> revision = ValueNotifier(0);
}

final _data = Uint8List.fromList('#qthrefs\t1\tplayground\t2027-03-01\t1\nn1\t\t1\t1\n'.codeUnits);
final _sha = crypto.sha256.convert(_data).toString();

MapCatalogPoiPack _pack(String id, {String updated = '2026-12-20', int version = 2026122012, String cat = 'playground'}) =>
    MapCatalogPoiPack(
      id: id,
      category: cat,
      name: 'Playgrounds — $id',
      bounds: const MapBounds(-10, 35, 40, 71),
      format: 'tsv',
      count: 1234,
      version: version,
      attribution: '© OpenStreetMap contributors',
      updated: updated,
      bytes: _data.length,
      sha256: _sha,
      parts: [MapCatalogPart(url: 'https://example.test/maps/$id.tsv', bytes: _data.length, sha256: _sha)],
    );

InstalledPoiPack _inst(String id, DateTime d, int v) =>
    InstalledPoiPack(id: id, categoryId: 'playground', date: d, count: 10, bytes: 100, version: v);

void _expectPureRed(Color c, String what) =>
    expect(((c.g * 255).round(), (c.b * 255).round()), (0, 0), reason: '$what must be pure red');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('qth_playground_update');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
    await GetStorage.init();
  });
  tearDownAll(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  late _Http http;
  late _Registry reg;
  late List<String> installed;

  MapDownloadService dl() => MapDownloadService(
        httpFactory: () => http,
        workDir: () async => Directory('${dir.path}/w')..createSync(recursive: true),
        freeBytes: (_) async => null,
        poiInstaller: (c, id, path, {sha256 = ''}) async {
          installed.add(id);
          final p = _inst(id, DateTime.utc(2027, 3, 1), 2027030112);
          reg.packs
            ..removeWhere((x) => x.id == id)
            ..add(p);
          reg.revision.value++;
          return p;
        },
      );

  Future<void> serveCatalog(MapCatalog c) async {
    http.files[_catalogUrl] = Uint8List.fromList(utf8.encode(c.encode()));
  }

  setUp(() async {
    await GetStorage().erase();
    await GetStorage().write(MapDownloadService.customCatalogKey, _catalogUrl);
    http = _Http();
    reg = _Registry();
    installed = [];
  });

  group('planPackUpdates / poiDataSummary (pure)', () {
    test('only the bundled pack and installed packs are considered; other regions are not offered', () {
      reg.packs.add(_inst('playground-oceania', DateTime.utc(2026, 12, 20), 2026122012));
      final cat = MapCatalog(poiPacks: [
        _pack('playground-europe', updated: '2027-03-01', version: 2027030112),
        _pack('playground-oceania'), // same version → up to date
        _pack('playground-north-america', updated: '2027-03-01', version: 2027030112), // not installed
        _pack('other-europe', cat: 'other', updated: '2027-03-01', version: 2027030112),
      ]);
      final plan = planPackUpdates(cat, PoiCategory.playground, reg);
      expect(plan.listed, 2);
      expect([for (final e in plan.updates) e.id], ['playground-europe']);
      expect(plan.bytes, _data.length);
      expect(plan.upToDate, isFalse);
    });

    test('nothing newer → up to date; empty catalogue → nothing listed', () {
      expect(planPackUpdates(MapCatalog(poiPacks: [_pack('playground-europe')]), PoiCategory.playground, reg).upToDate,
          isTrue);
      final none = planPackUpdates(const MapCatalog(), PoiCategory.playground, reg);
      expect((none.listed, none.upToDate), (0, true));
    });

    test('data summary: built-in date, a newer installed Europe copy, extra packs', () {
      var s = poiDataSummary(PoiCategory.playground, reg);
      expect((s.date, s.updated, s.extraPacks), (DateTime.utc(2026, 12, 20), false, 0));
      reg.packs
        ..add(_inst('playground-europe', DateTime.utc(2027, 3, 1), 2027030112))
        ..add(_inst('playground-oceania', DateTime.utc(2027, 1, 1), 2027010112));
      s = poiDataSummary(PoiCategory.playground, reg);
      expect((s.date, s.updated, s.extraPacks), (DateTime.utc(2027, 3, 1), true, 1));
      // An older installed Europe copy does not count as the data in use.
      reg.packs[0] = _inst('playground-europe', DateTime.utc(2026, 1, 1), 2026010112);
      s = poiDataSummary(PoiCategory.playground, reg);
      expect((s.date, s.updated), (DateTime.utc(2026, 12, 20), false));
      // No bundled data: the newest installed pack's date.
      reg.bundled = null;
      s = poiDataSummary(PoiCategory.playground, reg);
      expect((s.date, s.extraPacks), (DateTime.utc(2027, 1, 1), 2));
      reg.packs.clear();
      expect(poiDataSummary(PoiCategory.playground, reg).date, isNull);
    });
  });

  group('bundled world (S14)', () {
    setUp(() => reg.bundled = (packId: 'playground-world', stamp: (date: DateTime.utc(2026, 12, 20), version: 2026122012)));

    test('Update checks playground-world; regional entries are covered, never offered or updated', () {
      reg.packs.add(_inst('playground-europe', DateTime.utc(2026, 12, 1), 2026120112)); // left by an older app
      final cat = MapCatalog(poiPacks: [
        _pack('playground-world', updated: '2027-03-01', version: 2027030112),
        _pack('playground-europe', updated: '2027-03-01', version: 2027030112),
        _pack('playground-north-america', updated: '2027-03-01', version: 2027030112),
      ]);
      final plan = planPackUpdates(cat, PoiCategory.playground, reg);
      expect(plan.listed, 1);
      expect([for (final e in plan.updates) e.id], ['playground-world']);
      expect(poiPackStateFor(cat.poiPacks[0], reg), PoiPackState.updateAvailable);
      for (final e in cat.poiPacks.skip(1)) {
        expect(poiPackCoveredByWorld(e, reg), isTrue, reason: e.id);
        expect(poiPackStateFor(e, reg), PoiPackState.builtIn, reason: e.id);
      }
      expect(poiPackCoveredByWorld(cat.poiPacks[0], reg), isFalse);
      // Same version as the built-in world → nothing to do.
      expect(planPackUpdates(MapCatalog(poiPacks: [_pack('playground-world')]), PoiCategory.playground, reg).upToDate,
          isTrue);
    });

    test('data summary: regional packs a world table covers are not "extra"', () {
      reg.packs.add(_inst('playground-europe', DateTime.utc(2027, 1, 1), 2027010112));
      var s = poiDataSummary(PoiCategory.playground, reg);
      expect((s.date, s.updated, s.extraPacks), (DateTime.utc(2026, 12, 20), false, 0));
      reg.packs.add(_inst('playground-world', DateTime.utc(2027, 3, 1), 2027030112));
      s = poiDataSummary(PoiCategory.playground, reg);
      expect((s.date, s.updated, s.extraPacks), (DateTime.utc(2027, 3, 1), true, 0));
    });

    test('without a world table regional entries are not covered', () {
      reg.bundled = (packId: 'playground-europe', stamp: (date: DateTime.utc(2026, 12, 20), version: 2026122012));
      expect(poiPackCoveredByWorld(_pack('playground-north-america'), reg), isFalse);
      reg.packs.add(_inst('playground-world', DateTime.utc(2027, 3, 1), 2027030112));
      expect(poiPackCoveredByWorld(_pack('playground-north-america'), reg), isTrue);
    });
  });

  group('PoiPackUpdater', () {
    test('check fetches the configured catalogue; install goes through the POI-pack pipeline', () async {
      await serveCatalog(MapCatalog(poiPacks: [_pack('playground-europe', updated: '2027-03-01', version: 2027030112)]));
      http.files['https://example.test/maps/playground-europe.tsv'] = _data;
      final u = PoiPackUpdater(downloads: dl(), packs: reg);
      final plan = await u.check(PoiCategory.playground);
      expect(http.requested, [_catalogUrl]);
      expect(plan.updates.single.id, 'playground-europe');
      final done = await u.install(plan);
      expect(done.single.id, 'playground-europe');
      expect(installed, ['playground-europe']);
      expect(poiDataSummary(PoiCategory.playground, reg).date, DateTime.utc(2027, 3, 1));
      // A second check now finds nothing newer.
      expect((await u.check(PoiCategory.playground)).upToDate, isTrue);
    });

    test('offline → MapDownloadException with a user-facing message, nothing installed', () async {
      http.throwOnGet = const SocketException('Failed host lookup');
      final u = PoiPackUpdater(downloads: dl(), packs: reg);
      await expectLater(u.check(PoiCategory.playground), throwsA(isA<MapDownloadException>()));
      expect(installed, isEmpty);
    });

    test('no catalogue published (404) → MapDownloadException', () async {
      final u = PoiPackUpdater(downloads: dl(), packs: reg);
      await expectLater(
          u.check(PoiCategory.playground),
          throwsA(isA<MapDownloadException>().having((e) => e.message, 'message', contains('404'))));
    });
  });

  group('PlaygroundDataTile', () {
    late MapDownloadService svc;

    Future<void> pump(WidgetTester tester, {bool dayMode = true, VoidCallback? onOpen}) async {
      svc = dl();
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: PlaygroundDataTile(
                  dayMode: dayMode, onOpenPoiPacks: onOpen ?? () {}, downloads: svc, packs: reg, count: () => 560030))));
      await tester.pump();
    }

    /// Taps Update and lets the real-async pipeline (catalogue fetch, file
    /// I/O, hashing isolate) run until the tile is idle again.
    Future<void> tapUpdate(WidgetTester tester) async {
      await tester.tap(find.byKey(const ValueKey('playgroundUpdate')));
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      do {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      } while (DateTime.now().isBefore(deadline) &&
          tester.widget<IconButton>(find.byKey(const ValueKey('playgroundUpdate'))).onPressed == null);
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('subtitle shows the data in use; no network until a tap', (tester) async {
      reg.packs.add(_inst('playground-oceania', DateTime.utc(2027, 1, 1), 2027010112));
      await pump(tester);
      expect(find.text('560,030 places · built in 2026-12-20 · + 1 pack'), findsOneWidget);
      expect(http.requested, isEmpty);
    });

    testWidgets('up to date → "up to date (data …)", nothing downloaded', (tester) async {
      await serveCatalog(MapCatalog(poiPacks: [_pack('playground-europe')]));
      await pump(tester);
      await tapUpdate(tester);
      expect(find.text('Playgrounds: up to date (data 2026-12-20).'), findsOneWidget);
      expect(http.requested, [_catalogUrl]);
      expect(installed, isEmpty);
    });

    testWidgets('newer Europe in the catalogue → downloaded, installed, subtitle shows the new date', (tester) async {
      await serveCatalog(MapCatalog(poiPacks: [_pack('playground-europe', updated: '2027-03-01', version: 2027030112)]));
      http.files['https://example.test/maps/playground-europe.tsv'] = _data;
      await pump(tester);
      await tapUpdate(tester);
      expect(installed, ['playground-europe']);
      expect(find.text('Playgrounds updated (data 2027-03-01).'), findsOneWidget);
      expect(find.textContaining('updated 2027-03-01'), findsOneWidget);
    });

    testWidgets('offline → a message, the tile stays usable', (tester) async {
      http.throwOnGet = const SocketException('Failed host lookup');
      await pump(tester);
      await tapUpdate(tester);
      expect(find.textContaining('Playgrounds: '), findsOneWidget);
      expect(tester.widget<IconButton>(find.byKey(const ValueKey('playgroundUpdate'))).onPressed, isNotNull);
      expect(installed, isEmpty);
    });

    testWidgets('"other regions" opens Offline maps → POI packs', (tester) async {
      var opened = 0;
      await pump(tester, onOpen: () => opened++);
      await tester.tap(find.byKey(const ValueKey('playgroundOtherRegions')));
      expect(opened, 1);
    });

    testWidgets('night mode: pure red', (tester) async {
      await pump(tester, dayMode: false);
      final tile = find.byKey(const ValueKey('playgroundDataTile'));
      for (final t in tester.widgetList<Text>(find.descendant(of: tile, matching: find.byType(Text)))) {
        _expectPureRed(t.style!.color!, '"${t.data}"');
      }
      for (final i in tester.widgetList<Icon>(find.descendant(of: tile, matching: find.byType(Icon)))) {
        _expectPureRed(i.color!, 'icon ${i.icon}');
      }
      final dot = tester.widget<Container>(find.descendant(of: tile, matching: find.byType(Container)).first);
      _expectPureRed((dot.decoration as BoxDecoration).color!, 'category dot');
    });
  });

  group('RestrictedPlaygroundsSwitchTile', () {
    final act = ActivationService.instance;
    setUp(() async {
      act.init();
      await act.setShowRestricted(false);
    });

    testWidgets('toggles the shared, persisted showRestricted setting', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: RestrictedPlaygroundsSwitchTile(dayMode: true))));
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);
      await tester.tap(find.byType(SwitchListTile));
      await tester.pump();
      expect(act.showRestricted, isTrue);
      expect(GetStorage().read<bool>(ActivationService.showRestrictedKey), isTrue);
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isTrue);
      // Changed elsewhere (map chip) → the switch follows.
      await act.setShowRestricted(false);
      await tester.pump();
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);
    });

    testWidgets('night mode: text, icon and switch colours are pure red', (tester) async {
      for (final on in [false, true]) {
        await act.setShowRestricted(on);
        await tester.pumpWidget(
            const MaterialApp(home: Scaffold(body: RestrictedPlaygroundsSwitchTile(dayMode: false))));
        for (final t in tester.widgetList<Text>(find.byType(Text))) {
          _expectPureRed(t.style!.color!, '"${t.data}"');
        }
        for (final i in tester.widgetList<Icon>(find.byType(Icon))) {
          _expectPureRed(i.color!, 'icon');
        }
        final sw = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
        for (final states in [<WidgetState>{}, {WidgetState.selected}]) {
          _expectPureRed(sw.thumbColor!.resolve(states)!, 'thumb $states');
          _expectPureRed(sw.trackColor!.resolve(states)!, 'track $states');
        }
        _expectPureRed(sw.trackOutlineColor!.resolve({})!, 'track outline');
      }
    });
  });
}
