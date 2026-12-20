/// Registers the third-party DATA notices ([dataLicences]) with Flutter's
/// LicenseRegistry, so they appear next to the package licences on the
/// licences page (`showLicensePage`). Web-safe: call it once at start-up from
/// BOTH entry points — `main.dart` (phone) and `main_planner.dart` (planner).
///
/// This reproduces the notices required by CC BY 4.0 (GeoNames), ODbL
/// (OpenStreetMap), CC BY-SA (OpenTopoMap), the Copernicus DEM licence, the
/// Geoportal regulations (GUGiK) and the ham-program credits.
library;

import 'package:flutter/foundation.dart' show LicenseEntryWithLineBreaks, LicenseRegistry;

import '../config/data_licences.dart';

bool _registered = false;

/// Idempotent: a second call (hot restart, tests) adds nothing.
void registerDataLicences() {
  if (_registered) return;
  _registered = true;
  LicenseRegistry.addLicense(() async* {
    for (final l in dataLicences()) {
      yield LicenseEntryWithLineBreaks(l.packages, l.text);
    }
  });
}
