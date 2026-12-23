import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/utils/coordinate_utils.dart';
import 'package:qth_dashboard/settings/display_settings.dart';

void main() {
  test('DMS never prints 60.00" or 60\': rounding carries over', () {
    // 18° 11' 59.999" → 18° 12' 00.00"
    final lon = 18 + 11 / 60 + 59.999 / 3600;
    expect(formatLonF(lon, CoordFormat.degMinSec), '018° 12\' 0.00" E');
    // 49° 59' 59.999" → 50° 00' 0.00"
    final lat = 49 + 59 / 60 + 59.999 / 3600;
    expect(formatLatF(lat, CoordFormat.degMinSec), '50° 00\' 0.00" N');
  });

  test('DM never prints 60.000\'', () {
    final lat = 49 + 59.99996 / 60;
    expect(formatLatF(lat, CoordFormat.degMinDec), '50° 0.000\' N');
    expect(formatLatF(-(49 + 30.5 / 60), CoordFormat.degMinDec), '49° 30.500\' S');
  });

  test('ordinary values unchanged', () {
    final lat = 49 + 13 / 60 + 45.67 / 3600;
    expect(formatLatF(lat, CoordFormat.degMinSec), '49° 13\' 45.67" N');
    expect(formatLonF(19.981, CoordFormat.degDec), '19.981000° E');
  });
}
