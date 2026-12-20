import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/widgets/covered_route_aware.dart';

/// Stands in for the dashboard: [tick] is a sensor-driven refresh.
class _Home extends StatefulWidget {
  const _Home();
  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> with CoveredRouteAware<_Home> {
  int builds = 0;
  int value = 0;
  int covers = 0;
  int uncovers = 0;

  void tick() => refresh(() => value++);

  @override
  void onCovered() => covers++;
  @override
  void onUncovered() => uncovers++;

  @override
  Widget build(BuildContext context) {
    builds++;
    return Scaffold(body: Text('v$value'));
  }
}

void main() {
  late _HomeState home;
  late NavigatorState nav;

  Future<void> pumpApp(WidgetTester t) async {
    await t.pumpWidget(MaterialApp(navigatorObservers: [appRouteObserver], home: const _Home()));
    home = t.state<_HomeState>(find.byType(_Home));
    nav = t.state<NavigatorState>(find.byType(Navigator));
  }

  testWidgets('a page on top stops refresh rebuilds; popping resumes with one rebuild', (t) async {
    await pumpApp(t);
    home.tick();
    await t.pump();
    expect(find.text('v1'), findsOneWidget);
    expect(home.covered, isFalse);

    nav.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('map'))));
    await t.pumpAndSettle();
    expect(home.covered, isTrue);
    expect(home.covers, 1);

    final builds = home.builds;
    for (var i = 0; i < 20; i++) {
      home.tick();
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(home.builds, builds, reason: 'no frames scheduled for the covered page');
    expect(home.value, 21, reason: 'state still updated');

    nav.pop();
    await t.pumpAndSettle();
    expect(home.covered, isFalse);
    expect(home.uncovers, 1);
    expect(find.text('v21'), findsOneWidget, reason: 'one rebuild shows the latest state');

    final after = home.builds;
    home.tick();
    await t.pump();
    expect(home.builds, after + 1, reason: 'refresh rebuilds again once visible');
  });

  testWidgets('a dialog or bottom sheet does not cover the page', (t) async {
    await pumpApp(t);
    showDialog<void>(context: t.element(find.byType(Scaffold)), builder: (_) => const Text('dlg'));
    await t.pumpAndSettle();
    expect(home.covered, isFalse);
    final builds = home.builds;
    home.tick();
    await t.pump();
    expect(home.builds, builds + 1);
  });
}
