import 'package:flutter/widgets.dart';

/// A value computed on first use and kept until [invalidate] (e.g. the
/// dashboard's fallback POI category: `PoiService.current` scans the enabled
/// categories, so it is not re-evaluated on every rebuild).
class LazyValue<T> {
  T? _value;
  bool _has = false;

  /// Times [get] had to compute (tests).
  int computes = 0;

  T get(T Function() compute) {
    if (!_has) {
      _value = compute();
      _has = true;
      computes++;
    }
    return _value as T;
  }

  void invalidate() {
    _has = false;
    _value = null;
  }
}

/// Returns the SAME widget instance while its inputs ([keys], compared with
/// `==`) are unchanged, so Flutter skips rebuilding that subtree when the
/// parent rebuilds for something else (the dashboard's compass ticks).
/// Whatever changes more often must reach the subtree another way (e.g. a
/// [ValueListenable] for the heading).
class MemoWidget {
  List<Object?>? _keys;
  Widget? _widget;

  /// Times [get] had to build (tests).
  int builds = 0;

  Widget get(List<Object?> keys, Widget Function() build) {
    final old = _keys;
    if (_widget != null && old != null && _same(old, keys)) return _widget!;
    builds++;
    _keys = keys;
    return _widget = build();
  }

  void clear() {
    _keys = null;
    _widget = null;
  }

  static bool _same(List<Object?> a, List<Object?> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
