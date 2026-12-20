import 'package:flutter/material.dart';

import '../models/activation_log.dart';
import '../models/poi_category.dart';
import '../services/activation_service.dart';
import '../theme/palette.dart';

/// "Your activations" block of the reference detail sheet (phone + web
/// planner): last activation and its age, "Mark activated" (today; long press
/// or the calendar button picks another past day) and the newest dates, each
/// removable after a confirmation (anti-misclick).
///
/// Web-safe (Material + [ActivationService], which is GetStorage only).
/// Rebuilds on [ActivationService.revision] — no timers.
class RefActivationBlock extends StatefulWidget {
  final PoiCategory category;
  final String ref;
  final bool dayMode;

  /// Defaults to [ActivationService.instance].
  final ActivationService? service;

  /// "Now" (tests); defaults to [DateTime.now].
  final DateTime Function()? clock;

  /// Dates listed before "Show all".
  static const int historyVisible = 5;

  const RefActivationBlock({
    super.key,
    required this.category,
    required this.ref,
    required this.dayMode,
    this.service,
    this.clock,
  });

  @override
  State<RefActivationBlock> createState() => _RefActivationBlockState();
}

class _RefActivationBlockState extends State<RefActivationBlock> {
  bool _showAll = false;

  ActivationService get _svc => widget.service ?? ActivationService.instance;
  DateTime get _today => dayOf((widget.clock ?? DateTime.now)());

  Future<void> _add(DateTime day) => _svc.addActivation(widget.category, widget.ref, day);

  Future<void> _pickDate() async {
    final p = Palette.of(widget.dayMode);
    final today = _today;
    final last = _svc.lastActivation(widget.category, widget.ref);
    final picked = await showDatePicker(
      context: context,
      initialDate: last ?? today,
      firstDate: DateTime(1950),
      lastDate: today, // never in the future
      initialEntryMode: DatePickerEntryMode.calendarOnly,
      helpText: 'Activated on',
      confirmText: 'Mark activated',
      builder: (_, child) => Theme(data: activationPickerTheme(p), child: child!),
    );
    if (picked != null && !dayOf(picked).isAfter(today)) await _add(picked);
  }

  Future<void> _confirmRemove(DateTime day) async {
    final p = Palette.of(widget.dayMode);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.sheetBg,
        surfaceTintColor: Colors.transparent,
        title: Text('Remove activation?', style: TextStyle(color: p.textPrimary, fontSize: 18)),
        content: Text('Remove the activation of ${widget.ref} on ${dayKey(day)}?',
            style: TextStyle(color: p.textSecondary, fontSize: 14)),
        actions: [
          TextButton(
            key: const ValueKey('actRemoveCancel'),
            onPressed: () => Navigator.pop(ctx, false),
            style: TextButton.styleFrom(foregroundColor: p.textSecondary, overlayColor: p.rippleMuted),
            child: const Text('Cancel'),
          ),
          TextButton(
            key: const ValueKey('actRemoveConfirm'),
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: p.emergency, overlayColor: p.rippleMuted),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok == true) await _svc.removeActivation(widget.category, widget.ref, day);
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: _svc.revision,
        builder: (context, _, __) => _build(context),
      );

