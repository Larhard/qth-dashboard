import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
      {ValueChanged<SearchResult>? onPick, VoidCallback? onWarmUp, VoidCallback? onSubmitted}) async {
    final key = GlobalKey<PlannerSearchBoxState>();
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 360,
            child: PlannerSearchBox(
                key: key,
                dayMode: true,
                onSearch: onSearch,
                onPick: onPick ?? (_) {},
                onWarmUp: onWarmUp,
                onSubmitted: onSubmitted),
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

  // ── Keyboard flows (the box alone; the app's map side is in
  // planner_keyboard_flows_test.dart) ─────────────────────────────────────

  /// A search held until [gate] completes; [runs] counts the searches.
  ({List<String> runs, List<Completer<List<SearchResult>>> gates}) held() => (runs: <String>[], gates: []);

  Future<void> key(WidgetTester t, LogicalKeyboardKey k, {LogicalKeyboardKey? mod}) async {
    if (mod != null) await t.sendKeyDownEvent(mod);
    await t.sendKeyEvent(k);
    if (mod != null) await t.sendKeyUpEvent(mod);
    await t.pump();
  }

  final three = poiSearch('S-1', tables: tables).take(3).toList();

  Future<(GlobalKey<PlannerSearchBoxState>, List<SearchResult>, List<String>, List<Completer<List<SearchResult>>>)>
      focused(WidgetTester t, {VoidCallback? onSubmitted}) async {
    final h = held();
    final picked = <SearchResult>[];
    final k = await pump(t, (q, {onProgress, cancelled}) {
      h.runs.add(q);
      h.gates.add(Completer());
      return h.gates.last.future;
    }, onPick: picked.add, onSubmitted: onSubmitted);
    await t.tap(find.byType(TextField));
    await t.pump();
    t.testTextInput.enterText('S-1');
    await t.pump();
    return (k, picked, h.runs, h.gates);
  }

  testWidgets('Enter (key) searches; ↓ Enter typed while it runs open the first result once it is in', (t) async {
    final (k, picked, runs, gates) = await focused(t);
    await key(t, LogicalKeyboardKey.enter);
    // The browser's text input action for the same press: no second search.
    await t.testTextInput.receiveAction(TextInputAction.search);
    await t.pump();
    expect(runs, ['S-1']);
    expect(k.currentState!.isSearching, isTrue);
    await key(t, LogicalKeyboardKey.arrowDown);
    await key(t, LogicalKeyboardKey.enter);
    expect(runs, ['S-1'], reason: 'Enter on the running query does not restart it');
    expect(picked, isEmpty);
    gates[0].complete(three);
    await t.pump();
    expect(picked, [three[0]]);
  });

  testWidgets('↓ ↓ Enter while it runs: the second result; Enter Enter: the first; Esc drops kept keys', (t) async {
    var (k, picked, runs, gates) = await focused(t);
    await key(t, LogicalKeyboardKey.enter);
    await key(t, LogicalKeyboardKey.arrowDown);
    await key(t, LogicalKeyboardKey.arrowDown);
    await key(t, LogicalKeyboardKey.enter);
    gates[0].complete(three);
    await t.pump();
    expect(picked, [three[1]]);

    (k, picked, runs, gates) = await focused(t);
    await key(t, LogicalKeyboardKey.enter);
    await key(t, LogicalKeyboardKey.enter);
    gates[0].complete(three);
    await t.pump();
    expect(picked, [three[0]], reason: 'Enter on a running search opens the first result');

    (k, picked, runs, gates) = await focused(t);
    await key(t, LogicalKeyboardKey.enter);
    await key(t, LogicalKeyboardKey.arrowDown);
    await key(t, LogicalKeyboardKey.enter);
    await key(t, LogicalKeyboardKey.escape);
    gates[0].complete(three);
    await t.pump();
    expect(picked, isEmpty, reason: 'Esc dropped the kept ↓ Enter');
    expect(k.currentState!.hasResults, isTrue);
    expect(k.currentState!.hasSelection, isFalse);
  });

  testWidgets('after the results: ↓ / Ctrl+N / Ctrl+J and ↑ / Ctrl+P / Ctrl+K move; Enter opens; Esc clears the '
      'highlight; an edited query searches again', (t) async {
    final (k, picked, runs, gates) = await focused(t);
    await key(t, LogicalKeyboardKey.enter);
    gates[0].complete(three);
    await t.pump();
    final box = k.currentState!;
    expect(box.hasSelection, isFalse, reason: 'nothing highlighted before a key');
    await key(t, LogicalKeyboardKey.arrowDown);
    await key(t, LogicalKeyboardKey.keyN, mod: LogicalKeyboardKey.controlLeft);
    await key(t, LogicalKeyboardKey.keyJ, mod: LogicalKeyboardKey.controlLeft);
    await key(t, LogicalKeyboardKey.keyK, mod: LogicalKeyboardKey.controlLeft);
    await key(t, LogicalKeyboardKey.keyP, mod: LogicalKeyboardKey.controlLeft);
    await key(t, LogicalKeyboardKey.arrowDown);
    // From none: ↓ 0, Ctrl+N 1, Ctrl+J 2, Ctrl+K 1, Ctrl+P 0, ↓ 1.
    await key(t, LogicalKeyboardKey.enter);
    await t.testTextInput.receiveAction(TextInputAction.search);
    await t.pump();
    expect(picked, [three[1]]);
    expect(runs, ['S-1'], reason: 'opening is not searching');
    // Esc: the highlight goes, the results stay, the field keeps the keyboard.
    await key(t, LogicalKeyboardKey.escape);
    expect(box.hasSelection, isFalse);
    expect(box.hasResults, isTrue);
    expect(find.byKey(const ValueKey('search_result_0')), findsOneWidget);
    // Enter with nothing highlighted on the same query: searches again.
    await key(t, LogicalKeyboardKey.enter);
    expect(runs, ['S-1', 'S-1']);
    gates[1].complete(three);
    await t.pump();
    // Highlight, then edit the query: Enter searches the new text.
    await key(t, LogicalKeyboardKey.arrowDown);
    t.testTextInput.enterText('S-2');
    await t.pump();
    await key(t, LogicalKeyboardKey.enter);
    expect(runs.last, 'S-2');
    expect(picked, [three[1]]);
  });

  testWidgets('one result: Enter opens it directly', (t) async {
    final (k, picked, runs, gates) = await focused(t);
    await key(t, LogicalKeyboardKey.enter);
    gates[0].complete(three.take(1).toList());
    await t.pump();
    expect(picked, [three[0]]);
    expect(k.currentState!.hasResults, isFalse);
  });

  testWidgets('a text input action without a key (touch keyboard) searches once', (t) async {
    final (k, picked, runs, gates) = await focused(t);
    await t.testTextInput.receiveAction(TextInputAction.search);
    await t.pump();
    expect(runs, ['S-1']);
    gates[0].complete(three);
    await t.pump();
    expect(k.currentState!.hasResults, isTrue);
  });
}
