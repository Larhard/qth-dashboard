import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show EventChannel;

/// Which sensor produced a [CompassReading] (debug screen).
enum CompassSource { rotationVector, accelMag }

/// One heading from the native compass (`CompassStreamHandler` in
/// MainActivity.kt): degrees 0..360 from MAGNETIC north (callers add the
/// declination), the sensor's accuracy class in degrees (null = unknown) and
/// the source sensor.
class CompassReading {
  final double heading;
  final double? accuracy;
  final CompassSource source;

  const CompassReading(this.heading, {this.accuracy, this.source = CompassSource.rotationVector});

  /// Decodes the native event `[heading, accuracy (-1 unknown), source]`.
  /// Null for anything malformed.
  static CompassReading? fromNative(Object? data) {
    if (data is! List || data.isEmpty) return null;
    final h = data[0];
    if (h is! num || !h.isFinite) return null;
    final acc = data.length > 1 && data[1] is num ? (data[1] as num).toDouble() : -1.0;
    final src = data.length > 2 && data[2] is num && (data[2] as num) >= 1
        ? CompassSource.accelMag
        : CompassSource.rotationVector;
    return CompassReading(h.toDouble() % 360, accuracy: acc < 0 ? null : acc, source: src);
  }
}

/// The app's compass: ONE shared broadcast stream over the native event
/// channel, so the dashboard and the debug screen can listen at the same time
/// (each `receiveBroadcastStream()` call would replace the other's native
/// listener). The native side registers the sensor on the first listener and
/// unregisters it when the last one cancels.
///
/// Battery (vs the flutter_compass plugin it replaces, which kept rotation
/// vector + accelerometer + magnetometer at 30 ms and sent ~31 events/s): one
/// rotation-vector sensor at ~10 Hz, throttled to ≤ 10 events/s and gated on a
/// ≥ 0.5° change natively (`Tuning.Compass`), so a phone lying still sends
/// nothing over the channel.
abstract final class NativeCompass {
  static const _channel = EventChannel('qth_helper/compass');
  static Stream<CompassReading>? _stream;

  static Stream<CompassReading> get events {
    if (kIsWeb) return const Stream.empty();
    return _stream ??= _channel
        .receiveBroadcastStream()
        .map(CompassReading.fromNative)
        .where((r) => r != null)
        .cast<CompassReading>();
  }
}

/// Smallest angle between two headings, 0..180°.
double headingDelta(double a, double b) {
  final d = (a - b).abs() % 360;
  return d > 180 ? 360 - d : d;
}
