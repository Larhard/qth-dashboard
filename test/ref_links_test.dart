import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/refdata/ref_links.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/utils/formatting.dart';
import 'package:qth_dashboard/widgets/ref_detail_sheet.dart';

String? url(PoiCategory c, String ref) => refPageUrlFor(c, ref)?.toString();

void main() {
  group('refPageUrl — one verified pattern per program', () {
    test('SOTA keeps the association/summit split as path segments', () {
      expect(url(PoiCategory.sota, 'SP/BI-001'), 'https://www.sotadata.org.uk/en/summit/SP/BI-001');
      expect(url(PoiCategory.sota, '3B8/MU-001'), 'https://www.sotadata.org.uk/en/summit/3B8/MU-001');
      expect(url(PoiCategory.sota, 'NOSLASH'), isNull);
      expect(url(PoiCategory.sota, 'A/B/C'), isNull);
    });

    test('POTA, WWFF', () {
      expect(url(PoiCategory.pota, 'US-0001'), 'https://pota.app/park/US-0001');
      expect(url(PoiCategory.wwff, 'SPFF-0001'), 'https://logsearch.wwff.co/directory/spff-0001');
    });

    test('GMA-hosted programs encode the slash in the query', () {
      const gma = 'https://www.gma.rocks/zinfo.php?ref=';
      expect(url(PoiCategory.gma, 'SP/BI-001'), '${gma}SP%2FBI-001');
      expect(url(PoiCategory.gia, 'SOI/PK-001'), '${gma}SOI%2FPK-001');
      expect(url(PoiCategory.sbw, 'DA/SX-001'), '${gma}DA%2FSX-001');
      expect(url(PoiCategory.mota, 'X33018'), '${gma}X33018');
      expect(url(PoiCategory.wca, '3A-00001'), '${gma}3A-00001');
      expect(url(PoiCategory.arlhs, 'FED-001'), '${gma}FED-001');
    });

    test('WLOTA uses the bare number on GMA', () {
      expect(url(PoiCategory.wlota, 'L 0504'), 'https://www.gma.rocks/zinfo.php?ref=504');
      expect(url(PoiCategory.wlota, 'L 0001'), 'https://www.gma.rocks/zinfo.php?ref=1');
      expect(url(PoiCategory.wlota, 'L'), isNull);
    });

    test('ZLOTA replaces the slash with an underscore', () {
      expect(url(PoiCategory.zlota, 'ZLH/HB-072'), 'https://ontheair.nz/assets/ZLH_HB-072');
      expect(url(PoiCategory.zlota, 'ZLL/0367'), 'https://ontheair.nz/assets/ZLL_0367');
    });

    test('IOTA search, LLOTA, TOTA, SiOTA', () {
      expect(url(PoiCategory.iota, 'AF-001'),
          'https://www.iota-world.org/islands-on-the-air/iota-groups-islands.html?filter%5Bsearch%5D=AF-001');
      expect(url(PoiCategory.llota, 'LLAR-0001'), 'https://llota.app/list/ref/LLAR-0001');
      expect(url(PoiCategory.tota, 'HBR-2007'),
          'https://www.rozhledny.eu/seznam/karta_rozhledny.php?ref=HBR-2007&lang=en');
      expect(url(PoiCategory.siota, 'VK-ABN2'), 'https://www.silosontheair.com/silo/VK-ABN2');
    });

    test('HEMA links to the region list derived from the ref', () {
      expect(url(PoiCategory.hema, 'DL/HBW-001'),
          'https://www.hema.org.uk/region.jsp?countryCode=DL&regionCode=HBW');
      expect(url(PoiCategory.hema, '1B/HCY-001'),
          'https://www.hema.org.uk/region.jsp?countryCode=1B&regionCode=HCY');
      expect(url(PoiCategory.hema, 'G-001'), isNull);
      expect(url(PoiCategory.hema, 'G/-001'), isNull);
    });

    test('no link for BOTA, places, or an empty ref', () {
      expect(url(PoiCategory.bota, 'B/9A-0001'), isNull);
      expect(url(PoiCategory.cityLarge, 'X'), isNull);
      expect(url(PoiCategory.port, 'X'), isNull);
      expect(url(PoiCategory.pota, '   '), isNull);
    });

    test('characters needing encoding stay inside their segment / parameter', () {
      expect(url(PoiCategory.pota, 'A B/C'), 'https://pota.app/park/A%20B%2FC');
      expect(url(PoiCategory.siota, 'VK #1'), 'https://www.silosontheair.com/silo/VK%20%231');
      expect(url(PoiCategory.tota, 'A&B'),
          'https://www.rozhledny.eu/seznam/karta_rozhledny.php?ref=A%26B&lang=en');
      expect(url(PoiCategory.gma, ' SP/BI-001 '), 'https://www.gma.rocks/zinfo.php?ref=SP%2FBI-001');
    });

    test('every reference program is decided (link or deliberate null)', () {
      const withoutLink = {PoiCategory.bota};
      for (final c in PoiCategory.references) {
        final u = refPageUrl(c, const HamRef(ref: 'XX/YY-001', name: 'n', lat: 0, lon: 0));
        if (withoutLink.contains(c)) {
          expect(u, isNull, reason: c.id);
        } else {
          expect(u, isNotNull, reason: c.id);
          expect(u!.scheme, 'https', reason: c.id);
        }
      }
    });
  });

  group('mapLinkFor', () {
    test('geo: on the phone, OpenStreetMap on the web', () {
      expect(mapLinkFor(50.5, 21.25, 'SP/BI-001 Tarnica', web: false).toString(),
          'geo:50.5,21.25?q=50.5,21.25(SP%2FBI-001%20Tarnica)');
      expect(mapLinkFor(50.5, 21.25, 'x', web: true).toString(),
          'https://www.openstreetmap.org/?mlat=50.5&mlon=21.25#map=15/50.5/21.25');
    });
  });

  group('RefDetailSheet reference-page button', () {
    Future<void> pump(WidgetTester t, PoiCategory c, String ref) async {
      // Tall surface so the lazily built ListView lays out the action row.
      t.view.physicalSize = const Size(1080, 6000);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      final hit = PoiHit.ref(c, HamRef(ref: ref, name: 'Test', lat: 50, lon: 20), 50, 20);
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: RefDetailSheet(
            hit: hit,
            dayMode: true,
            position: null,
            speedUnit: SpeedUnit.metric,
            coordFormat: CoordFormat.degDec,
            locatorType: LocatorType.maidenhead,
          ),
        ),
      ));
    }

    testWidgets('shown when the program has a page', (t) async {
      await pump(t, PoiCategory.sota, 'SP/BI-001');
      expect(find.byKey(const ValueKey('refPageButton')), findsOneWidget);
      expect(find.text('Reference page'), findsOneWidget);
    });

    testWidgets('hidden when it has none', (t) async {
      await pump(t, PoiCategory.bota, 'B/9A-0001');
      expect(find.byKey(const ValueKey('refPageButton')), findsNothing);
      expect(find.text('Open in map'), findsOneWidget);
    });
  });
}
