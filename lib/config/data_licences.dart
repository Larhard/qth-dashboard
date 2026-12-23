/// Licence and attribution notices for third-party DATA (cities, ports, ham
/// reference lists, map data and tiles) shown on the in-app licences page of
/// the phone app and the web planner. Pure Dart (no Flutter) — the
/// LicenseRegistry wiring is `services/data_licence_registry.dart`.
///
/// Package (code) licences are collected by Flutter automatically; only data
/// sources need an entry here.
library;

import 'ref_sources.dart';

/// One notice: the heading(s) it is listed under and its text.
class DataLicence {
  final List<String> packages;
  final String text;
  const DataLicence(this.packages, this.text);
}

/// Attribution of the Copernicus DEM, worded as the ESA licence requires.
/// Must match `defaults.attribution` in `scripts/offline_maps/regions.json`
/// (guarded by `test/data_licences_test.dart`).
const copernicusDemNotice =
    'Relief produced using Copernicus WorldDEM-30 © DLR e.V. 2010-2014 and '
    '© Airbus Defence and Space GmbH 2014-2018 provided under COPERNICUS by the '
    'European Union and ESA; all rights reserved';

/// GUGiK orthophoto citation required by the Geoportal regulations. Must match
/// `GugikOrtho.attribution` (guarded by the same test).
const gugikNotice = 'Źródło: Geoportal.gov.pl (GUGiK)';