  Widget _build(BuildContext context) {
    final p = Palette.of(widget.dayMode);
    final today = _today;
    final dates = _svc.datesFor(widget.category, widget.ref); // ascending
    final last = dates.isEmpty ? null : dates.last;
    final doneToday = last != null && !last.isBefore(today);
    final accent = p.poi(widget.category);

    final newest = dates.reversed.toList(growable: false);
    final visible = _showAll ? newest : newest.take(RefActivationBlock.historyVisible).toList();
    final more = newest.length - visible.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 16, bottom: 4),
          child: Text('YOUR ACTIVATIONS',
              style: TextStyle(fontSize: 11, color: p.textDim, letterSpacing: 2, fontWeight: FontWeight.w700)),
        ),
        Text(
          last == null ? 'Not activated yet' : 'Last activated: ${dayKey(last)} (${activationAgeText(last, today)})',
          key: const ValueKey('actLast'),
          style: TextStyle(fontSize: 14, color: last == null ? p.textSecondary : p.textPrimary),
        ),
        const SizedBox(height: 8),
        Wrap(spacing: 10, runSpacing: 8, children: [
          Tooltip(
            message: 'Long press to pick another date',
            child: OutlinedButton.icon(
              key: const ValueKey('actMark'),
              onPressed: doneToday ? null : () => _add(today),
              onLongPress: _pickDate,
              icon: Icon(Icons.check_circle_outline, size: 18, color: doneToday ? p.textDim : accent),
              label: Text(doneToday ? 'Activated today' : 'Mark activated',
                  style: TextStyle(fontWeight: FontWeight.w700, color: doneToday ? p.textDim : accent)),
              style: OutlinedButton.styleFrom(
                side: BorderSide(color: doneToday ? p.divider : accent, width: 1.5),
                disabledForegroundColor: p.textDim,
                overlayColor: p.rippleMuted,
              ),
            ),
          ),
          OutlinedButton.icon(
            key: const ValueKey('actPickDate'),
            onPressed: _pickDate,
            icon: Icon(Icons.edit_calendar_outlined, size: 18, color: p.textSecondary),
            label: Text('Other date…', style: TextStyle(color: p.textSecondary)),
            style: OutlinedButton.styleFrom(side: BorderSide(color: p.border), overlayColor: p.rippleMuted),
          ),
        ]),
        for (final d in visible)
          Row(
            key: ValueKey('actDate_${dayKey(d)}'),
            children: [
              SizedBox(width: 110, child: Text(dayKey(d), style: TextStyle(fontSize: 14, color: p.textPrimary))),
              Expanded(
                child: Text(activationAgeText(d, today),
                    overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: p.textDim)),
              ),
              IconButton(
                key: ValueKey('actRemove_${dayKey(d)}'),
                tooltip: 'Remove this activation',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.close, size: 18, color: p.textDim),
                style: IconButton.styleFrom(overlayColor: p.rippleMuted),
                onPressed: () => _confirmRemove(d),
              ),
            ],
          ),
        if (more > 0 || (_showAll && newest.length > RefActivationBlock.historyVisible))
          TextButton(
            key: const ValueKey('actShowAll'),
            onPressed: () => setState(() => _showAll = !_showAll),
            style: TextButton.styleFrom(
                foregroundColor: p.textSecondary, overlayColor: p.rippleMuted, padding: EdgeInsets.zero),
            child: Text(_showAll ? 'Show fewer' : '$more more…'),
          ),
      ],
    );
  }
}

/// Theme for the activation date picker: every colour from [Palette] (night:
/// strict pure red on black — nothing from Material's default scheme leaks).
ThemeData activationPickerTheme(Palette p) {
  final scheme = ColorScheme(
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
    surface: p.sheetBg,
    onSurface: p.textPrimary,
    onSurfaceVariant: p.textSecondary,
    surfaceDim: p.sheetBg,
    surfaceBright: p.sheetBg,
    surfaceContainerLowest: p.sheetBg,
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
  final base = ThemeData.from(colorScheme: scheme, useMaterial3: true);
  return base.copyWith(
    textTheme: base.textTheme.apply(bodyColor: p.textPrimary, displayColor: p.textPrimary),
    dialogTheme: DialogThemeData(backgroundColor: p.sheetBg, surfaceTintColor: Colors.transparent),
    datePickerTheme: DatePickerThemeData(
      backgroundColor: p.sheetBg,
      surfaceTintColor: Colors.transparent,
      headerBackgroundColor: p.sheetBg,
      headerForegroundColor: p.textPrimary,
      dividerColor: p.divider,
      todayBorder: BorderSide(color: p.nav),
    ),
    textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(foregroundColor: p.nav, overlayColor: p.rippleMuted)),
  );
}
