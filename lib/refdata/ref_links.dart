/// Public web page of ONE amateur-radio reference on its program's site (or the
/// community's standard site for it), for the "Reference page" button.
///
/// Pure Dart (no Flutter) — usable from `tool/` scripts and the web planner.
///
/// Every pattern below was verified on 2026-12-19 by fetching a real example
/// with curl and finding the reference's name in the response (or, for
/// single-page apps, the route in the app's JS bundle plus the backing API
/// returning the reference). A program gets `null` when no page that takes our
/// reference string exists — never an unverified guess.
///
/// | Program | Pattern (example) | Verified how |
/// |---|---|---|
/// | SOTA | sotadata.org.uk/en/summit/{assoc}/{code} (SP/BI-001) | SPA route `summit/:associationCode/:summitCode` in main.js; api-db2.sota.org.uk/api/summits/SP/BI-001 returns "Tarnica" |
/// | POTA | pota.app/park/{ref} (US-0001) | SPA route `/park/:id` (web history) in index.js; deep path serves the app (200); api.pota.app/park/US-0001 returns "Acadia" |
/// | WWFF | logsearch.wwff.co/directory/{ref lower-case} (SPFF-0001) | page title "SPFF-0001", body "Babiogorski National Park"; same URL wwff.co's own `?showRef=` handler builds |
/// | GMA, GIA, SBW, MOTA, WCA, ARLHS | gma.rocks/zinfo.php?ref={ref} | h1 shows the ref + name: SP/BI-001 Tarnica, SOI/PK-001 (GIA), DA/SX-001 Großer Lugstein, X33018 Petit Paquet, 3A-00001 FORT ANTOINE, FED-001 Alte Weser; an unknown ref shows "?" |
/// | WLOTA | gma.rocks/zinfo.php?ref={number} ("L 0504" → 504) | h1 "504 Albatross Island"; "L 0504"/"L-0504" are not found |
/// | ZLOTA | ontheair.nz/assets/{ref with / → _} (ZLH/HB-072 → ZLH_HB-072) | "Tarn Bivvy"; also ZLL_0367 Lake Ione, ZLI_WK-059 Motukakaho; the "/" form is 404 |
/// | IOTA | iota-world.org/islands-on-the-air/iota-groups-islands.html?filter[search]={ref} | search list filtered to AF-001 only ("Agalega"); the group page itself needs an internal id we don't store |
/// | LLOTA | llota.app/list/ref/{ref} (LLAR-0001) | page "Detalle de Referencia" reads the code from the path and loads /api/reference/{code}, which returns "Laguna del Diamante" |
/// | TOTA | rozhledny.eu/seznam/karta_rozhledny.php?ref={ref}&lang=en (HBR-2007) | title "Beobachtungsturm Chly Rhy Auen – tower card"; unknown ref → 404 |
/// | SiOTA | silosontheair.com/silo/{ref} (VK-ABN2) | body "Aberdeen" |
/// | HEMA | hema.org.uk/region.jsp?countryCode={cc}&regionCode={rc} (1B/HCY-001, DL/HBW-001) | region list containing "Fanós" / "Käferholz"; the summit page needs a summitKey we don't store, so this is the region's summit list |
/// | Playgrounds (OSM) | openstreetmap.org/{node\|way\|relation}/{id} ("w8599193" → /way/8599193) | 2026-12-20: /node/279000510 and /way/8599193 (Luxembourg) return 200 with the object's tags ("leisure playground") |
/// | BOTA | — (null) | wwbota.net has no per-bunker page or deep-link parameter (list/map pages read only `label`/`description`) |
library;

import '../models/ham_ref.dart';
import '../models/poi_category.dart';
import 'playgrounds.dart';

/// The program page for [ref], or null when the program has no verified
/// per-reference page (or the reference string doesn't have the expected shape).
Uri? refPageUrl(PoiCategory c, HamRef ref) => refPageUrlFor(c, ref.ref);

/// [refPageUrl] by reference string.
Uri? refPageUrlFor(PoiCategory c, String rawRef) {
  final r = rawRef.trim();
  if (r.isEmpty) return null;
  switch (c) {
    case PoiCategory.sota:
      final p = r.split('/');
      if (p.length != 2 || p.any((s) => s.isEmpty)) return null;
      return Uri(scheme: 'https', host: 'www.sotadata.org.uk', pathSegments: ['en', 'summit', ...p]);
    case PoiCategory.pota:
      return Uri(scheme: 'https', host: 'pota.app', pathSegments: ['park', r]);
    case PoiCategory.wwff:
      return Uri(scheme: 'https', host: 'logsearch.wwff.co', pathSegments: ['directory', r.toLowerCase()]);
    case PoiCategory.gma:
    case PoiCategory.gia:
    case PoiCategory.sbw:
    case PoiCategory.mota:
    case PoiCategory.wca:
    case PoiCategory.arlhs:
      return _gma(r);
    case PoiCategory.wlota:
      final m = RegExp(r'(\d+)\s*$').firstMatch(r);
      if (m == null) return null;
      return _gma(int.parse(m.group(1)!).toString());
    case PoiCategory.zlota:
      return Uri(scheme: 'https', host: 'ontheair.nz', pathSegments: ['assets', r.replaceAll('/', '_')]);
    case PoiCategory.iota:
      return Uri.https('www.iota-world.org', '/islands-on-the-air/iota-groups-islands.html',
          {'filter[search]': r});
    case PoiCategory.llota:
      return Uri(scheme: 'https', host: 'llota.app', pathSegments: ['list', 'ref', r]);
    case PoiCategory.tota:
      return Uri.https('www.rozhledny.eu', '/seznam/karta_rozhledny.php', {'ref': r, 'lang': 'en'});
    case PoiCategory.siota:
      return Uri(scheme: 'https', host: 'www.silosontheair.com', pathSegments: ['silo', r]);
    case PoiCategory.hema:
      // "{country}/{region}-{number}", e.g. "DL/HBW-001" → region list DL / HBW.
      final slash = r.indexOf('/');
      final dash = r.lastIndexOf('-');
      if (slash <= 0 || dash <= slash + 1) return null;
      return Uri.https('www.hema.org.uk', '/region.jsp',
          {'countryCode': r.substring(0, slash), 'regionCode': r.substring(slash + 1, dash)});
    case PoiCategory.playground:
      final p = Playground.parseRef(r);
      if (p == null) return null;
      return Uri(scheme: 'https', host: 'www.openstreetmap.org', pathSegments: [p.type.name, '${p.id}']);
    case PoiCategory.bota:
    case PoiCategory.cityLarge:
    case PoiCategory.cityRegional:
    case PoiCategory.cityLocal:
    case PoiCategory.port:
      return null;
  }
}

Uri _gma(String ref) => Uri.https('www.gma.rocks', '/zinfo.php', {'ref': ref});
