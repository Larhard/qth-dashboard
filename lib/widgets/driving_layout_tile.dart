import 'package:flutter/material.dart';

import '../config/tuning.dart';
import '../controllers/driving_mode.dart';
import '../theme/palette.dart';

/// Settings → Dashboard: the driving ("glance-and-go") layout, Auto / Always /
/// Never ([DrivingLayoutSetting.pref]) and how it draws the secondary info,
/// Normal / Subdued ([DrivingSecondarySetting.pref]); both persisted, the
/// dashboard follows them.
class DrivingLayoutTile extends StatelessWidget {
  final bool dayMode;
  const DrivingLayoutTile({super.key, required this.dayMode});

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(dayMode);
    return ValueListenableBuilder<DrivingLayoutPref>(
      valueListenable: DrivingLayoutSetting.pref,
      builder: (context, v, _) => ListTile(
        key: const ValueKey('settingsDrivingLayout'),
        leading: Icon(Icons.directions_car_outlined, color: pal.textSecondary),
        title: Text('Driving layout', style: TextStyle(color: pal.textPrimary)),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
                'Bigger, bolder speed and slightly larger target arrows and distances. Auto: from '
                '${DrivingTuning.enterKmh.round()} km/h for ${DrivingTuning.enterHoldS} s, back below '
                '${DrivingTuning.exitKmh.round()} km/h for ${DrivingTuning.exitHoldS} s.',
                style: TextStyle(fontSize: 12, color: pal.textDim, height: 1.35)),
            const SizedBox(height: 6),
            Wrap(spacing: 8, children: [
              for (final p in DrivingLayoutPref.values)
                _chip(pal, 'drivingLayout_${p.name}', p.label, p == v, () => DrivingLayoutSetting.pref.value = p),
            ]),
            const SizedBox(height: 8),
            Text('Coordinates, locator and clock while driving (never hidden; Subdued stays readable in sunlight):',
                style: TextStyle(fontSize: 12, color: pal.textDim, height: 1.35)),
            const SizedBox(height: 4),
            ValueListenableBuilder<DrivingSecondary>(
              valueListenable: DrivingSecondarySetting.pref,
              builder: (context, sv, _) => Wrap(spacing: 8, children: [
                for (final p in DrivingSecondary.values)
                  _chip(pal, 'drivingSecondary_${p.name}', p.label, p == sv,
                      () => DrivingSecondarySetting.pref.value = p),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _chip(Palette pal, String key, String label, bool selected, VoidCallback onTap) => ChoiceChip(
        key: ValueKey(key),
        label: Text(label, style: TextStyle(color: selected ? pal.textPrimary : pal.textDim, fontSize: 13)),
        selected: selected,
        showCheckmark: false,
        backgroundColor: pal.tileBg,
        selectedColor: pal.cardBg,
        side: BorderSide(color: selected ? pal.textSecondary : pal.border),
        onSelected: (_) => onTap(),
      );
}
