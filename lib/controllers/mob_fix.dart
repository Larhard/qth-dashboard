import '../config/tuning.dart';

/// The position behind a MOB drop and how old it was (§5.4: never pretend a
/// stale fix is current). Pure Dart, time from the caller.
///
/// MOB stays instant: the point is dropped at once from the last fix. When
/// that fix is older than [DisplayTuning.mobStaleFixS], the dashboard asks for
/// an immediate fix and, when one arrives, moves the MOB point to it — unless
/// the user has moved / edited the point meanwhile. Until then the MOB card
/// shows the position's age ([staleAgeS]).
class MobFixTracker {
  String? _id;
  double _lat = 0, _lon = 0; // the point as this tracker last set it
  DateTime? _fixAt; // when the fix behind the point was received
  bool _refining = false;

  /// True while a fresh fix is wanted for the current MOB.
  bool get refining => _refining;

  /// Records a MOB dropped at [lat]/[lon] from a fix received at [fixAt].
  /// Returns true when that fix is stale and a fresh one should be requested.
  bool onDrop(String id, double lat, double lon, DateTime fixAt, DateTime now) {
    _id = id;
    _lat = lat;
    _lon = lon;
    _fixAt = fixAt;
    _refining = now.difference(fixAt).inMilliseconds > DisplayTuning.mobStaleFixS * 1000;
    return _refining;
  }

  /// A fix received at [at]. When refining and the MOB [current] (id, lat,
  /// lon as stored now; null = cleared) is still the point this tracker set,
  /// returns the new coordinates to store; else null. Stops refining either way
  /// once a fix newer than the drop's arrives.
  ({double lat, double lon})? onFix(double lat, double lon, DateTime at,
      ({String id, double lat, double lon})? current) {
    if (!_refining) return null;
    final fixAt = _fixAt;
    if (fixAt != null && !at.isAfter(fixAt)) return null;
    _refining = false;
    if (current == null || current.id != _id || current.lat != _lat || current.lon != _lon) {
      return null; // cleared, replaced or moved by the user: leave it alone
    }
    _lat = lat;
    _lon = lon;
    _fixAt = at;
    return (lat: lat, lon: lon);
  }

  /// Age in seconds of the position behind MOB [id] while it is stale, i.e.
  /// until a fresh fix replaced it; null when it was fresh (or refreshed) or
  /// the MOB is not the tracked one.
  int? staleAgeS(String? id, DateTime now) {
    final since = staleSince(id);
    return since == null ? null : now.difference(since).inSeconds;
  }

  /// When the stale fix behind MOB [id] was received, while it is stale
  /// (see [staleAgeS]); else null.
  DateTime? staleSince(String? id) => (_refining && id != null && id == _id) ? _fixAt : null;

  /// The MOB was cleared.
  void clear() {
    _id = null;
    _fixAt = null;
    _refining = false;
  }
}
