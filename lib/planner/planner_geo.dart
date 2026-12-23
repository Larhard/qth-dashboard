/// The web planner's "Use my location": the browser's geolocation behind an
/// interface, so widget tests inject a fake and nothing but the browser
/// implementation touches JS.
///   • `planner_geo_browser.dart` — picks the implementation at compile time:
///     `planner_geo_web.dart` (navigator.geolocation + Permissions API via
///     package:web) or `planner_geo_io.dart` (none off the web).
///
/// Privacy: fixes stay in the page — nothing here sends, stores or logs them.
library;

/// What the Permissions API says about geolocation for this site.
/// [unknown]: no Permissions API (or it failed) — treated like [prompt].
enum GeoPermission { granted, prompt, denied, unknown }

/// Why a watch reported an error (GeolocationPositionError codes 1–3).
enum GeoErrorKind { denied, unavailable, timeout }

/// One position fix.
class GeoFix {
  final double lat, lon;

  /// Horizontal accuracy (95 % radius), metres.
  final double accuracyM;
  const GeoFix(this.lat, this.lon, this.accuracyM);

  @override
  bool operator ==(Object other) =>
      other is GeoFix && other.lat == lat && other.lon == lon && other.accuracyM == accuracyM;
  @override
  int get hashCode => Object.hash(lat, lon, accuracyM);

  @override
  String toString() => 'GeoFix($lat, $lon ±${accuracyM}m)';
}

/// watchPosition options (from PlannerTuning).
typedef GeoOptions = ({bool highAccuracy, int maxAgeMs, int timeoutMs});

/// A running watch; [cancel] stops it (clearWatch) at once. Idempotent.
abstract interface class GeoWatch {
  void cancel();
}

abstract interface class GeoSource {
  /// Null when location can be used; otherwise why not (e.g. the page is not
  /// a secure context, or the browser has no geolocation).
  String? get unavailableReason;

  /// The permission state, without prompting.
  Future<GeoPermission> permission();

  /// Starts one watch (the browser may prompt). Callbacks arrive on the
  /// event loop; none after [GeoWatch.cancel].
  GeoWatch watch(GeoOptions options,
      {required void Function(GeoFix fix) onFix, required void Function(GeoErrorKind kind) onError});
}
