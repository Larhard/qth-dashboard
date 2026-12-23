/// Material theme built ONLY from [Palette] — shared by the phone app
/// (main.dart), the web planner (planner_app.dart) and themed pop-ups such as
/// the activation date picker.
///
/// Every role of the [ColorScheme] is set explicitly, so nothing from
/// Material's baseline scheme (M3 purple primary, pink error, white outline,
/// grey surfaces) can leak into a widget that relies on theme defaults — at
/// night every colour is on the strict pure-red ramp (or black / transparent).
/// Text, cards and selection handles follow too (LicensePage reads them).
library;

import 'package:flutter/material.dart';

import 'palette.dart';

/// Full dark [ColorScheme] from [p]. [surface] is the base surface (black for
/// screens, `p.sheetBg` for dialogs / pickers).
ColorScheme paletteColorScheme(Palette p, {Color surface = Colors.black}) => ColorScheme(
      brightness: Brightness.dark,
      primary: p.nav,
      onPrimary: Colors.black,
      primaryContainer: p.nav,
      onPrimaryContainer: Colors.black,
      secondary: p.nav,
      onSecondary: Colors.black,
      secondaryContainer: p.sheetBg,
      onSecondaryContainer: p.textPrimary,
      tertiary: p.nav,
      onTertiary: Colors.black,
      tertiaryContainer: p.sheetBg,
      onTertiaryContainer: p.textPrimary,
      error: p.emergency,
      onError: Colors.black,
      errorContainer: p.sheetBg,
      onErrorContainer: p.emergency,
      surface: surface,
      onSurface: p.textPrimary,
      onSurfaceVariant: p.textSecondary,
      surfaceDim: surface,
      surfaceBright: p.sheetBg,
      surfaceContainerLowest: surface,
      surfaceContainerLow: p.sheetBg,
      surfaceContainer: p.sheetBg,
      surfaceContainerHigh: p.sheetBg,
      surfaceContainerHighest: p.sheetBg,
      outline: p.border,
      outlineVariant: p.divider,
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: p.textPrimary,
      onInverseSurface: Colors.black,
      inversePrimary: p.nav,
      surfaceTint: Colors.transparent,
    );

