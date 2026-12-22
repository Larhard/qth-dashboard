import 'package:flutter/material.dart';

/// The dashboard's ADAPTIVE middle zone (constitution §3: never scrolls, never
/// overflows): `Expanded → LayoutBuilder → FittedBox(scaleDown) → SizedBox(width)
/// → Column`. It renders [plain] at natural size when there is room and
/// shrinks it uniformly when crowded (never enlarges), so any widget added to
/// the middle participates in shrink-to-fit. The builder runs at layout time.
/// Must be a direct child of a [Column] (it is an [Expanded]).
class AdaptiveMiddle extends StatelessWidget {
  final List<Widget> Function() plain;

  const AdaptiveMiddle({super.key, required this.plain});

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: LayoutBuilder(
        builder: (_, c) => FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: c.maxWidth,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: plain(),
            ),
          ),
        ),
      ),
    );
  }
}

/// Below-mandatory screens (e.g. 320×568 phones): when the portrait height is
/// under [minHeight] — the fixed heading + coordinates + MOB card budget,
/// constitution §3 rule 2 — the whole dashboard is laid out at [minHeight]
/// and scaled down uniformly, so nothing overflows. On the mandatory screens
/// (360×800, 411×914) the height is always above it: no effect.
class DesignHeightFit extends StatelessWidget {
  final double minHeight;
  final Widget child;
  const DesignHeightFit({super.key, this.minHeight = portraitMinHeight, required this.child});

  /// Heading (~140) + coordinates (~150) + dividers + MOB card (~175) + padding.
  static const double portraitMinHeight = 560;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (_, c) {
        if (!c.hasBoundedHeight || c.maxHeight >= minHeight) return child;
        final scale = c.maxHeight / minHeight;
        return FittedBox(
          fit: BoxFit.contain,
          alignment: Alignment.topLeft,
          child: SizedBox(width: c.maxWidth / scale, height: minHeight, child: child),
        );
      });
}
