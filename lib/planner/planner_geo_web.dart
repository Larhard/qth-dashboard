/// Web: [GeoSource] over `navigator.geolocation` and the Permissions API
/// (see planner_geo_browser.dart). Nothing is called until [GeoSource.watch]
/// or [GeoSource.permission] is — creating the source prompts nothing.
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import 'planner_geo.dart';

GeoSource? browserGeoSource() => _WebGeo();

class _WebGeo implements GeoSource {
  @override
  String? get unavailableReason {
    try {
      if (!web.window.isSecureContext) return 'needs a secure page (https or localhost)';
      if (!(web.window.navigator as JSObject).has('geolocation')) return 'this browser has no location service';
      return null;
    } catch (e) {
      return 'this browser has no location service';
    }
  }

  @override
  Future<GeoPermission> permission() async {
    try {
      final nav = web.window.navigator;
      if (!(nav as JSObject).has('permissions')) return GeoPermission.unknown;
      final desc = JSObject()..['name'] = 'geolocation'.toJS;
      final s = await nav.permissions.query(desc).toDart;
      return switch (s.state) {
        'granted' => GeoPermission.granted,
        'denied' => GeoPermission.denied,
        'prompt' => GeoPermission.prompt,
        _ => GeoPermission.unknown,
      };
    } catch (_) {
      return GeoPermission.unknown; // e.g. a browser without "geolocation" in the API
    }
  }

  @override
  GeoWatch watch(GeoOptions options,
      {required void Function(GeoFix fix) onFix, required void Function(GeoErrorKind kind) onError}) {
    final geo = web.window.navigator.geolocation;
    final w = _Watch(geo);
    void ok(web.GeolocationPosition p) {
      if (w.cancelled) return;
      final c = p.coords;
      onFix(GeoFix(c.latitude, c.longitude, c.accuracy));
    }

    void err(web.GeolocationPositionError e) {
      if (w.cancelled) return;
      onError(switch (e.code) {
        1 => GeoErrorKind.denied,
        3 => GeoErrorKind.timeout,
        _ => GeoErrorKind.unavailable,
      });
    }

    w.id = geo.watchPosition(
        ok.toJS,
        err.toJS,
        web.PositionOptions(
            enableHighAccuracy: options.highAccuracy, maximumAge: options.maxAgeMs, timeout: options.timeoutMs));
    return w;
  }
}

class _Watch implements GeoWatch {
  final web.Geolocation geo;
  int? id;
  bool cancelled = false;
  _Watch(this.geo);

  @override
  void cancel() {
    if (cancelled) return;
    cancelled = true;
    final i = id;
    if (i != null) geo.clearWatch(i);
  }
}
