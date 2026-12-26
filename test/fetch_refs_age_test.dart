import 'package:flutter_test/flutter_test.dart';

import '../tool/fetch_refs.dart' show refListIsFresh;

void main() {
  final today = DateTime.utc(2026, 12, 26, 15, 30);

  test('a list younger than the limit is kept, an older one fetched again', () {
    expect(refListIsFresh('2026-12-21', today, 7), isTrue, reason: '5 days old');
    expect(refListIsFresh('2026-12-20', today, 7), isTrue, reason: '6 days old');
    expect(refListIsFresh('2026-12-19', today, 7), isFalse, reason: '7 days old: at least a week');
    expect(refListIsFresh('2026-12-26', today, 1), isTrue, reason: 'fetched today');
    expect(refListIsFresh('2026-12-26', today, 0), isFalse, reason: '0 days: always fetch');
  });

  test('no or unreadable date: fetch', () {
    expect(refListIsFresh(null, today, 7), isFalse);
    expect(refListIsFresh('garbage', today, 7), isFalse);
  });
}
