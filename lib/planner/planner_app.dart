/// The web planner app shell: theme (same black / Palette look as the phone
/// app, day or strict-red night) around [PlannerScreen].
library;

import 'package:flutter/material.dart';

import '../map/basemap_layer.dart';
import '../theme/palette.dart';
import 'planner_activations.dart';
import 'planner_controller.dart';
import 'planner_screen.dart';

class PlannerApp extends StatelessWidget {
  final PlannerController controller;

  /// Test hook: basemap loader for "Basemap only" (defaults to the bundled one).
  final BasemapStore? basemapStore;

  /// Test hook: activation import / export file access.
  final PlannerActivationIo activationIo;

  const PlannerApp(
      {super.key, required this.controller, this.basemapStore, this.activationIo = const PlannerActivationIo()});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => MaterialApp(
        title: 'QTH Planner',
        debugShowCheckedModeBanner: false,
        theme: plannerTheme(controller.dayMode),
        home: PlannerScreen(controller: controller, basemapStore: basemapStore, activationIo: activationIo),
      ),
    );
  }
}

/// Mirrors the phone app's theme (main.dart): black surfaces, Palette-driven
/// ripples / tooltips so nothing grey shows at night.
ThemeData plannerTheme(bool dayMode) {
  final p = Palette.of(dayMode);
  return ThemeData.dark().copyWith(
    scaffoldBackgroundColor: Colors.black,
    canvasColor: Colors.black,
    appBarTheme: AppBarTheme(
      backgroundColor: Colors.black,
      foregroundColor: p.textPrimary,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
    ),
    colorScheme: ColorScheme.dark(
      surface: Colors.black,
      surfaceTint: Colors.transparent,
      primary: p.nav,
      secondary: p.nav,
      onSurface: p.textPrimary,
    ),
    iconTheme: IconThemeData(color: p.textSecondary),
    dividerColor: p.divider,
    splashColor: p.rippleMuted.withValues(alpha: 0.22),
    highlightColor: p.pick(kDFg3, kN1).withValues(alpha: 0.10),
    hoverColor: p.rippleMuted.withValues(alpha: 0.10),
    focusColor: p.focus.withValues(alpha: 0.2),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: p.textPrimary,
      selectionColor: p.rippleMuted.withValues(alpha: 0.4),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      hintStyle: TextStyle(color: p.textDim),
      labelStyle: TextStyle(color: p.textSecondary),
      enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: p.border)),
      focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: p.textSecondary)),
      border: OutlineInputBorder(borderSide: BorderSide(color: p.border)),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: p.sheetBg,
      surfaceTintColor: Colors.transparent,
      titleTextStyle: TextStyle(color: p.textPrimary, fontSize: 18),
      contentTextStyle: TextStyle(color: p.textSecondary, fontSize: 14),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: p.sheetBg,
      surfaceTintColor: Colors.transparent,
      textStyle: TextStyle(color: p.textPrimary, fontSize: 14),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: p.snackBg,
      contentTextStyle: TextStyle(color: p.pick(kDFg1, kN1)),
      actionTextColor: p.nav,
    ),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(foregroundColor: p.nav)),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: p.nav, linearTrackColor: Colors.transparent),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(color: p.snackBg, borderRadius: BorderRadius.circular(4)),
      textStyle: TextStyle(color: p.pick(kDFg1, kN1), fontSize: 12),
      waitDuration: const Duration(milliseconds: 600),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbColor: WidgetStatePropertyAll(p.textFaint),
    ),
  );
}
