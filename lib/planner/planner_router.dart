/// The web planner's router (S28): plain-path addresses
/// ([PlannerLocation], planner_routes.dart) ↔ the browser history.
///
/// - Opening a screen ([PlannerRouterDelegate.go]) adds a history entry;
///   closing it in the app ([PlannerRouterDelegate.close]) goes BACK in the
///   browser history (so Back / Forward and the app's own close buttons
///   agree); the browser's Back / Forward arrive as new route information.
/// - Map pans only rewrite the current entry ([PlannerRouterDelegate.replace],
///   `history.replaceState`).
/// - Each entry carries `{qth: <session>, n: <serial>}` as its history state,
///   so an entry coming back through Back / Forward is recognised exactly
///   (two entries may have the same address).
///
/// Pages: the map (always, at the bottom) plus the screens of the location
/// ([PlannerRouterDelegate.screensFor]); POI details and search are map
/// state, applied by the planner screen ([PlannerNavigation]).
library;

import 'dart:math' show Random;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;

import 'planner_routes.dart';

export 'planner_routes.dart';

/// One history entry as the router sees it.
@immutable
class PlannerEntry {
  final PlannerLocation location;

  /// The page session that created the entry and its number in it (null for
  /// an address typed / bookmarked / reloaded).
  final String? session;
  final int? serial;

  /// The address as the browser has it (typed / bookmarked, e.g. `/poi/GMA/sp/bz-005`);
  /// kept until the app changes the location, so the Router never "changes"
  /// it (that would add a history entry). Null: [location]'s own address.
  final Uri? address;
  const PlannerEntry(this.location, {this.session, this.serial, this.address});

  Uri get uri => address ?? location.uri;

  @override
  bool operator ==(Object other) =>
      other is PlannerEntry &&
      other.location == location &&
      other.session == session &&
      other.serial == serial &&
      other.address == address;
  @override
  int get hashCode => Object.hash(location, session, serial, address);

  @override
  String toString() => '$location #$session/$serial';
}

/// Address + history state ↔ [PlannerEntry]. Synchronous, so the first
/// location is known before the first frame.
class PlannerRouteParser extends RouteInformationParser<PlannerEntry> {
  const PlannerRouteParser();

  @override
  Future<PlannerEntry> parseRouteInformation(RouteInformation routeInformation) {
    final s = routeInformation.state;
    String? session;
    int? serial;
    if (s is Map && s['qth'] is String && s['n'] is int) {
      session = s['qth'] as String;
      serial = s['n'] as int;
    }
    return SynchronousFuture(PlannerEntry(parsePlannerLocation(routeInformation.uri),
        session: session, serial: serial, address: routeInformation.uri));
  }

  @override
  RouteInformation restoreRouteInformation(PlannerEntry configuration) => RouteInformation(
      uri: configuration.uri,
      state: configuration.session == null ? null : {'qth': configuration.session, 'n': configuration.serial});
}

/// What the planner screen needs from the router.
abstract class PlannerNavigation implements Listenable {
  /// The current address.
  PlannerLocation get location;

  /// Opens [location] as a new history entry (no-op if already there).
  void go(PlannerLocation location);

  /// Rewrites the current entry (no new history entry).
  void replace(PlannerLocation location);

  /// Closes the current screen / sheet: browser Back when the previous entry
  /// is this session's, else opens the location's parent.
  void close();
}

/// A page above the map: [key] identifies it (same key → same state).
typedef PlannerScreenPage = ({LocalKey key, Widget child});