/// Every data notice, in the order shown.
List<DataLicence> dataLicences() => [
      const DataLicence(['GeoNames city and harbour data'], '''
Creative Commons Attribution 4.0 International (CC BY 4.0)

Data provider: GeoNames — https://www.geonames.org
Files derived from this source:
  assets/cities.tsv
  assets/cities_precise.tsv  (generated locally)
  assets/cities_detailed.tsv (generated locally)
  portions of assets/ports.tsv (generated locally)

You are free to copy, redistribute, and adapt this data in any medium or
format for any purpose, even commercially, provided you give appropriate
credit to GeoNames, provide a link to the licence, and indicate whether
any changes were made.

Full licence text: https://creativecommons.org/licenses/by/4.0/legalcode
'''),
      const DataLicence(['NGA World Port Index (WPI)'], '''
United States Government Work — Public Domain

Data provider: National Geospatial-Intelligence Agency (NGA)
Publication 150 — World Port Index
Source: https://msi.nga.mil/Publications/WPI

This work was produced by an officer or employee of the United States
Government as part of their official duties and is not protected by
US copyright (17 U.S.C. § 105).

This designation does not automatically confer public-domain status
outside the United States; users in other jurisdictions should verify
their local law before redistribution.
'''),
      const DataLicence(['OpenStreetMap contributors'], '''
Open Database Licence 1.0 (ODbL)
© OpenStreetMap contributors — https://www.openstreetmap.org/copyright

OpenStreetMap data is used in three places:

1. Online map tiles (map layer "OpenStreetMap"), loaded from
   tile.openstreetmap.org only while the map is viewed, under the OSM
   Tile Usage Policy (cached with a size cap, refreshed per HTTP headers;
   never downloaded in bulk; only the area around the viewed tiles
   is fetched ahead — a 4-tile ring at the viewed zoom, 2 one zoom
   lower, 1 below that, at all lower zooms, never higher zooms —
   throttled), with the visible
   credit "© OpenStreetMap contributors".

2. Offline map files (raster MBTiles) rendered by this project from
   OpenStreetMap data (Geofabrik extracts, osmdata.openstreetmap.de water
   polygons). Each file carries its attribution in its metadata, shown on
   the map. The rendered images are a Produced Work under the ODbL.

3. assets/ports.tsv when generated with the --countries option of
   scripts/fetch_ports.py (inland marinas and harbours, retrieved via the
   Overpass API — https://overpass-api.de). That file is a Derived
   Database: whoever redistributes it must make it available under the
   ODbL 1.0 with the notice "Contains data © OpenStreetMap contributors
   (ODbL)".

The ODbL share-alike requirement applies to the DATABASE only. It does
not extend to the application source code (MIT licence) or to the
compiled app.

Full licence text: https://opendatacommons.org/licenses/odbl/1.0/
'''),
      const DataLicence(['OpenStreetMap playgrounds (POI data)'], '''
Open Database Licence 1.0 (ODbL)
Contains data © OpenStreetMap contributors (ODbL) —
https://www.openstreetmap.org/copyright

The playground points (OpenStreetMap leisure=playground: position, name,
access, age range, fee, wheelchair tags) are extracted by
tool/fetch_playgrounds.dart:
  assets/refs/playground.tsv  — the whole world, bundled in the app;
  playground-world.tsv.gz     — the same table as a downloadable POI pack
                                (newer data between app releases; regional
                                playground-<region>.tsv.gz packs are
                                optional, offline-map catalogue);
and, on an explicit tap, looked up online around the user's position via
public Overpass API instances (https://overpass-api.de, falling back to
https://overpass.private.coffee) — they receive a box around the user's
position — and cached on the device.

These files are a Derived Database of OpenStreetMap and are made available
under the ODbL 1.0 (share-alike): you may copy, distribute and adapt them
if you keep this notice and publish any adapted database under the ODbL.
The ODbL applies to the data only, not to the application.

Full licence text: https://opendatacommons.org/licenses/odbl/1.0/
'''),
      const DataLicence(['Natural Earth basemap'], '''
Public domain

Made with Natural Earth. Free vector and raster map data
@ naturalearthdata.com

The bundled world basemap (assets/basemap/: land, lakes, coastlines,
rivers, country borders at 1:110m, 1:50m and 1:10m) is built by
tool/fetch_basemap.dart from Natural Earth via
https://github.com/nvkelso/natural-earth-vector.
'''),
      const DataLicence(['OpenTopoMap tiles'], '''
Map style: © OpenTopoMap (CC BY-SA 3.0)
Map data: © OpenStreetMap contributors (ODbL)
Elevation: SRTM (NASA, public domain)

Online map layer "OpenTopoMap", loaded from tile.opentopomap.org only
while the map is viewed (cached with a size cap, refreshed per HTTP headers;
never downloaded in bulk; only the area around the viewed tiles is
fetched ahead — a 4-tile ring at the viewed zoom, 2 one zoom lower, 1
below that, at all lower zooms, never higher zooms — throttled).

https://opentopomap.org/about
Licence: https://creativecommons.org/licenses/by-sa/3.0/
'''),
      const DataLicence(['GUGiK orthophoto (Geoportal.gov.pl)'], '''
$gugikNotice

Polish aerial photo (orthophotomap, layer ORTOFOTOMAPA) from the WMTS
service of the Head Office of Geodesy and Cartography (Główny Urząd
Geodezji i Kartografii):
https://mapy.geoportal.gov.pl/wss/service/PZGIK/ORTO/WMTS/StandardResolution

Access constraints stated by the service: none ("brak ograniczeń"). The
Geoportal regulations require citing the source as above. Used as an
online layer while the map is viewed and, on the phone, for an explicit
download of a small area (capped number of tiles) into an offline map
file.
'''),
      const DataLicence(['Copernicus DEM (offline-map relief, summit activation zones)'], '''
$copernicusDemNotice.

Copernicus DEM GLO-30 / GLO-90, licence for the general public by ESA:
free use; this attribution notice is required.
https://dataspace.copernicus.eu/explore-data/data-collections/copernicus-contributing-missions/collections-description/COP-DEM

Used for hillshade and contour lines in the offline map files rendered
by this project (scripts/offline_maps/), and for the estimated summit
activation zones (SOTA, GMA, HEMA) bundled in assets/zones/
(tool/summit_zones/, docs/summit-zones.md).
'''),
      // Amateur-radio award program reference lists (assets/refs/*.tsv and
      // lists downloaded on demand from Settings).
      for (final e in refSources.entries)
        DataLicence(
          ['${e.key.label} reference list'],
          '${e.value.attribution}\n\n'
          'Source: ${e.value.partUrl ?? e.value.url}\n'
          'Program: ${e.value.homepage}\n\n'
          'Reference codes, names and positions are the property of the program '
          'and are reproduced for the convenience of its participants. The '
          "program's own lists and rules are authoritative.",
        ),
    ];
