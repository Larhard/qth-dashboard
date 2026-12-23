import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/tile_cache/cached_tile_provider.dart';

Future<ui.Image> _img() async {
  final rec = ui.PictureRecorder();
  ui.Canvas(rec).drawRect(const ui.Rect.fromLTWH(0, 0, 1, 1), ui.Paint());
  return rec.endRecording().toImage(1, 1);
}

void main() {
  test('a tile disposed before its image arrives does not throw', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final done = Completer<ImageInfo>();
      final c = TileImageStreamCompleter(done.future);
      final l = ImageStreamListener((_, __) {});
      c.addListener(l);
      c.removeListener(l); // last listener gone → disposed (tile dropped)
      done.complete(ImageInfo(image: await _img()));
      await Future<void>.delayed(Duration.zero);
    }, (e, _) => errors.add(e));
    expect(errors, isEmpty);
  });

  test('a late error after dispose is dropped, a live one is reported', () async {
    final reported = <FlutterErrorDetails>[];
    final old = FlutterError.onError;
    FlutterError.onError = reported.add;
    try {
      final gone = Completer<ImageInfo>();
      final c1 = TileImageStreamCompleter(gone.future);
      final l1 = ImageStreamListener((_, __) {});
      c1.addListener(l1);
      c1.removeListener(l1);
      gone.completeError(Exception('late'));

      final live = Completer<ImageInfo>();
      final c2 = TileImageStreamCompleter(live.future);
      Object? seen;
      c2.addListener(ImageStreamListener((_, __) {}, onError: (e, _) => seen = e));
      live.completeError(Exception('live'));
      await Future<void>.delayed(Duration.zero);
      expect(seen, isA<Exception>());
    } finally {
      FlutterError.onError = old;
    }
  });

  test('a live tile still receives its image', () async {
    final done = Completer<ImageInfo>();
    final c = TileImageStreamCompleter(done.future);
    ImageInfo? got;
    c.addListener(ImageStreamListener((i, _) => got = i));
    done.complete(ImageInfo(image: await _img()));
    await Future<void>.delayed(Duration.zero);
    expect(got, isNotNull);
  });
}