class PlannerRouterDelegate extends RouterDelegate<PlannerEntry>
    with ChangeNotifier, PopNavigatorRouterDelegateMixin<PlannerEntry>
    implements PlannerNavigation {
  PlannerRouterDelegate({required this.buildMap, required this.screensFor, this.historyBack, String? session})
      : session = session ?? Random().nextInt(1 << 30).toRadixString(36);

  /// The map page's content (kept for the whole session).
  final WidgetBuilder buildMap;

  /// The pages above the map for a location (none for map / POI / search).
  final List<PlannerScreenPage> Function(PlannerLocation location) screensFor;

  /// The browser's Back (null off the web: the router steps back itself).
  final VoidCallback? historyBack;

  /// Marks this page session's history entries.
  final String session;

  @override
  final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  final _entries = <PlannerEntry>[];
  int _index = 0;
  int _next = 0;
  bool _backPending = false;

  // The Router reports the address once per frame (after it), from the
  // state at our notification: two changes in one frame would reach the
  // browser as one (a push lost, or turned into a replace). So each change
  // is reported in its own frame; later ones wait (in order) for the next.
  bool _reportPending = false;
  final _waiting = <bool>[]; // replace? of each change not yet notified

  @override
  PlannerLocation get location => _entries.isEmpty ? const MapLocation() : _entries[_index].location;

  /// Entries this session knows, oldest first, and the current one (tests).
  List<PlannerEntry> get entries => List.unmodifiable(_entries);
  int get index => _index;

  @override
  PlannerEntry? get currentConfiguration => _entries.isEmpty ? null : _entries[_index];

  PlannerEntry _entry(PlannerLocation l, [int? serial, Uri? address]) =>
      PlannerEntry(l, session: session, serial: serial ?? _next++, address: address);

  @override
  Future<void> setNewRoutePath(PlannerEntry configuration) {
    _backPending = false;
    final i = configuration.session == session
        ? _entries.indexWhere((e) => e.serial == configuration.serial)
        : -1;
    if (i >= 0) {
      // Back / Forward to one of this session's entries.
      _index = i;
      _entries[i] = _entry(configuration.location, configuration.serial, configuration.address);
    } else {
      // The first address, or an entry from before a reload: start afresh.
      _entries
        ..clear()
        ..add(_entry(configuration.location, null, configuration.address));
      _index = 0;
    }
    notifyListeners();
    return SynchronousFuture(null);
  }

  @override
  void go(PlannerLocation location) {
    if (location == this.location) return;
    if (_entries.isEmpty) {
      _entries.add(_entry(location));
    } else {
      _entries.removeRange(_index + 1, _entries.length);
      _entries.add(_entry(location));
      _index = _entries.length - 1;
    }
    _notify(replace: false);
  }

  @override
  void replace(PlannerLocation location) {
    if (location == this.location) return;
    if (_entries.isEmpty) {
      _entries.add(_entry(location));
    } else {
      _entries[_index] = _entry(location, _entries[_index].serial);
    }
    _notify(replace: true);
  }

  /// Tells the Router (→ the browser) about one change: [replace] →
  /// `history.replaceState` (Router.neglect), else a new entry if the address
  /// differs. Waits for the previous change's report if one is pending.
  void _notify({required bool replace}) {
    if (_reportPending) {
      _waiting.add(replace);
      return;
    }
    _reportPending = true;
    final ctx = navigatorKey.currentContext;
    if (replace && ctx != null) {
      Router.neglect(ctx, notifyListeners);
    } else {
      notifyListeners();
    }
    // Registered after the Router's own report callback, so it runs after it.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _reportPending = false;
      if (_waiting.isNotEmpty) _notify(replace: _waiting.removeAt(0));
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  @override
  void close() {
    if (_backPending) return;
    if (_index > 0) {
      final back = historyBack;
      if (back != null) {
        _backPending = true; // until the browser answers (popstate)
        back();
      } else {
        _index--;
        _notify(replace: false);
      }
    } else {
      go(location.parent);
    }
  }

  @override
  Widget build(BuildContext context) {
    final screens = screensFor(location);
    return Navigator(
      key: navigatorKey,
      pages: [
        MaterialPage<void>(key: const ValueKey('planner_map'), name: '/', child: Builder(builder: buildMap)),
        for (final s in screens)
          MaterialPage<void>(
            key: s.key,
            // The app's back arrow / Esc go through the browser history.
            canPop: false,
            onPopInvoked: (didPop, _) {
              if (!didPop) close();
            },
            child: s.child,
          ),
      ],
      onDidRemovePage: (page) {
        // Pages leave when the location changes; one removed any other way
        // (still wanted by the location) counts as closed.
        if (screensFor(location).any((s) => s.key == page.key)) close();
      },
    );
  }
}
