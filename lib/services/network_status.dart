import 'package:flutter/services.dart';

/// One-shot "is the phone connected?" check (no listener, no polling) — used
/// to enable explicit online actions such as "Find playgrounds around me
/// online". Null when unknown (no platform answer, e.g. in tests or on
/// desktop): callers then let the user try.
class NetworkStatus {
  NetworkStatus._();

  static const _ch = MethodChannel('qth_helper/file_picker');

  static Future<bool?> isOnline() async {
    try {
      return await _ch.invokeMethod<bool>('isOnline');
    } catch (_) {
      return null;
    }
  }
}