/// The app theme (phone and planner): black screens, Palette scheme, text,
/// cards, selection, ripples, tooltips, app bars and sheets. Screens still
/// colour their own content explicitly; this only removes the defaults.
ThemeData paletteTheme(Palette p, {Color surface = Colors.black}) {
  final scheme = paletteColorScheme(p, surface: surface);
  final base = ThemeData.from(colorScheme: scheme, useMaterial3: true);
  return base.copyWith(
    scaffoldBackgroundColor: Colors.black,
    canvasColor: surface,
    cardColor: p.cardBg,
    dividerColor: p.divider,
    dividerTheme: DividerThemeData(color: p.divider),
    textTheme: base.textTheme.apply(bodyColor: p.textPrimary, displayColor: p.textPrimary),
    primaryTextTheme: base.primaryTextTheme.apply(bodyColor: p.textPrimary, displayColor: p.textPrimary),
    iconTheme: IconThemeData(color: p.textSecondary),
    // Ink ripple / tap highlight — the default white flashes grey at night.
    splashColor: p.rippleMuted.withValues(alpha: 0.22),
    highlightColor: p.pick(kDFg3, kN1).withValues(alpha: 0.10),
    hoverColor: p.rippleMuted.withValues(alpha: 0.10),
    focusColor: p.focus.withValues(alpha: 0.2),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: p.textPrimary,
      selectionColor: p.rippleMuted.withValues(alpha: 0.4),
      selectionHandleColor: p.textSecondary,
    ),
    // No M3 scroll-under tint (turns app bars grey on scroll).
    appBarTheme: AppBarTheme(
      backgroundColor: Colors.black,
      foregroundColor: p.textPrimary,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: Colors.black,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
    ),
    dialogTheme: DialogThemeData(backgroundColor: p.sheetBg, surfaceTintColor: Colors.transparent),
    // overlayColor takes precedence over splashColor inside a TabBar.
    tabBarTheme: TabBarThemeData(
      indicatorColor: p.textPrimary,
      overlayColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.pressed)) return p.rippleMuted.withValues(alpha: 0.22);
        if (states.contains(WidgetState.hovered)) return p.rippleMuted.withValues(alpha: 0.10);
        return Colors.transparent;
      }),
    ),
    // Day: like snackbars (charcoal + near-white); night: no greys (kNBg + kN1).
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(color: p.snackBg, borderRadius: BorderRadius.circular(4)),
      textStyle: TextStyle(color: p.pick(kDFg1, kN1), fontSize: 12, fontWeight: FontWeight.w400),
      waitDuration: const Duration(milliseconds: 600),
    ),
    scrollbarTheme: ScrollbarThemeData(thumbColor: WidgetStatePropertyAll(p.textFaint)),
    // ThemeData's dark-brightness fallbacks are white / grey (white38 disabled,
    // white60 hints, white70 unselected controls, grey[700] headers): pin them.
    disabledColor: p.textFaint,
    hintColor: p.textDim,
    unselectedWidgetColor: p.textDim,
    secondaryHeaderColor: p.cardBg,
    shadowColor: Colors.black,
    // M3 snackbars default to inverseSurface — a full-width bright block.
    snackBarTheme: SnackBarThemeData(
      backgroundColor: p.snackBg,
      contentTextStyle: TextStyle(color: p.textSecondary, fontSize: 13),
      actionTextColor: p.textPrimary,
      closeIconColor: p.textDim,
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: p.textDim,
      linearTrackColor: p.divider,
      circularTrackColor: Colors.transparent,
    ),
    // Night only (day keeps the M3 defaults): selected controls are filled with
    // primary (kN1) by M3; use dimmer roles so checked boxes are not lit blocks.
    switchTheme: p.day ? null : SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? p.textPrimary : p.textFaint),
      trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? p.textDim : p.tileBg),
      trackOutlineColor: WidgetStatePropertyAll(p.border),
    ),
    checkboxTheme: p.day ? null : CheckboxThemeData(
      fillColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? p.textSecondary : Colors.transparent),
      checkColor: const WidgetStatePropertyAll(Colors.black),
      side: BorderSide(color: p.textDim, width: 1.5),
    ),
    radioTheme: p.day ? null : RadioThemeData(
      fillColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? p.textSecondary : p.textDim),
    ),
    sliderTheme: p.day ? null : SliderThemeData(
      activeTrackColor: p.textDim,
      inactiveTrackColor: p.divider,
      thumbColor: p.textSecondary,
      overlayColor: p.rippleMuted.withValues(alpha: 0.2),
      activeTickMarkColor: p.textSecondary,
      inactiveTickMarkColor: p.border,
      valueIndicatorColor: p.snackBg,
      valueIndicatorTextStyle: TextStyle(color: p.textPrimary),
    ),
    chipTheme: p.day ? null : ChipThemeData(
      backgroundColor: p.tileBg,
      selectedColor: p.cardBg,
      disabledColor: p.tileBg,
      side: BorderSide(color: p.border),
      labelStyle: TextStyle(color: p.textSecondary),
      secondaryLabelStyle: TextStyle(color: p.textPrimary),
      checkmarkColor: p.textPrimary,
      surfaceTintColor: Colors.transparent,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: p.sheetBg,
      surfaceTintColor: Colors.transparent,
      textStyle: TextStyle(color: p.textPrimary),
    ),
    // Default FilledButton = the Palette action style (dim + outlined at night).
    filledButtonTheme: FilledButtonThemeData(style: paletteActionStyle(p)),
  );
}

/// The primary action button style ("Navigate here"): day = solid nav fill
/// with black text; night = [Palette.actionFill] (dim) + a thin
/// [Palette.actionBorder] outline with kN1 text — no lit block at night.
ButtonStyle paletteActionStyle(Palette p) => FilledButton.styleFrom(
      backgroundColor: p.actionFill,
      foregroundColor: p.actionText,
      side: p.day ? null : BorderSide(color: p.actionBorder, width: 1.5),
    );
