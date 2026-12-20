import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/theme/material_theme.dart';
import 'package:qth_dashboard/theme/palette.dart';

bool _pureRedOrBlack(Color c) => c.a == 0 || ((c.g * 255).round() == 0 && (c.b * 255).round() == 0);

Map<String, Color> _roles(ThemeData th) {
  final s = th.colorScheme;
  return {
    'primary': s.primary, 'onPrimary': s.onPrimary, 'primaryContainer': s.primaryContainer,
    'secondary': s.secondary, 'secondaryContainer': s.secondaryContainer, 'tertiary': s.tertiary,
    'error': s.error, 'onError': s.onError, 'errorContainer': s.errorContainer,
    'surface': s.surface, 'onSurface': s.onSurface, 'onSurfaceVariant': s.onSurfaceVariant,
    'surfaceContainer': s.surfaceContainer, 'surfaceContainerHighest': s.surfaceContainerHighest,
    'outline': s.outline, 'outlineVariant': s.outlineVariant, 'inverseSurface': s.inverseSurface,
    'inversePrimary': s.inversePrimary, 'surfaceTint': s.surfaceTint,
    'scaffold': th.scaffoldBackgroundColor, 'canvas': th.canvasColor, 'card': th.cardColor,
    'divider': th.dividerColor,
    'cursor': th.textSelectionTheme.cursorColor!, 'selection': th.textSelectionTheme.selectionColor!,
    'selectionHandle': th.textSelectionTheme.selectionHandleColor!,
    'text.bodyMedium': th.textTheme.bodyMedium!.color!, 'text.titleLarge': th.textTheme.titleLarge!.color!,
    'text.headlineSmall': th.textTheme.headlineSmall!.color!,
    'primaryText.bodyMedium': th.primaryTextTheme.bodyMedium!.color!,
    'splash': th.splashColor, 'highlight': th.highlightColor, 'hover': th.hoverColor,
  };
}

void main() {
  for (final entry in {
    'phone app theme': paletteTheme(const Palette(false)),
    'planner theme': plannerTheme(false),
  }.entries) {
    test('${entry.key} at night: every role strict pure red / black', () {
      final leaks = [for (final e in _roles(entry.value).entries) if (!_pureRedOrBlack(e.value)) e.key];
      expect(leaks, isEmpty, reason: 'roles leak green/blue at night: $leaks');
    });
  }

  test('day theme: Palette roles, no M3 baseline purple / pink', () {
    final th = paletteTheme(const Palette(true));
    expect(th.colorScheme.primary, kDNav);
    expect(th.colorScheme.error, kDEmg);
    expect(th.scaffoldBackgroundColor, Colors.black);
    expect(th.textTheme.bodyMedium!.color, kDFg0);
    expect(plannerTheme(true).colorScheme.error, kDEmg);
  });

  testWidgets('night: LicensePage renders on the Palette theme', (t) async {
    await t.pumpWidget(MaterialApp(theme: plannerTheme(false), home: const LicensePage()));
    await t.pump();
    final th = Theme.of(t.element(find.byType(LicensePage)));
    expect(_pureRedOrBlack(th.cardColor), isTrue);
    expect(_pureRedOrBlack(th.textTheme.titleLarge!.color!), isTrue);
  });
}
