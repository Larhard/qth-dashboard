import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';

void main() {
  group('day helpers', () {
    test('dayKey / parseDay round-trip and reject invalid days', () {
      expect(dayKey(DateTime(2025, 7, 4, 23, 59)), '2025-07-04');
      expect(parseDay('2025-07-04'), DateTime(2025, 7, 4));
      expect(parseDay('2024-02-29'), DateTime(2024, 2, 29));
      expect(parseDay('2025-02-29'), isNull);
      expect(parseDay('2025-13-01'), isNull);
      expect(parseDay('2025-7-4'), isNull);
      expect(parseDay('garbage'), isNull);
    });

    test('monthsBefore clamps to month end and crosses years', () {
      expect(monthsBefore(DateTime(2025, 5, 31), 3), DateTime(2025, 2, 28));
      expect(monthsBefore(DateTime(2024, 5, 31), 3), DateTime(2024, 2, 29));
      expect(monthsBefore(DateTime(2026, 1, 15), 3), DateTime(2025, 10, 15));
      expect(monthsBefore(DateTime(2024, 2, 29), 12), DateTime(2023, 2, 28));
      expect(monthsBefore(DateTime(2026, 2, 28), 24), DateTime(2024, 2, 28));
      expect(monthsBefore(DateTime(2025, 3, 31), 1), DateTime(2025, 2, 28));
    });
  });

  group('ActivationFilter.passes', () {
    test('never-activated POIs pass every filter', () {
      for (final f in ActivationFilter.values) {
        expect(f.passes(null, DateTime(2026, 6, 1)), isTrue, reason: f.name);
      }
    });

    test('all shows everything, never hides any activated', () {
      expect(ActivationFilter.all.passes(DateTime(2026, 6, 1), DateTime(2026, 6, 1)), isTrue);
      expect(ActivationFilter.never.passes(DateTime(1990, 1, 1), DateTime(2026, 6, 1)), isFalse);
    });

    test('calendar year boundary: Dec 31 vs Jan 1', () {
      const f = ActivationFilter.notThisCalendarYear;
      final jan1 = DateTime(2026, 1, 1);
      expect(f.passes(DateTime(2025, 12, 31), jan1), isTrue, reason: 'last year → shown');
      expect(f.passes(DateTime(2026, 1, 1), jan1), isFalse, reason: 'today → hidden');
      final dec31 = DateTime(2026, 12, 31, 23, 59);
      expect(f.passes(DateTime(2026, 1, 1), dec31), isFalse);
      expect(f.passes(DateTime(2025, 12, 31, 23, 59), dec31), isTrue);
    });

    test('3 months from 31 May: cutoff 28 Feb (29 Feb in a leap year)', () {
      const f = ActivationFilter.notLast3Months;
      final may31 = DateTime(2025, 5, 31);
      expect(f.passes(DateTime(2025, 2, 28), may31), isFalse, reason: 'on the cutoff → within 3 months');
      expect(f.passes(DateTime(2025, 2, 27), may31), isTrue);
      final leap = DateTime(2024, 5, 31);
      expect(f.passes(DateTime(2024, 2, 29), leap), isFalse);
      expect(f.passes(DateTime(2024, 2, 28), leap), isTrue);
    });

    test('12 / 24 months from a leap day', () {
      final leapDay = DateTime(2024, 2, 29);
      expect(ActivationFilter.notLast12Months.passes(DateTime(2023, 2, 28), leapDay), isFalse);
      expect(ActivationFilter.notLast12Months.passes(DateTime(2023, 2, 27), leapDay), isTrue);
      expect(ActivationFilter.notLast24Months.passes(DateTime(2022, 2, 28), leapDay), isFalse);
      expect(ActivationFilter.notLast24Months.passes(DateTime(2022, 2, 27), leapDay), isTrue);
    });

    test('time of day is ignored', () {
      final today = DateTime(2025, 5, 31, 0, 1);
      expect(ActivationFilter.notLast3Months.passes(DateTime(2025, 2, 28, 23, 59), today), isFalse);
    });

    test('ids round-trip; unknown id → all', () {
      for (final f in ActivationFilter.values) {
        expect(ActivationFilter.byId(f.id), f);
      }
      expect(ActivationFilter.byId('nope'), ActivationFilter.all);
      expect(ActivationFilter.byId(null), ActivationFilter.all);
    });
  });

  test('ActivationJudge agrees with passes / mark around every cutoff', () {
    for (final today in [DateTime(2026, 1, 1), DateTime(2025, 5, 31), DateTime(2024, 2, 29), DateTime(2026, 12, 31)]) {
      for (final f in ActivationFilter.values) {
        final j = ActivationJudge(f, today);
        for (var d = -800; d <= 1; d++) {
          final last = DateTime(today.year, today.month, today.day + d);
          expect(j.passes(last), f.passes(last, today), reason: '$f $today $last');
          expect(j.mark(last), ActivationMark.of(last, today), reason: '$today $last');
        }
        expect(j.passes(null), isTrue);
      }
    }
  });

  test('ActivationMark: recent within 12 months, old before', () {
    final today = DateTime(2026, 6, 15);
    expect(ActivationMark.of(null, today), ActivationMark.none);
    expect(ActivationMark.of(DateTime(2025, 6, 15), today), ActivationMark.recent);
    expect(ActivationMark.of(DateTime(2025, 6, 14), today), ActivationMark.old);
  });

  group('ActivationLog', () {
    test('dates are sorted, de-duplicated by day; last = newest', () {
      final log = ActivationLog();
      expect(log.add(PoiCategory.sota, 'SP/BT-001', DateTime(2025, 7, 14, 10)), isTrue);
      expect(log.add(PoiCategory.sota, 'SP/BT-001', DateTime(2025, 7, 14, 18)), isFalse);
      expect(log.add(PoiCategory.sota, 'SP/BT-001', DateTime(2024, 1, 2)), isTrue);
      expect(log.add(PoiCategory.sota, 'SP/BT-001', DateTime(2026, 3, 1)), isTrue);
      expect(log.datesFor(PoiCategory.sota, 'SP/BT-001'),
          [DateTime(2024, 1, 2), DateTime(2025, 7, 14), DateTime(2026, 3, 1)]);
      expect(log.lastActivation(PoiCategory.sota, 'SP/BT-001'), DateTime(2026, 3, 1));
      expect(log.isActivated(PoiCategory.sota, 'SP/BT-001'), isTrue);
      expect(log.isActivated(PoiCategory.pota, 'SP/BT-001'), isFalse, reason: 'per category');
      expect(log.add(PoiCategory.sota, '', DateTime(2025)), isFalse);
    });

    test('remove / clear drop empty refs and categories', () {
      final log = ActivationLog()
        ..add(PoiCategory.pota, 'PL-0001', DateTime(2025, 1, 1))
        ..add(PoiCategory.pota, 'PL-0001', DateTime(2025, 2, 1));
      expect(log.remove(PoiCategory.pota, 'PL-0001', DateTime(2025, 3, 1)), isFalse);
      expect(log.remove(PoiCategory.pota, 'PL-0001', DateTime(2025, 1, 1, 12)), isTrue);
      expect(log.refsFor(PoiCategory.pota), {'PL-0001'});
      expect(log.remove(PoiCategory.pota, 'PL-0001', DateTime(2025, 2, 1)), isTrue);
      expect(log.isEmpty, isTrue);
      log.add(PoiCategory.pota, 'PL-0002', DateTime(2025, 1, 1));
      expect(log.clear(PoiCategory.pota, 'PL-0002'), isTrue);
      expect(log.clear(PoiCategory.pota, 'PL-0002'), isFalse);
      expect(log.countFor(PoiCategory.pota), 0);
    });

    test('hiddenRefs uses the last date', () {
      final log = ActivationLog()
        ..add(PoiCategory.sota, 'A', DateTime(2020, 1, 1))
        ..add(PoiCategory.sota, 'A', DateTime(2026, 5, 1))
        ..add(PoiCategory.sota, 'B', DateTime(2020, 1, 1));
      final today = DateTime(2026, 6, 1);
      expect(log.hiddenRefs(PoiCategory.sota, ActivationFilter.notLast3Months, today), {'A'});
      expect(log.hiddenRefs(PoiCategory.sota, ActivationFilter.never, today), {'A', 'B'});
      expect(log.hiddenRefs(PoiCategory.sota, ActivationFilter.all, today), isEmpty);
    });

    test('storage and exchange JSON round-trip; refs normalised (trim, ASCII upper case)', () {
      final log = ActivationLog()
        ..add(PoiCategory.sota, 'SP/BT-001', DateTime(2025, 7, 14))
        ..add(PoiCategory.sota, 'a|b', DateTime(2025, 7, 15))
        ..add(PoiCategory.wwff, 'SPFF-0001', DateTime(2024, 2, 29));
      final st = log.toStorage();
      expect(st['sota|SP/BT-001'], ['2025-07-14']);
      final back = ActivationLog.fromStorage(st);
      expect(back.toStorage(), st);
      expect(back.isActivated(PoiCategory.sota, 'a|b'), isTrue);
      expect(st.containsKey('sota|A|B'), isTrue);

      final json = log.encode();
      expect(json, contains('"format":3'));
      expect(json, isNot(contains('favourites')), reason: 'no user data passed');
      expect(json, contains('{"program":"sota","ref":"SP/BT-001","dates":["2025-07-14"]}'));
      expect(ActivationLog.decode(json).toStorage(), st);
    });

    test('readers skip junk; wrong format throws', () {
      final log = ActivationLog.fromStorage({
        'sota|X': ['2025-01-01', 'bad', '2025-02-30'],
        'nope|Y': ['2025-01-01'],
        'sota|': ['2025-01-01'],
        'pota|Z': 'not a list',
      });
      expect(log.toStorage(), {'sota|X': ['2025-01-01']});
      expect(ActivationLog.fromStorage(null).isEmpty, isTrue);
      expect(() => ActivationLog.decode('{"format":4,"activations":[]}'), throwsFormatException);
      expect(ActivationLog.decode('{"format":2,"activations":[]}').isEmpty, isTrue);
      expect(ActivationLog.decode('{"format":3,"activations":[]}').isEmpty, isTrue);
      expect(() => ActivationLog.decode('[]'), throwsFormatException);
      final j = ActivationLog.decode(
          '{"format":1,"activations":[{"program":"x","ref":"A","dates":["2025-01-01"]},'
          '{"program":"gma","ref":"DL/AB-001","dates":["2025-01-01","oops"]}]}');
      expect(j.toStorage(), {'gma|DL/AB-001': ['2025-01-01']});
    });

    test('lookups ignore letter case; old mixed-case storage keys migrate into one entry', () {
      final raw = {
        'llota|llro-0156': ['2025-01-01'],
        'llota|LLRO-0156': ['2025-02-01', '2025-01-01'],
        'sota|SP/BT-001': ['2025-03-01'],
      };
      final log = ActivationLog.fromStorage(raw);
      expect(log.refCount, 2);
      expect(log.datesFor(PoiCategory.llota, 'llro-0156'), [DateTime(2025, 1, 1), DateTime(2025, 2, 1)]);
      expect(log.lastActivation(PoiCategory.llota, ' Llro-0156 '), DateTime(2025, 2, 1));
      expect(log.isActivated(PoiCategory.sota, 'sp/bt-001'), isTrue);
      expect(log.refsFor(PoiCategory.llota), {'LLRO-0156'});
      expect(log.needsRewrite(raw), isTrue);
      expect(log.needsRewrite(log.toStorage()), isFalse);
      expect(log.needsRewrite(null), isFalse);
      expect(log.remove(PoiCategory.llota, 'llro-0156', DateTime(2025, 1, 1)), isTrue);
      expect(log.clear(PoiCategory.sota, 'sp/bt-001'), isTrue);
      expect(log.toStorage(), {'llota|LLRO-0156': ['2025-02-01']});
      // Unicode letters are not folded (same as the table scan).
      final u = ActivationLog()..add(PoiCategory.sota, 'ŁÓ-1', DateTime(2025, 1, 1));
      expect(u.isActivated(PoiCategory.sota, 'łó-1'), isFalse);
    });

    test('merge adds only new days', () {
      final a = ActivationLog()..add(PoiCategory.sota, 'A', DateTime(2025, 1, 1));
      final b = ActivationLog()
        ..add(PoiCategory.sota, 'A', DateTime(2025, 1, 1))
        ..add(PoiCategory.sota, 'A', DateTime(2025, 2, 1))
        ..add(PoiCategory.pota, 'P', DateTime(2025, 3, 1));
      expect(a.merge(b), 2);
      expect(a.refCount, 2);
    });
  });
}
