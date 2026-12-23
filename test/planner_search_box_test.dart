import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_search.dart';
import 'package:qth_dashboard/planner/planner_widgets.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

// Audit E1: the planner's search box while a search runs — static progress
// text (no spinner redrawing the map every frame), results found so far,
// cancelling on a new search / a pick / Esc, warm-up on focus.

RefTable _table(String prefix, int n) => RefTable.fromColumns(
      [for (var i = 0; i < n; i++) '$prefix-$i\tMount $prefix $i\t${50 + i / 1e4}\t20\t1000\t4\t0\t'],
      Float64List.fromList([for (var i = 0; i < n; i++) 50 + i / 1e4]),
      Float64List.fromList([for (var i = 0; i < n; i++) 20.0]),
    );

void main() {
  final tables = {
    PoiCategory.sota: _table('S', 3000),
    PoiCategory.pota: _table('P', 3000),
    PoiCategory.wwff: _table('W', 3000),
  };

  Future<GlobalKey<PlannerSearchBoxState>> pump(WidgetTester t, PlannerSearchRunner onSearch,
      {ValueChanged<SearchResult>? onPick, VoidCallback? onWarmUp}) async {
    final key = GlobalKey<PlannerSearchBoxState>();
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 360,
            child: PlannerSearchBox(
                key: key, dayMode: true, onSearch: onSearch, onPick: onPick ?? (_) {}, onWarmUp: onWarmUp),
          ),
        ),
      ),
    ));
    return key;
  }

  testWidgets('progress text and partial results while searching; no spinner; final list after', (t) async {
    final gate = Completer<void>();
    final key = await pump(t, (q, {onProgress, cancelled}) async {
      // Let the box see the first program's report, then hold the search.
      // A huge slice: no zero-delay timers (they would need pumps in fake async).
      final r = poiSearchSliced(q, tables: tables, sliceMs: 1 << 20, onProgress: (p) {
        onProgress?.call(p);
      }, cancelled: cancelled);
      await gate.future;
      return r;
    });
    key.currentState!.search('mount');
    await t.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing, reason: 'static progress, no animation');
    expect(find.byIcon(Icons.hourglass_top), findsOneWidget);
    await t.pump(const Duration(milliseconds: 10));
    // The last program is always reported (done == total).
    expect(find.text('Searching… 3 of 3 programs'), findsOneWidget);
    expect(find.byKey(const ValueKey('search_result_0')), findsOneWidget, reason: 'found so far is listed');
    expect(key.currentState!.hasResults, isFalse, reason: 'n / N wait for the final list');
    gate.complete();
    await t.pumpAndSettle();
    expect(find.textContaining('Searching'), findsNothing);
    expect(find.byIcon(Icons.search), findsOneWidget);
    expect(key.currentState!.hasResults, isTrue);
    expect(t.hasRunningAnimations, isFalse);
  });

  testWidgets('a new search, a pick or Esc cancels the running one', (t) async {
    final runs = <(String, bool Function())>[];
    final gates = <Completer<List<SearchResult>>>[];
    final picked = <SearchResult>[];
    final key = await pump(t, (q, {onProgress, cancelled}) {
      runs.add((q, cancelled!));
      gates.add(Completer());
      return gates.last.future;
    }, onPick: picked.add);
    final box = key.currentState!;
    box.search('first');
    await t.pump();
    box.search('second');
    await t.pump();
    expect(runs.length, 2, reason: 'a second search is not ignored while one runs');
    expect(runs[0].$2(), isTrue, reason: 'the first was cancelled');
    expect(runs[1].$2(), isFalse);
    // The stale first answer is dropped.
    gates[0].complete(poiSearch('S-1', tables: tables)); // sync: no timers in fake async
    await t.pump();
    expect(find.text('Searching…'), findsOneWidget);
    expect(picked, isEmpty);

    box.clear();
    await t.pump();
    expect(runs[1].$2(), isTrue, reason: 'Esc stops it');
    expect(find.textContaining('Searching'), findsNothing);
    gates[1].complete(const []);
    await t.pump();
    expect(find.text('Nothing found in the enabled categories'), findsNothing);
  });

  testWidgets('focus warms the search keys up', (t) async {
    var warm = 0;
    await pump(t, (q, {onProgress, cancelled}) async => const [], onWarmUp: () => warm++);
    await t.tap(find.byType(TextField));
    await t.pump();
    expect(warm, 1);
  });
}
