import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/services/bandplan_service.dart';
import 'package:qth_dashboard/widgets/bandplan_screen.dart';

/// Audit C item 6: the bandplan's loading spinner is not a stuck state. In a
/// widget test the bundled assets are read with real file I/O, which the
/// fake-async test clock never completes — `pumpAndSettle` then spins on the
/// (endlessly animating) progress indicator. Given real time, the same
/// screen over the real asset bundle leaves the spinner and shows the plan.
void main() {
  testWidgets('bandplan over the real asset bundle: the spinner goes once the files are read', (tester) async {
    final svc = BandplanService(store: MemoryGuideStore());
    await tester.pumpWidget(MaterialApp(home: BandplanScreen(dayMode: false, lat: 50.0, lon: 20.0, service: svc)));
    expect(find.byType(CircularProgressIndicator), findsOneWidget, reason: 'loading');
    // Real I/O needs real time (outside the fake clock).
    for (var i = 0; i < 50 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byKey(const ValueKey('bandplanList')), findsOneWidget);
    expect(svc.loads, 2, reason: 'index + one plan');
  });

  testWidgets('a failing load shows a message, not an endless spinner', (tester) async {
    final svc = BandplanService(store: MemoryGuideStore(), loadText: (_) async => throw StateError('offline'));
    await tester.pumpWidget(MaterialApp(home: BandplanScreen(dayMode: false, service: svc)));
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('The bandplan could not be loaded.'), findsOneWidget);
  });
}
