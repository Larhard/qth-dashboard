import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/tile_cache/tile_cache_io.dart';
import 'package:qth_dashboard/map/tile_cache/tile_cache_settings_tile.dart';

void main() {
  test('labels and summary', () {
    expect(tileSourceLabel('tile.openstreetmap.org'), 'OpenStreetMap');
    expect(tileSourceLabel('tile.opentopomap.org'), 'OpenTopoMap');
    expect(tileSourceLabel('mapy.geoportal.gov.pl'), 'Aerial photo (GUGiK)');
    expect(tileCacheSummary(const TileCacheStats(0, 0, {})), startsWith('Off'));
    expect(tileCacheSummary(const TileCacheStats(100000000, 2500000, {})), startsWith('2.5 MB of 100 MB used'));
  });

  testWidgets('dialog: usage per source, clear with confirmation, cap change trims, Off', (tester) async {
    final dir = Directory.systemTemp.createTempSync('tilecachesettings');
    final c = TileCache.forPaths(dbPath: '${dir.path}/c.sqlite');
    await tester.runAsync(() async {
      c.acquire();
      for (var i = 0; i < 3; i++) {
        c.put((source: 'tile.openstreetmap.org', z: 10, x: i, y: 0), staleAtMs: 1, bytes: Uint8List(1000000));
      }
      c.put((source: 'mapy.geoportal.gov.pl', z: 10, x: 0, y: 0), staleAtMs: 1, bytes: Uint8List(500000));
      await c.stats();
      c.release();
    });
    // The worker answers on real ports; alternate real waits and pumps so
    // each hop (spawn, reply, …) of the call chain runs.
    Future<void> settle() async {
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(MaterialApp(home: Scaffold(body: OnlineTileCacheTile(dayMode: false, cache: c))));
    await settle();
    expect(find.textContaining('3.5 MB of 100 MB used'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('settingsTileCache')));
    await settle();
    expect(find.text('OpenStreetMap: 3.0 MB · 3 tiles'), findsOneWidget);
    expect(find.text('Aerial photo (GUGiK): 0.5 MB · 1 tiles'), findsOneWidget);
    expect(find.text('100 MB (default)'), findsOneWidget);

    // Clear asks first; Cancel keeps everything.
    await tester.tap(find.byKey(const ValueKey('tileCacheClear')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await settle();
    expect(find.text('Used: 3.5 MB'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('tileCacheClear')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear'));
    await settle();
    expect(find.text('Used: 0 MB'), findsOneWidget);

    // A cap change takes effect at once (and is stored).
    await tester.tap(find.byKey(const ValueKey('tileCacheCap250')));
    await settle();
    final s = await tester.runAsync(c.stats);
    expect(s!.capBytes, 250000000);

    // Off with an empty cache needs no confirmation.
    await tester.tap(find.byKey(const ValueKey('tileCacheCap0')));
    await settle();
    expect((await tester.runAsync(c.stats))!.capBytes, 0);

    await tester.tap(find.text('Close'));
    await settle();
    expect(find.textContaining('Off'), findsOneWidget);
    expect(c.refs, 0, reason: 'cache released after each call');
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
  });
}
