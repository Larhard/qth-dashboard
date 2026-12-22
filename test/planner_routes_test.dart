import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/planner/planner_routes.dart';

/// S28: the web planner's plain-path addresses — parsing / formatting, and
/// the route prefix list kept in step with the server (nginx) and the
/// offline worker.
void main() {
  PlannerLocation p(String s) => parsePlannerLocation(Uri.parse(s));

  group('parse', () {
    test('root and index.html: the map at the saved view', () {
      expect(p('/'), const MapLocation());
      expect(p(''), const MapLocation());
      expect(p('/index.html'), const MapLocation());
    });

    test('/map with and without a view; broken views are ignored', () {
      final m = p('/map?lat=49.23&lon=19.98&z=12') as MapLocation;
      expect((m.lat, m.lon, m.zoom), (49.23, 19.98, 12.0));
      expect(p('/map?lat=49.23&lon=19.98&zoom=12'), m, reason: 'zoom= accepted too');
      expect(p('/map/'), const MapLocation());
      expect(p('/map'), const MapLocation());
      for (final bad in ['lat=abc&lon=1&z=3', 'lat=95&lon=1&z=3', 'lat=1&lon=1&z=40', 'lat=1&lon=1', 'lat=NaN&lon=1&z=3']) {
        expect(p('/map?$bad'), const MapLocation(), reason: bad);
      }
      final w = p('/map?lat=10&lon=190&z=5') as MapLocation;
      expect(w.lon, -170, reason: 'longitude wrapped');
    });

    test('/poi/<program>/<ref>: program first, the ref keeps its slashes', () {
      expect(p('/poi/sota/SP/TA-010'), const PoiLocation('SP/TA-010', program: 'sota'));
      expect(p('/poi/SOTA/sp/ta-010/'), const PoiLocation('SP/TA-010', program: 'sota'),
          reason: 'program and ref letter case ignored, trailing slash');
      expect(p('/poi/gma/DA/SX-001'), isNot(p('/poi/sbw/DA/SX-001')), reason: 'same code, other program');
      expect(p('/poi/wwff/W%20X%2FY'), const PoiLocation('W X/Y', program: 'wwff'));
      expect(p('/poi/wwff/%C3%96-1'), const PoiLocation('Ö-1', program: 'wwff'));
      // Ref match = poiRefId: ASCII letters folded, other letters as written.
      expect(p('/poi/wwff/%C3%B6-1'), isNot(const PoiLocation('Ö-1', program: 'wwff')));
    });

    test('/poi/<ref> without a program (hand-typed): looked up later', () {
      expect(p('/poi/SP/TA-010'), const PoiLocation('SP/TA-010'));
      expect(p('/poi/SPFF-0001'), const PoiLocation('SPFF-0001'));
      expect(p('/poi/sota'), const PoiLocation('sota'), reason: 'a program id alone is no address of a ref');
      expect(p('/poi/nope/X-1'), const PoiLocation('nope/X-1'),
          reason: 'unknown program id: the whole rest is a ref (then: not found)');
      expect(p('/poi/playground/X'), const PoiLocation('playground/X'), reason: 'not a program');
    });

    test('/bandplan with band and region', () {
      expect(p('/bandplan'), const BandplanLocation());
      expect(p('/bandplan?band=20m&region=r1'), const BandplanLocation(band: '20m', region: 1));
      expect(p('/bandplan?band=70CM&region=3'), const BandplanLocation(band: '70cm', region: 3));
      expect(p('/bandplan?band=1.2cm'), const BandplanLocation(band: '1.2cm'));
      expect(p('/bandplan?band=<x>&region=r9'), const BandplanLocation(), reason: 'bad values ignored');
    });

    test('/guides and /guides/<program>', () {
      expect(p('/guides'), const GuidesLocation());
      expect(p('/guides/sota'), const GuidesLocation(program: 'sota'));
      expect(p('/guides/POTA/'), const GuidesLocation(program: 'pota'));
      expect(p('/guides/nope'), isA<UnknownLocation>());
      expect(p('/guides/sota/x'), isA<UnknownLocation>());
    });

    test('/search', () {
      expect(p('/search?q=Turbacz'), const SearchLocation('Turbacz'));
      expect(p('/search?q=Babia+G%C3%B3ra'), const SearchLocation('Babia Góra'));
      expect(p('/search?q=%20'), const MapLocation(), reason: 'empty query: just the map');
      expect(p('/search'), const MapLocation());
    });

    test('bad input never throws: unknown addresses', () {
      for (final s in [
        '/nope',
        '/mapx',
        '/maps/catalog.json',
        '/assets/x.json',
        '/poi',
        '/poi/',
        '/poi/${'A' * 65}',
        '/poi/A%0AB',
        '/bandplan/x',
        '/search/x?q=a',
        '/search?q=${'a' * 201}',
        '/map/x',
      ]) {
        expect(p(s), isA<UnknownLocation>(), reason: s);
        expect(p(s).uri.toString(), Uri.parse(s).toString(), reason: 'kept as written: $s');
      }
      // Malformed percent-encoding.
      expect(parsePlannerLocation(Uri(path: '/poi/%E0%A4%A')), isA<PlannerLocation>());
    });
  });

  group('format → parse round trip', () {
    final cases = <PlannerLocation>[
      const MapLocation(),
      MapLocation.at(49.23456789, 19.98, 12.345)!,
      MapLocation.at(-33.9, -70.1234, 1)!,
      MapLocation.at(-0.000001, 0.000001, 18)!,
      const PoiLocation('SP/TA-010'),
      const PoiLocation('SP/TA-010', program: 'sota'),
      const PoiLocation('DA/SX-001', program: 'gma'),
      const PoiLocation('W X/Y?#&%', program: 'pota'),
      const PoiLocation('ÖÄ/ż-1', program: 'wwff'),
      const BandplanLocation(),
      const BandplanLocation(band: '20m'),
      const BandplanLocation(region: 2),
      const BandplanLocation(band: '70cm', region: 3),
      const GuidesLocation(),
      const GuidesLocation(program: 'sota'),
      const SearchLocation('Babia Góra'),
      const SearchLocation('a&b=c #1 / 2+3'),
    ];
    for (final l in cases) {
      test(l.uri.toString(), () {
        final text = l.uri.toString();
        expect(parsePlannerLocation(Uri.parse(text)), l);
        expect(text.startsWith('/'), isTrue);
      });
    }

    test('addresses read like the examples', () {
      expect(MapLocation.at(49.23, 19.98, 12)!.uri.toString(), '/map?lat=49.23&lon=19.98&z=12');
      expect(MapLocation.at(-0.000001, 0, 5)!.uri.toString(), '/map?lat=0&lon=0&z=5', reason: 'no -0');
      expect(const PoiLocation('SP/TA-010', program: 'sota').uri.toString(), '/poi/sota/SP/TA-010');
      expect(const PoiLocation('W X', program: 'wwff').uri.toString(), '/poi/wwff/W%20X');
      expect(const BandplanLocation(band: '20m', region: 1).uri.toString(), '/bandplan?band=20m&region=r1');
      expect(const GuidesLocation(program: 'sota').uri.toString(), '/guides/sota');
      expect(const MapLocation().uri.toString(), '/');
    });

    test('a view is rounded, so equal addresses compare equal', () {
      expect(MapLocation.at(49.123451, 19, 12.001), MapLocation.at(49.123449, 19, 12.0));
      expect(MapLocation.at(1, 2, 0.5), isNull, reason: 'below the min zoom');
    });

    test('parent: screens close to the map, a guide to the guide list', () {
      expect(const GuidesLocation(program: 'sota').parent, const GuidesLocation());
      expect(const GuidesLocation().parent, const MapLocation());
      expect(const BandplanLocation(band: '20m').parent, const MapLocation());
      expect(const PoiLocation('X').parent, const MapLocation());
    });
  });

  group('one route list: Dart, nginx, offline worker', () {
    final alternation = plannerRoutePrefixes.join('|');

    test('every prefix parses to a planner page (none is "unknown")', () {
      for (final r in plannerRoutePrefixes) {
        final probe = switch (r) {
          'poi' => '/poi/sota/X',
          'guides' => '/guides',
          'search' => '/search?q=x',
          _ => '/$r',
        };
        expect(parsePlannerLocation(Uri.parse(probe)), isNot(isA<UnknownLocation>()), reason: r);
      }
    });

    test('deploy/nginx/qth.conf: index.html for exactly these prefixes, headers kept, files still 404', () {
      final conf = File('deploy/nginx/qth.conf').readAsStringSync().replaceAll('\r\n', '\n');
      final code = conf.split('\n').where((l) => !l.trimLeft().startsWith('#')).join('\n');
      final route = RegExp(r'location ~ \^/\(([^)]*)\)\(/\|\$\) \{([^}]*)\}').allMatches(code).toList();
      expect(route, hasLength(1), reason: 'one route location');
      expect(route.single.group(1), alternation);
      final body = route.single.group(2)!;
      expect(body.trim(), 'try_files /index.html =404;');
      expect(body.contains('add_header'), isFalse, reason: 'an add_header here would drop the server-level ones (CSP…)');
      // The only index.html fallback is that location: `location /` serves files only.
      expect(RegExp(r'location / \{\s*try_files \$uri \$uri/ =404;\s*\}').hasMatch(code), isTrue);
      expect(RegExp(r'try_files[^;]*index\.html').allMatches(code), hasLength(1));
      expect(code.contains('error_page 404'), isFalse, reason: 'a 404 page could turn into HTML 200');
      // Security headers live at server level (so the route location inherits them).
      for (final h in ['Content-Security-Policy', 'X-Content-Type-Options', 'X-Frame-Options', 'Referrer-Policy', 'Cache-Control']) {
        expect(code.contains('add_header $h'), isTrue, reason: h);
      }
      // The dotfile rule comes first (regex locations match in order).
      expect(code.indexOf(r'location ~ /\.'), lessThan(code.indexOf('location ~ ^/(')));
      // /maps/… is a prefix location with ^~: no regex (the route one) can take it.
      expect(code.contains('location ^~ /maps/'), isTrue);
      // Route paths fall under the no-cache default of the Cache-Control map.
      expect(RegExp(r'default\s+"no-cache";').hasMatch(code), isTrue);
    });

    test('the route regex of nginx matches what it should (and not files)', () {
      final re = RegExp('^/($alternation)(/|\$)');
      for (final ok in ['/map', '/map/', '/poi/SP/TA-010', '/bandplan', '/guides/sota', '/search']) {
        expect(re.hasMatch(ok), isTrue, reason: ok);
      }
      for (final no in ['/', '/mapx', '/maps/catalog.json', '/assets/a.json', '/main.dart.js', '/index.html', '/poix']) {
        expect(re.hasMatch(no), isFalse, reason: no);
      }
    });

    test('web/qth_offline.js: the worker answers the same prefixes with index.html', () {
      final js = File('web/qth_offline.js').readAsStringSync();
      final m = RegExp(r'var ROUTE_RE = /\^\(([^)]*)\)\(\\/\|\$\)/;').firstMatch(js);
      expect(m, isNotNull, reason: 'ROUTE_RE line');
      expect(m!.group(1), alternation);
    });

    test('worker navigation logic (node, when installed)', () async {
      final dir = Directory.systemTemp.createTempSync('qth_sw_nav');
      addTearDown(() => dir.deleteSync(recursive: true));
      final script = File('${dir.path}/nav.js')
        ..writeAsStringSync("""
global.self = global;
require(${jsonEncode(File('web/qth_offline.js').absolute.path)});
const f = self.qthOfflineCore.navigationFile;
console.log(JSON.stringify(['', 'index.html', 'map', 'map/', 'poi/SP/TA-010', 'bandplan', 'guides/sota',
  'search', 'mapx', 'maps/catalog.json', 'assets/x.json', 'nope'].map(f)));
""");
      final ProcessResult r;
      try {
        r = await Process.run('node', [script.path]);
      } on ProcessException {
        markTestSkipped('node not installed');
        return;
      }
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect(jsonDecode('${r.stdout}'.trim()), [
        'index.html', 'index.html', 'index.html', 'index.html', 'index.html', 'index.html', 'index.html',
        'index.html', null, null, null, null,
      ]);
    });

    test('index.html: assets resolve from the site root on any address (base href)', () {
      final html = File('web/index.html').readAsStringSync();
      expect(html.contains(r'<base href="$FLUTTER_BASE_HREF">'), isTrue);
      // Relative script / link paths are resolved against <base>, never the address.
      for (final m in RegExp(r'''(?:src|href)="([^"$]+)"''').allMatches(html)) {
        expect(m.group(1)!.startsWith('/'), isFalse, reason: '${m.group(1)} would ignore a sub-path base href');
      }
      final build = File('scripts/build_web.sh').readAsStringSync();
      expect(build.contains('base_href="/"'), isTrue, reason: 'default base href: the site root');
    });

    test('real build/web (when built): base href "/", the worker answers the routes', () {
      final index = File('build/web/index.html');
      if (!index.existsSync() || !File('build/web/qth_offline.js').existsSync()) {
        markTestSkipped('no build/web (scripts/build_web.*)');
        return;
      }
      expect(index.readAsStringSync(), contains('<base href="/">'));
      expect(File('build/web/qth_offline.js').readAsStringSync(), contains('var ROUTE_RE = /^($alternation)(\\/|\$)/;'));
    });
  });
}
