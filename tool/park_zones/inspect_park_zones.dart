// Prints what a park-zone output holds for some references: match, OSM ids,
// parts / rings / points, tolerance, flags, area (km²) and bounding box.
//   dart tool/park_zones/inspect_park_zones.dart dist/park-zones pota:PL-0910 wwff:SPFF-0001
// Bare Dart (no Flutter): relative imports only.

import 'dart:io';
import 'dart:math' as math;
import '../../lib/refdata/park_zones.dart';

Future<void> main(List<String> a) async {
  if (a.length < 2) {
    stderr.writeln('usage: inspect_park_zones.dart DIR program:REF ...');
    exitCode = 2;
    return;
  }
  final dir = a[0];
  final z = ParkZones((n) async {
    final f = File('$dir/$n');
    return f.existsSync() ? f.readAsBytesSync() : null;
  });
  for (final s in a.skip(1)) {
    final p = s.split(':');
    final e = await z.lookup(p[0], p[1]);
    if (e == null) {
      print('$s: no entry');
      continue;
    }
    var s0 = 90.0, n0 = -90.0, w0 = 180.0, e0 = -180.0;
    var area = 0.0;
    for (final part in e.parts) {
      for (var k = 0; k < part.length; k++) {
        final r = part[k];
        var a2 = 0.0;
        for (var i = 0; i < r.length; i += 2) {
          s0 = math.min(s0, r[i]);
          n0 = math.max(n0, r[i]);
          w0 = math.min(w0, r[i + 1]);
          e0 = math.max(e0, r[i + 1]);
          final j = (i + 2) % r.length;
          a2 += r[i + 1] * r[j] - r[j + 1] * r[i];
        }
        area += a2 / 2 * 110574 * 111320 * math.cos(r[0] * math.pi / 180) / 1e6;
      }
    }
    print(
        '$s: ${e.match.name} ids=${e.osmIds} name="${e.osmName}" parts=${e.parts.length} rings=${e.parts.map((p) => p.length).toList()} pts=${e.pointCount} tol=${e.toleranceM} m zoneM=${e.zoneMeters} flags=${e.flags} area=${area.toStringAsFixed(2)} km2 bbox=${s0.toStringAsFixed(3)},${w0.toStringAsFixed(3)}..${n0.toStringAsFixed(3)},${e0.toStringAsFixed(3)}');
  }
}
