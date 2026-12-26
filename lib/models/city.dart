/// A city / town (or, as [PortCity], a port) from the bundled lists.
///
/// Memory (2 GB phones, 2026-12-26): ~240 k towns load with the map, so a
/// town carries only its own fields (≈ 48 B per object on the phone instead
/// of ≈ 160 B with ~20 port fields that are always empty for a town). Port
/// fields are read through the same getters on every [City] — empty / 0 for
/// a town, overridden by [PortCity].
class City {
  final String name;
  final String country;
  final double lat;
  final double lon;

  // ── City enrichment (populated by fetch_cities.py) ──────────────────────
  /// GeoNames population estimate, 0 if unavailable.
  final int population;
  /// IANA timezone name, empty if unavailable (e.g. "Europe/Warsaw").
  final String timezone;

  const City({
    required this.name,
    required this.country,
    required this.lat,
    required this.lon,
    this.population = 0,
    this.timezone = '',
  });

  // ── Port basic fields (populated by fetch_ports.py) ─────────────────────
  /// GeoNames feature code: PRT / HBR / MRNA / LDNG / ANCH.
  String get portType => '';
  /// WPI harbour size: L / M / S / VS.
  String get harbourSize => '';
  /// Primary VHF working channel(s), semicolon-separated, e.g. "12;74".
  String get vhf => '';
  /// Port operations phone / harbour-master number.
  String get phone => '';
  /// ITU radio call sign.
  String get callSign => '';
  /// WPI world port number.
  String get wpiIndex => '';
  /// Pipe-separated facility flags, e.g. "FUEL_OIL|WATER|PROVISIONS".
  String get facilities => '';

  // ── Port navigation details (WPI columns, populated by fetch_ports.py) ──
  /// Harbour type: "Natural", "Coastal Breakwater", "River", etc.
  String get harborType => '';
  /// Primary harbour use: "Public", "Military", "Private", etc.
  String get harborUse => '';
  /// Shelter quality: E (Excellent) / G (Good) / F (Fair) / P (Poor).
  String get shelter => '';
  /// Mean tidal range in metres. 0 = unknown.
  double get tidalRangeM => 0.0;
  /// Navigable channel depth in metres. 0 = unknown.
  double get channelDepthM => 0.0;
  /// Maximum vessel length in metres. 0 = unknown.
  double get maxVesselLengthM => 0.0;
  /// Standard nautical chart number.
  String get chart => '';
  /// IMO NAVAREA designation, e.g. "VIII".
  String get navarea => '';
  /// Sailing directions / pilot book title.
  String get publication => '';
  /// URL to the sailing directions or NGA publication page.
  String get publicationLink => '';
  /// Pilotage status: "Compulsory", "Available", "Advisable", or combinations.
  String get pilotage => '';
  /// Comma-separated entry restrictions: Tide, Heavy Swell, Ice, Other.
  String get entryRestrictions => '';
  /// Whether this is a First Port of Entry (customs/immigration): "Y" or "N".
  String get firstPortEntry => '';

  bool get hasPortComms =>
      vhf.isNotEmpty || phone.isNotEmpty || callSign.isNotEmpty;

  bool get hasNavDetails =>
      harborType.isNotEmpty || shelter.isNotEmpty ||
      tidalRangeM > 0 || channelDepthM > 0 || publication.isNotEmpty;
}

/// A [City] with port details (the port list, and any row that has them).
class PortCity extends City {
  @override
  final String portType;
  @override
  final String harbourSize;
  @override
  final String vhf;
  @override
  final String phone;
  @override
  final String callSign;
  @override
  final String wpiIndex;
  @override
  final String facilities;
  @override
  final String harborType;
  @override
  final String harborUse;
  @override
  final String shelter;
  @override
  final double tidalRangeM;
  @override
  final double channelDepthM;
  @override
  final double maxVesselLengthM;
  @override
  final String chart;
  @override
  final String navarea;
  @override
  final String publication;
  @override
  final String publicationLink;
  @override
  final String pilotage;
  @override
  final String entryRestrictions;
  @override
  final String firstPortEntry;

  const PortCity({
    required super.name,
    required super.country,
    required super.lat,
    required super.lon,
    super.population,
    super.timezone,
    this.portType = '',
    this.harbourSize = '',
    this.vhf = '',
    this.phone = '',
    this.callSign = '',
    this.wpiIndex = '',
    this.facilities = '',
    this.harborType = '',
    this.harborUse = '',
    this.shelter = '',
    this.tidalRangeM = 0.0,
    this.channelDepthM = 0.0,
    this.maxVesselLengthM = 0.0,
    this.chart = '',
    this.navarea = '',
    this.publication = '',
    this.publicationLink = '',
    this.pilotage = '',
    this.entryRestrictions = '',
    this.firstPortEntry = '',
  });

  /// [PortCity] when any port field is set, else a plain [City] (a town
  /// row read with the port columns empty).
  static City of({
    required String name,
    required String country,
    required double lat,
    required double lon,
    int population = 0,
    String timezone = '',
    String portType = '',
    String harbourSize = '',
    String vhf = '',
    String phone = '',
    String callSign = '',
    String wpiIndex = '',
    String facilities = '',
    String harborType = '',
    String harborUse = '',
    String shelter = '',
    double tidalRangeM = 0.0,
    double channelDepthM = 0.0,
    double maxVesselLengthM = 0.0,
    String chart = '',
    String navarea = '',
    String publication = '',
    String publicationLink = '',
    String pilotage = '',
    String entryRestrictions = '',
    String firstPortEntry = '',
  }) {
    final port = portType.isNotEmpty || harbourSize.isNotEmpty || vhf.isNotEmpty || phone.isNotEmpty ||
        callSign.isNotEmpty || wpiIndex.isNotEmpty || facilities.isNotEmpty || harborType.isNotEmpty ||
        harborUse.isNotEmpty || shelter.isNotEmpty || tidalRangeM != 0 || channelDepthM != 0 ||
        maxVesselLengthM != 0 || chart.isNotEmpty || navarea.isNotEmpty || publication.isNotEmpty ||
        publicationLink.isNotEmpty || pilotage.isNotEmpty || entryRestrictions.isNotEmpty ||
        firstPortEntry.isNotEmpty;
    if (!port) {
      return City(name: name, country: country, lat: lat, lon: lon, population: population, timezone: timezone);
    }
    return PortCity(
      name: name, country: country, lat: lat, lon: lon, population: population, timezone: timezone,
      portType: portType, harbourSize: harbourSize, vhf: vhf, phone: phone, callSign: callSign,
      wpiIndex: wpiIndex, facilities: facilities, harborType: harborType, harborUse: harborUse,
      shelter: shelter, tidalRangeM: tidalRangeM, channelDepthM: channelDepthM,
      maxVesselLengthM: maxVesselLengthM, chart: chart, navarea: navarea, publication: publication,
      publicationLink: publicationLink, pilotage: pilotage, entryRestrictions: entryRestrictions,
      firstPortEntry: firstPortEntry,
    );
  }
}
