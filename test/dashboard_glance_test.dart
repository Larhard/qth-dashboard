import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show PictureRecorder;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/controllers/driving_mode.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/services/in_zone_service.dart';
import 'package:qth_dashboard/services/waypoint_service.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/theme/material_theme.dart';
import 'package:qth_dashboard/theme/palette.dart';
import 'package:qth_dashboard/utils/formatting.dart' show SpeedUnit;
import 'package:qth_dashboard/widgets/city_section.dart';
import 'package:qth_dashboard/widgets/compass_painters.dart';
import 'package:qth_dashboard/widgets/coords_section.dart';
import 'package:qth_dashboard/widgets/dashboard_layout.dart';
import 'package:qth_dashboard/widgets/dashboard_vm.dart';
import 'package:qth_dashboard/widgets/driving_layout_tile.dart';
import 'package:qth_dashboard/widgets/heading_section.dart';
import 'package:qth_dashboard/widgets/in_zone_badge.dart';
import 'package:qth_dashboard/widgets/reference_section.dart';
import 'package:qth_dashboard/widgets/rel_bearing_arrow.dart';
import 'package:qth_dashboard/widgets/waypoint_sections.dart';

import 'night_pixel_support.dart';

// S26 glance-and-go dashboard: the layout at every supported resolution
// (CONSTITUTION §3; the user's phone, Ulefone Armor Mini 20T Pro 720×1600 @
// 320 dpi = 360×800 dp, first), normal + driving emphasis, POI / nav / MOB;
// marker shapes per target type; night pure red; sunlight contrast; dial
// repaint containment; settings persistence.
//
// The harness mirrors HomeScreen._buildPortrait / _buildLandscape (fixed
// heading + coords, AdaptiveMiddle, fixed MOB) with the real section widgets.

const _lat = 50.08, _lon = 19.94;

Position _pos({double speed = 0, double course = 0}) => Position(
    latitude: _lat,
    longitude: _lon,
    timestamp: DateTime(2026),
    accuracy: 5,
    altitude: 250,
    altitudeAccuracy: 3,
    heading: course,
    headingAccuracy: 0,
    speed: speed,
    speedAccuracy: 0);

final _longCity = PoiHit.city(
    PoiCategory.port,
    const PortCity(
        name: 'Port of Szczecin-Świnoujście Very Long Harbour Name',
        country: 'PL',
        lat: 50.2,
        lon: 19.95,
        vhf: '12, 16',
        callSign: 'SZCZECIN TRAFFIC'),
    _lat,
    _lon);
final _ref = PoiHit.ref(
    PoiCategory.sota, const HamRef(ref: 'SP/BZ-005', name: 'Turbacz long summit name', lat: 49.54, lon: 20.11), _lat, _lon);

// The user's driving case for the second POI row: the town (first row) plus
// the nearest POTA park (second row), a nav waypoint and MOB.
final _town = PoiHit.city(
    PoiCategory.cityLocal, const City(name: 'Nowy Targ', country: 'PL', lat: 49.48, lon: 20.03), _lat, _lon);
final _pota = PoiHit.ref(PoiCategory.pota,
    const HamRef(ref: 'PL-0910', name: 'Gorczański Park Narodowy with a long name', lat: 49.55, lon: 20.15),
    _lat, _lon);

DashboardVm _vm(bool day, PoiHit? poi,
    {double speed = 0, double course = 0, double heading = 0, double? trk, DateTime? mobStaleSince,
    PoiHit? second}) {
  final pal = Palette.of(day);
  final cat = poi?.category ?? PoiCategory.cityLarge;
  final cat2 = second?.category;
  // As HomeScreen: the second row in its category's colours.
  final poi2 = pal.poi(cat2 ?? cat);
  return DashboardVm(
    dayMode: day,
    timeUtc: true,
    speedUnit: SpeedUnit.metric,
    locatorType: LocatorType.maidenhead,
    coordFormat: CoordFormat.degMinDec,
    gpsOnLock: false,
    pocketLockEnabled: false,
    holdTarget: null,
    clearProgress: 0,
    position: _pos(speed: speed, course: course),
    heading: heading,
    headingColor: pal.gps,
    secondaryHeadingColor: pal.gps,
    sourceLabel: 'GPS',
    headingValid: true,
    windRose: false,
    sourceAuto: true,
    trackBearing: trk,
    lastValidGpsHeading: null,
    compassNotifier: ValueNotifier(0),
    markers: [
      for (final (k, b, c) in [
        (MarkerKind.poi, 100.0, pal.poi(cat)),
        (MarkerKind.nav, 10.0, pal.nav),
        (MarkerKind.mob, 200.0, pal.emergency),
        if (second != null) (MarkerKind.poi2, 140.0, poi2),
      ])
        (bearingDeg: b, color: c, sizeScale: k.sizeScale, shape: k.shape),
    ],
    nearestPoi: poi,
    poiColor: pal.poi(cat),
    poiSubColor: pal.poiSub(cat),
    secondPoi: second,
    poi2Color: poi2,
    poi2SubColor: pal.poiSub(cat2 ?? cat),
    latStr: "50° 04.800' N",
    lonStr: "019° 56.400' E",
    locStr: 'JO90xb29',
    altMeters: 250,
    accuracyMeters: 5,
    gpsClockOffset: Duration.zero,
    gpsStaleSeconds: 0,
    mobStaleSince: mobStaleSince,
  );
}

final _actions = DashboardActions(
  toggleHeadingArrowMode: () {},
  toggleHeadingSource: () {},
  toggleCoordFormat: () {},
  toggleLocatorType: () {},
  toggleTimeZone: () {},
  cycleSpeedUnit: () {},
  cyclePoi: () {},
  toggleGpsLock: () {},
  togglePocketLock: () {},
  openWaypoints: () {},
  addMob: () {},
  copy: (_) {},
  showPoiDetails: (_) {},
  startClear: (_) {},
  cancelClear: () {},
);

Widget _poiSection(DashboardVm vm, PoiHit hit, CityVariant v,
        {bool emphasis = false, InZoneSummary inZone = InZoneSummary.none}) =>
    hit.isRef
        ? ReferenceSection(hit: hit, vm: vm, actions: _actions, variant: v, emphasis: emphasis, inZone: inZone)
        : CitySection(hit: hit, vm: vm, actions: _actions, variant: v, emphasis: emphasis);

/// Mirror of HomeScreen._secondPoiSection.
Widget _secondSection(DashboardVm vm, double scale, {CityVariant variant = CityVariant.second}) {
  final hit = vm.secondPoi!;
  return KeyedSubtree(
    key: const ValueKey('dashSecondPoi'),
    child: hit.isRef
        ? ReferenceSection(hit: hit, vm: vm, actions: _actions, variant: variant, secondary: true, compactScale: scale)
        : CitySection(hit: hit, vm: vm, actions: _actions, variant: variant, secondary: true, compactScale: scale),
  );
}

Widget _divider(Palette pal, double v) =>
    Padding(padding: EdgeInsets.symmetric(vertical: v), child: Divider(color: pal.divider, height: 1));

/// Mirror of HomeScreen._buildPortrait (not anchoring).
Widget _portrait(DashboardVm vm, {required bool driving, InZoneSummary inZone = InZoneSummary.none}) {
  final pal = Palette.of(vm.dayMode);
  final poi = vm.nearestPoi;
  final nav = WaypointService.instance.active;
  return DesignHeightFit(
    child: Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        HeadingSection(vm: vm, actions: _actions, landscape: false, driving: driving),
        _divider(pal, 10),
        CoordsSection(vm: vm, actions: _actions, landscape: false, quiet: driving),
        _divider(pal, 10),
        AdaptiveMiddle(
          plain: () => [
            if (poi != null) _poiSection(vm, poi, CityVariant.portrait, emphasis: driving, inZone: inZone),
            if (vm.secondPoi != null) ...[
              const SizedBox(height: 6),
              _secondSection(vm, driving ? 1.15 : 1),
            ],
            if (nav != null) ...[
              const SizedBox(height: 8),
              NavWaypointCard(vm: vm, actions: _actions, landscape: false, emphasis: driving),
            ],
          ],
        ),
        const SizedBox(height: 8),
        MobSection(vm: vm, actions: _actions, portrait: true),
      ]),
    ),
  );
}

/// Mirror of HomeScreen._buildLandscape (not anchoring).
Widget _landscape(DashboardVm vm, {required bool driving, InZoneSummary inZone = InZoneSummary.none}) {
  final pal = Palette.of(vm.dayMode);
  final poi = vm.nearestPoi;
  return Padding(
    padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
    child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Flexible(
        flex: 4,
        fit: FlexFit.tight,
        // As on the real screen: full size when it fits, shrinks uniformly
        // otherwise (large text scale, anchor banner).
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          AdaptiveMiddle(
            plain: () => [
              HeadingSection(vm: vm, actions: _actions, landscape: true, driving: driving),
              _divider(pal, 6),
              CoordsSection(vm: vm, actions: _actions, landscape: true, quiet: driving),
            ],
          ),
        ]),
      ),
      const SizedBox(width: 12),
      Flexible(
        flex: 6,
        fit: FlexFit.tight,
        child: Container(
          padding: const EdgeInsets.only(left: 14),
          decoration: BoxDecoration(border: Border(left: BorderSide(color: pal.divider))),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            AdaptiveMiddle(
              plain: () => [
                if (poi != null) ...[
                  _poiSection(vm, poi, CityVariant.landscape, emphasis: driving, inZone: inZone),
                  if (vm.secondPoi == null) _divider(pal, 6),
                ],
                if (vm.secondPoi != null) ...[
                  const SizedBox(height: 4),
                  _secondSection(vm, driving ? 0.95 : 0.85),
                  _divider(pal, 6),
                ],
                NavWaypointCard(vm: vm, actions: _actions, landscape: true, emphasis: driving),
              ],
            ),
            MobSection(vm: vm, actions: _actions, portrait: false),
          ]),
        ),
      ),
    ]),
  );
}

/// Usable logical size (status bar 24 dp + 3-button nav bar 48 dp removed by
/// the SafeArea), portrait and landscape.
const _screens = <(String, double, double)>[
  ('Ulefone 360×800 (user phone)', 360, 800),
  ('Pixel 6a 411×914', 411, 914),
  ('small 360×640', 360, 640),
  ('small 320×568', 320, 568),
];

Size _usable(double w, double h, bool landscape) =>
    landscape ? Size(h - 48, w - 24) : Size(w, h - 24 - 48);

bool _pureRedOrBlack(Color c) => c.g == 0 && c.b == 0;

/// Real Roboto (the Android font) from the Flutter SDK cache instead of the
/// square test glyphs, so text widths — what decides overflow — match the
/// phone. The test runner lives in <flutter>/bin/cache/artifacts/engine/<os>/.
Future<void> _loadRoboto() async {
  var dir = File(Platform.resolvedExecutable).parent;
  Directory? fonts;
  for (var i = 0; i < 4 && fonts == null; i++) {
    final d = Directory('${dir.path}/material_fonts');
    if (d.existsSync()) fonts = d;
    dir = dir.parent;
  }
  final root = Platform.environment['FLUTTER_ROOT'];
  fonts ??= root == null ? null : Directory('$root/bin/cache/artifacts/material_fonts');
  if (fonts == null || !fonts.existsSync()) fail('Roboto not found next to ${Platform.resolvedExecutable}');
  final loader = FontLoader('Roboto');
  for (final f in ['regular', 'medium', 'bold', 'black']) {
    final bytes = File('${fonts.path}/roboto-$f.ttf').readAsBytesSync();
    loader.addFont(Future.value(ByteData.view(bytes.buffer)));
  }
  await loader.load();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_glance_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  setUpAll(() async {
    await _loadRoboto();
    await GetStorage.init();
    WaypointService.instance.load();
  });

  void clearWaypoints() {
    final ws = WaypointService.instance;
    ws.clearEmergency();
    ws.deactivate();
  }

  Future<void> pump(WidgetTester t, Size size, Widget child) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    await t.pumpWidget(MaterialApp(home: Scaffold(backgroundColor: Colors.black, body: child)));
    await t.pump(const Duration(milliseconds: 400)); // eased rotation settles
  }

  group('layout: no overflow, fixed zones full size, MOB reachable', () {
    // Scenarios: (label, poi, nav, mob)
    final scenarios = <(String, PoiHit?, bool, bool, PoiHit?)>[
      ('town + POTA (2nd row) + nav + MOB card', _town, true, true, _pota),
      ('long port + SOTA (2nd row) + nav + MOB card', _longCity, true, true, _ref),
      ('SOTA ref + town (2nd row)', _ref, false, false, _town),
      ('long port + VHF', _longCity, false, false, null),
      ('SOTA ref', _ref, false, false, null),
      ('POI + nav', _longCity, true, false, null),
      ('POI + nav + MOB card', _longCity, true, true, null),
      ('MOB only', null, false, true, null),
      ('nothing', null, false, false, null),
    ];
    for (final (name, w, h) in _screens) {
      for (final landscape in [false, true]) {
        testWidgets('$name ${landscape ? 'landscape' : 'portrait'}', (t) async {
          addTearDown(t.view.reset);
          addTearDown(clearWaypoints);
          final size = _usable(w, h, landscape);
          for (final (label, poi, nav, mob, second) in scenarios) {
            clearWaypoints();
            final ws = WaypointService.instance;
            if (nav) ws.navigateTo('Nav target with a rather long name', 50.3, 20.2);
            if (mob) ws.addEmergency(50.079, 19.939);
            for (final driving in [false, true]) {
              for (final day in [true, false]) {
                final vm = _vm(day, poi, speed: driving ? 16.7 : 0, course: 10, second: second);
                await pump(t, size, landscape ? _landscape(vm, driving: driving) : _portrait(vm, driving: driving));
                final why = '$label driving=$driving day=$day';
                expect(t.takeException(), isNull, reason: why);
                if (second != null) {
                  // Every row stays on screen: the second row's distance and
                  // the nav card's are visible, above MOB.
                  // The name keeps room to be read (UI review: the one-line
                  // scaled row left 22 dp — "P…" — on the user's phone).
                  final nameW = t.getSize(find.byKey(const ValueKey('poi2Name'))).width;
                  final minName = landscape ? 70.0 : (size.width >= 360 ? 150.0 : 120.0);
                  if (size.height >= DesignHeightFit.portraitMinHeight || landscape) {
                    expect(nameW, greaterThanOrEqualTo(minName), reason: '$why name $nameW dp');
                  }
                  final d2 = t.getRect(find.byKey(const ValueKey('poi2Distance')));
                  expect(d2.right, lessThanOrEqualTo(size.width + 0.01), reason: why);
                  expect(d2.bottom, lessThanOrEqualTo(t.getRect(find.byType(MobSection)).top + 0.01), reason: why);
                  if (nav) expect(find.byType(NavWaypointCard), findsOneWidget, reason: why);
                }
                final mobRect = t.getRect(find.byType(MobSection));
                expect(mobRect.bottom, lessThanOrEqualTo(size.height + 0.01), reason: why);
                // Fixed zones keep full size on every screen at or above the
                // design height (below it the whole dashboard is scaled).
                if (landscape || size.height >= DesignHeightFit.portraitMinHeight) {
                  expect(t.getSize(find.byKey(const ValueKey('dashDial'))).width,
                      HeadingSection.dialSize(landscape: landscape), reason: why);
                }
              }
            }
          }
        });
      }
    }

    testWidgets('a reference code is never truncated (driving layout, 360 dp, text scale 1.0 / 1.3)', (t) async {
      // Regression: driving layout "Always" showed "PL-0910" as "PL-09…".
      addTearDown(t.view.reset);
      clearWaypoints();
      final pota = PoiHit.ref(PoiCategory.pota,
          const HamRef(ref: 'PL-0910', name: 'Bieszczady National Park', lat: 49.1, lon: 22.6), _lat, _lon);
      final pinned = InZoneSummary(pinned: [
        InZoneEntry('sota|SP/BZ-001', 'SP/BZ-001', InZoneStatus.inside, true, _ref),
      ]);
      for (final scale in [1.0, 1.3]) {
        for (final (v, w) in [(CityVariant.portrait, 320.0), (CityVariant.landscape, 300.0)]) {
          for (final zone in [InZoneSummary.none, const InZoneSummary(current: InZoneStatus.inside), pinned]) {
            for (final ref in [pota, _ref]) {
              final why = '${ref.ref!.ref} $v scale=$scale zone=$zone';
              final vm = _vm(true, ref, speed: 16.7);
              await pump(
                  t,
                  const Size(360, 800),
                  MediaQuery(
                    data: MediaQueryData(size: const Size(360, 800), textScaler: TextScaler.linear(scale)),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: SizedBox(
                          width: w,
                          child: ReferenceSection(
                              hit: ref, vm: vm, actions: _actions, variant: v, inZone: zone, emphasis: true)),
                    ),
                  ));
              expect(t.takeException(), isNull, reason: why);
              final code = find.text(ref.ref!.ref);
              expect(code, findsOneWidget, reason: why);
              final para = t.renderObject<RenderParagraph>(code);
              expect(para.didExceedMaxLines, isFalse, reason: why);
              final full = para.getMaxIntrinsicWidth(double.infinity);
              expect(para.size.width, greaterThanOrEqualTo(full - 0.5), reason: '$why: laid out whole');
              // Readable: drawn (text scale included) at least at the line's
              // minimum size (16 / 10 px); next to an in-zone badge, which
              // keeps half its width and leaves the code less room, ≥ 10 px.
              final px = t.getRect(code).height / para.size.height * para.text.style!.fontSize! * scale;
              final min = zone.isEmpty ? (v == CityVariant.portrait ? 16.0 : 10.0) : 10.0;
              expect(px, greaterThanOrEqualTo(min - 0.5), reason: '$why: drawn at $px px');
              if (!zone.isEmpty) expect(find.byType(InZoneBadge), findsOneWidget, reason: why);
            }
          }
        }
      }
    });

    testWidgets('emphasised rows never overflow (large text scale, real METRO row)', (t) async {
      // Regression: 360×800 emulator, Kraków / METRO / 2.2 km overflowed by 9 px.
      addTearDown(t.view.reset);
      clearWaypoints();
      final ws = WaypointService.instance;
      ws.navigateTo('Ojcow castle with a long name', 50.21, 19.83);
      addTearDown(clearWaypoints);
      final krakow = PoiHit.city(
          PoiCategory.cityLarge, const City(name: 'Kraków', country: 'Poland', lat: 50.06, lon: 19.94), _lat, _lon);
      for (final scale in [1.0, 1.3]) {
        for (final poi in [krakow, _longCity, _ref]) {
          for (final (w, v, landscape) in [(320.0, CityVariant.portrait, false), (300.0, CityVariant.landscape, true)]) {
            final vm = _vm(true, poi, speed: 16.7);
            await pump(
                t,
                const Size(800, 800),
                MediaQuery(
                  data: MediaQueryData(size: const Size(800, 800), textScaler: TextScaler.linear(scale)),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    SizedBox(width: w, child: _poiSection(vm, poi, v, emphasis: true)),
                    SizedBox(
                        width: w,
                        child: NavWaypointCard(vm: vm, actions: _actions, landscape: landscape, emphasis: true)),
                  ]),
                ));
            expect(t.takeException(), isNull, reason: '$poi $v scale=$scale');
          }
        }
      }
    });

    testWidgets('driving emphasis stays modest: arrow ×1.4, bigger distance, same layout', (t) async {
      addTearDown(t.view.reset);
      clearWaypoints();
      final size = _usable(360, 800, false);
      Future<(double, double)> measure(bool driving) async {
        await pump(t, size, _portrait(_vm(true, _longCity, speed: driving ? 16.7 : 0), driving: driving));
        final arrow = t.getSize(find.byType(RelBearingArrow).first).width;
        final dist = t.widget<Text>(find.byKey(const ValueKey('poiDistance'))).style!.fontSize!;
        return (arrow, dist);
      }

      final (a0, d0) = await measure(false);
      final (a1, d1) = await measure(true);
      expect(a0, 60);
      expect(a1 / a0, inInclusiveRange(1.2, 2.0), reason: 'not a screen-filling arrow');
      expect(d1, greaterThan(d0));
      expect(find.byType(CitySection), findsOneWidget);
    });
  });

  group('nearest POI is a reference: the distance row never overflows', () {
    // Same screens / orientations / text scales as the city regression in
    // home_screen_test (72d4140), with a reference as the nearest POI: long
    // code, 3-digit bearing, 4-digit distance and an altitude tail, normal and
    // driving layout, with and without the in-zone badge.
    final screens = <(String, Size, double)>[
      ('360x800dp', const Size(360, 800), 1),
      ('1600x720px@320dpi', const Size(720, 1600), 2),
    ];
    // With an altitude tail ("2499 m", ellipsises) and without (the row is
    // then rigid: bearing + distance only).
    PoiHit far(int altM) => PoiHit.ref(
        PoiCategory.sota,
        HamRef(ref: 'SP/BZ-005', name: 'Turbacz long summit name', lat: 49.0, lon: 18.0, altM: altM),
        _lat,
        _lon,
        distKm: 1234);
    for (final (name, portraitPx, dpr) in screens) {
      for (final landscape in [false, true]) {
        for (final scale in [1.0, 1.3]) {
          testWidgets('$name ${landscape ? 'landscape' : 'portrait'} ×$scale', (t) async {
            addTearDown(t.view.reset);
            addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
            clearWaypoints();
            final dp = portraitPx / dpr;
            final usable = _usable(dp.width, dp.height, landscape);
            t.view.physicalSize = usable * dpr;
            t.view.devicePixelRatio = dpr;
            t.platformDispatcher.textScaleFactorTestValue = scale;
            for (final hit in [far(2499), far(0)]) {
              for (final driving in [false, true]) {
                for (final zone in [InZoneSummary.none, const InZoneSummary(current: InZoneStatus.inside)]) {
                  final why = 'alt=${hit.ref!.altM} driving=$driving zone=${!zone.isEmpty}';
                  final vm = _vm(true, hit, speed: driving ? 16.7 : 0, course: 10);
                  final errors = <String>[];
                  final prevOnError = FlutterError.onError;
                  FlutterError.onError = (d) => errors.add(d.toString());
                  try {
                    await t.pumpWidget(MaterialApp(
                        home: Scaffold(
                            backgroundColor: Colors.black,
                            body: landscape
                                ? _landscape(vm, driving: driving, inZone: zone)
                                : _portrait(vm, driving: driving, inZone: zone))));
                    await t.pump(const Duration(milliseconds: 400));
                  } finally {
                    FlutterError.onError = prevOnError; // restore before expect: a failure reports cleanly
                  }
                  expect(MediaQuery.textScalerOf(t.element(find.byType(ReferenceSection))).scale(10), closeTo(10 * scale, 1e-9),
                      reason: why);
                  expect(find.text('1234 km'), findsOneWidget, reason: why);
                  expect(find.text('SP/BZ-005'), findsOneWidget, reason: why);
                  expect(find.byType(InZoneBadge), zone.isEmpty ? findsNothing : findsOneWidget, reason: why);
                  expect(errors, isEmpty, reason: why);
                }
              }
            }
          });
        }
      }
    }
  });

  group('compass-ring markers: a shape per target type', () {
    test('every target type has its own shape; MOB never passes for a waypoint (night: all red)', () {
      final shapes = [for (final k in MarkerKind.values) k.shape];
      expect(shapes.toSet(), hasLength(MarkerKind.values.length), reason: 'one shape per kind');
      expect(MarkerKind.nav.shape, MarkerShape.diamond);
      expect(MarkerKind.mob.shape, MarkerShape.triangle);
      expect(MarkerKind.nav.sizeScale, MarkerKind.mob.sizeScale);
      expect(MarkerKind.nav.sizeScale, greaterThan(MarkerKind.poi.sizeScale));
      expect(MarkerKind.poi.shape, MarkerShape.circle);
      // At night MOB is also the brightest red, the waypoint a dimmer one.
      final night = Palette.of(false);
      expect(night.emergency, isNot(night.nav));
      expect(night.emergency.r, greaterThan(night.nav.r));
      // The codes the native overlay knows (OverlayGeometry): never reordered.
      expect([for (final s in MarkerShape.values) s.index], [0, 1, 2, 3]);
      expect(MarkerShape.values.last, MarkerShape.triangle);
    });

    testWidgets('the MOB triangle carries a black "!" (paints; differs from the diamond)', (t) async {
      Future<List<int>> render(MarkerShape s) async {
        final rec = PictureRecorder();
        paintMarkerShape(Canvas(rec), const Offset(20, 20), 10, s, Paint()..color = kN0);
        final img = await rec.endRecording().toImage(40, 40);
        final bytes = (await img.toByteData())!.buffer.asUint8List();
        return bytes;
      }
      late List<int> tri, dia;
      await t.runAsync(() async {
        tri = await render(MarkerShape.triangle);
        dia = await render(MarkerShape.diamond);
      });
      int px(List<int> b, int x, int y) => b[(y * 40 + x) * 4]; // red channel
      expect(px(tri, 20, 17), lessThan(60), reason: 'the "!" bar is black inside the triangle');
      expect(px(dia, 20, 17), greaterThan(200), reason: 'the diamond is solid there');
      expect(px(tri, 20, 26), greaterThan(200), reason: 'triangle base filled');
      // MOB and waypoint the same size: equal filled area (± the "!").
      int area(List<int> b) => [for (var i = 0; i < b.length; i += 4) b[i]].where((v) => v > 128).length;
      expect(area(tri) / area(dia), inInclusiveRange(0.8, 1.05), reason: 'triangle area vs diamond');
    });

    group('markers at (nearly) the same bearing stay visible', () {
      BearingMarker mk(MarkerKind k, double deg) =>
          (bearingDeg: deg, color: Colors.red, sizeScale: k.sizeScale, shape: k.shape);
      Offset pos(PlacedMarker p) {
        final a = p.marker.bearingDeg * math.pi / 180;
        return Offset(math.sin(a) * p.radius, -math.cos(a) * p.radius);
      }

      for (final dial in [96.0, 84.0]) {
        final ringR = BearingRingPainter.ringRadius(dial);
        final r = BearingRingPainter.markerRadius(dial);
        final outline = math.max(2.0, dial * 0.028);
        final cases = <String, List<BearingMarker>>{
          'POI 182 + MOB 180 (the screenshot)': [mk(MarkerKind.poi, 182), mk(MarkerKind.mob, 180)],
          'POI 180 + nav 180': [mk(MarkerKind.poi, 180), mk(MarkerKind.nav, 180)],
          'across north: POI 1 + MOB 0': [mk(MarkerKind.poi, 1), mk(MarkerKind.mob, 0)],
          'nav 90 + POI 140 + POI2 40': [mk(MarkerKind.poi, 140), mk(MarkerKind.nav, 90), mk(MarkerKind.poi2, 40)],
          'nav 0 + MOB 3 (MOB wins the ring)': [mk(MarkerKind.nav, 0), mk(MarkerKind.mob, 3)],
        };
        cases.forEach((name, ms) {
          test('$name, dial $dial: exact directions, near the ring, recognisable, the top one on the ring', () {
            final placed = placeMarkers(ms, ringR, r, outline + 1);
            expect(placed.length, ms.length);
            expect(placed.last.marker.sizeScale, ms.map((m) => m.sizeScale).reduce(math.max),
                reason: 'most important painted last (on top)');
            expect(placed.last.radius, ringR, reason: 'top priority stays on the ring');
            final minR = ringR * markerMinRadiusShare;
            for (var i = 0; i < placed.length; i++) {
              expect(placed[i].radius, inInclusiveRange(minR - 1e-9, ringR),
                  reason: 'inward only, never nearer the centre than ${markerMinRadiusShare * 100}% of the ring '
                      '(user request 2026-12-26: the direction must stay readable)');
            }
            // Each marker (most important first) overlaps the ones placed
            // before it by at most markerOverlapShare, or — no room on its
            // bearing — sits at the innermost allowed radius.
            final order = placed.reversed.toList();
            for (var i = 1; i < order.length; i++) {
              final m = order[i];
              final ext = markerExtent(m.marker.shape, r * m.marker.sizeScale);
              var fits = true;
              for (final q in order.take(i)) {
                final need = (ext + markerExtent(q.marker.shape, r * q.marker.sizeScale)) * (1 - markerOverlapShare);
                if ((pos(m) - pos(q)).distance < need - 1e-9) fits = false;
              }
              if (!fits) expect(m.radius, closeTo(minR, 1e-9), reason: '${m.marker.shape}: no room → innermost');
            }
            expect([for (final p in placed) p.marker.bearingDeg]..sort(), [for (final m in ms) m.bearingDeg]..sort(),
                reason: 'directions are never changed');
          });
        });

        test('three at one bearing, dial $dial: no room for all — MOB on the ring on top, the rest inward', () {
          final ms = [mk(MarkerKind.poi, 180), mk(MarkerKind.nav, 180), mk(MarkerKind.mob, 180)];
          final placed = placeMarkers(ms, ringR, r, outline + 1);
          expect(placed.last.marker.shape, MarkerShape.triangle);
          expect(placed.last.radius, ringR);
          for (final p in placed.take(2)) {
            expect(p.radius, lessThan(ringR - 1));
            expect(p.marker.bearingDeg, 180, reason: 'direction unchanged');
          }
        });
      }

      test('markers far apart stay on the ring', () {
        final ms = [mk(MarkerKind.poi, 300), mk(MarkerKind.nav, 90), mk(MarkerKind.mob, 180)];
        for (final p in placeMarkers(ms, 36, 8, 3)) {
          expect(p.radius, 36);
        }
      });

      testWidgets('dial paints stacked markers without error', (t) async {
        final ms = [mk(MarkerKind.poi, 180), mk(MarkerKind.nav, 181), mk(MarkerKind.mob, 180)];
        await t.pumpWidget(Center(
            child: SizedBox.square(
                dimension: 96,
                child: CustomPaint(painter: BearingRingPainter(primaryHeading: 0, markers: ms, dayMode: false)))));
        expect(t.takeException(), isNull);
      });
    });

    test('markers are big enough to see at a glance', () {
      // 96 dp dial: POI ≥ 8 dp radius (16 dp across), MOB ≥ 11 dp.
      expect(BearingRingPainter.markerRadius(96), greaterThanOrEqualTo(8));
      expect(BearingRingPainter.markerRadius(96) * MarkerKind.mob.sizeScale, greaterThanOrEqualTo(11));
    });

    testWidgets('the same shape sits next to each row (POI circle, nav diamond, MOB triangle); both waypoints the same size', (t) async {
      addTearDown(t.view.reset);
      addTearDown(clearWaypoints);
      clearWaypoints();
      final ws = WaypointService.instance;
      ws.navigateTo('Hut', 50.3, 20.2);
      ws.addEmergency(50.079, 19.939);
      await pump(t, _usable(360, 800, false), _portrait(_vm(true, _longCity), driving: false));
      expect(t.takeException(), isNull);
      MarkerShape glyphIn(Type row) =>
          t.widget<MarkerGlyph>(find.descendant(of: find.byType(row), matching: find.byType(MarkerGlyph))).shape;
      expect(glyphIn(CitySection), MarkerShape.circle);
      expect(glyphIn(NavWaypointCard), MarkerShape.diamond);
      expect(glyphIn(MobSection), MarkerShape.triangle);
      // Both waypoints look the same size (user report 2026-12-26): glyph,
      // name, bearing and distance text, and the dial.
      Size glyphSize(Type row) =>
          t.getSize(find.descendant(of: find.byType(row), matching: find.byType(MarkerGlyph)));
      expect(glyphSize(NavWaypointCard), glyphSize(MobSection));
      List<double?> fonts(Type row) => [
            for (final w in t.widgetList<Text>(find.descendant(of: find.byType(row), matching: find.byType(Text))))
              if (w.key != const ValueKey('holdToClearHint')) w.style?.fontSize
          ];
      final navF = fonts(NavWaypointCard), mobF = fonts(MobSection);
      expect(mobF.sublist(0, 3), navF.sublist(0, 3), reason: 'name, bearing, distance sizes');
      Size dial(Type row) => t.getSize(find
          .descendant(of: find.byType(row), matching: find.byType(CustomPaint))
          .at(1)); // [0]: the hold-to-clear border
      expect(dial(NavWaypointCard), dial(MobSection));
    });

    test('the second POI row: a square, unlike the first row and the waypoints', () {
      expect(MarkerKind.poi2.shape, MarkerShape.square);
      for (final k in [MarkerKind.poi, MarkerKind.nav, MarkerKind.mob]) {
        expect(MarkerKind.poi2.shape, isNot(k.shape), reason: '$k');
      }
      expect(MarkerKind.poi2.sizeScale, MarkerKind.poi.sizeScale);
    });

    testWidgets('second row: square glyph + tag next to it; long-press cycles it, not the first row', (t) async {
      addTearDown(t.view.reset);
      clearWaypoints();
      var first = 0, second = 0;
      final actions = DashboardActions(
        toggleHeadingArrowMode: () {}, toggleHeadingSource: () {}, toggleCoordFormat: () {},
        toggleLocatorType: () {}, toggleTimeZone: () {}, cycleSpeedUnit: () {},
        cyclePoi: () => first++, cycleSecondPoi: () => second++,
        toggleGpsLock: () {}, togglePocketLock: () {}, openWaypoints: () {}, addMob: () {},
        copy: (_) {}, showPoiDetails: (_) {}, startClear: (_) {}, cancelClear: () {},
      );
      for (final hit in [_pota, _town]) {
        final vm = _vm(true, _ref, second: hit);
        await pump(t, _usable(360, 800, false), Column(children: [
          ReferenceSection(hit: _ref, vm: vm, actions: actions, variant: CityVariant.portrait),
          hit.isRef
              ? ReferenceSection(hit: hit, vm: vm, actions: actions, variant: CityVariant.second,
                  secondary: true, compactScale: 1.15)
              : CitySection(hit: hit, vm: vm, actions: actions, variant: CityVariant.second,
                  secondary: true, compactScale: 1.15),
        ]));
        expect(t.takeException(), isNull);
        final row = find.byType(hit.isRef ? ReferenceSection : CitySection).last;
        final glyph = t.widget<MarkerGlyph>(find.descendant(of: row, matching: find.byType(MarkerGlyph)));
        expect(glyph.shape, MarkerShape.square);
        expect(glyph.color, vm.poi2Color);
        expect(find.descendant(of: row, matching: find.text(hit.category.tag)), findsOneWidget);
        // Scaled: the arrow is 1.15 × the row's 40 dp.
        expect(t.getSize(find.descendant(of: row, matching: find.byType(RelBearingArrow))).width, closeTo(46, 0.5));
        await t.longPress(find.byKey(const ValueKey('poi2Distance')));
        await t.pump(const Duration(milliseconds: 400));
      }
      expect(second, 2);
      expect(first, 0);
    });
  });

  group('colours', () {
    testWidgets('night: every text and marker colour is pure red (or black)', (t) async {
      addTearDown(t.view.reset);
      addTearDown(clearWaypoints);
      final size = _usable(360, 800, false);
      final ws = WaypointService.instance;
      clearWaypoints();
      ws.navigateTo('Hut', 50.3, 20.2);
      ws.addEmergency(50.079, 19.939);
      for (final driving in [false, true]) {
        final vm = _vm(false, _ref, speed: driving ? 16.7 : 0, second: _town);
        await pump(t, size, _portrait(vm, driving: driving));
        expect(find.byKey(const ValueKey('dashSecondPoi')), findsOneWidget);
        final leaks = <String>[];
        for (final e in find.byType(Text).evaluate()) {
          final c = (e.widget as Text).style?.color;
          if (c != null && !_pureRedOrBlack(c)) leaks.add('text "${(e.widget as Text).data}" $c');
        }
        for (final e in find.byType(MarkerGlyph).evaluate()) {
          final c = (e.widget as MarkerGlyph).color;
          if (!_pureRedOrBlack(c)) leaks.add('glyph $c');
        }
        for (final m in vm.markers) {
          if (!_pureRedOrBlack(m.color)) leaks.add('marker ${m.shape} ${m.color}');
        }
        expect(leaks, isEmpty, reason: 'driving=$driving');
      }
      final n = Palette.of(false);
      expect(_pureRedOrBlack(n.dialRing) && _pureRedOrBlack(n.dialNorth), isTrue);
    });

    testWidgets('day: glance numbers stay sunlight-readable (contrast ≥ 4.5:1 on black)', (t) async {
      addTearDown(t.view.reset);
      clearWaypoints();
      double contrast(Color c) => (c.computeLuminance() + 0.05) / 0.05;
      for (final driving in [false, true]) {
        await pump(t, _usable(360, 800, false), _portrait(_vm(true, _ref, speed: 16.7), driving: driving));
        for (final key in ['poiDistance', 'dashSpeed', 'dashLat', 'dashTime']) {
          final c = t.widget<Text>(find.byKey(ValueKey(key))).style!.color!;
          expect(contrast(c), greaterThanOrEqualTo(4.5), reason: '$key driving=$driving');
        }
      }
      // "Subdued" secondary info: still ≥ 4.5:1 (it uses textTertiary).
      await pump(t, _usable(360, 800, false),
          CoordsSection(vm: _vm(true, _ref), actions: _actions, landscape: false, quiet: true));
      for (final key in ['dashLat', 'dashTime']) {
        expect(contrast(t.widget<Text>(find.byKey(ValueKey(key))).style!.color!), greaterThanOrEqualTo(4.5));
      }
    });
  });

  group('dial', () {
    test('north-up dial: heading changes alone do not repaint it; wind-rose does', () {
      final a = BearingRingPainter(primaryHeading: 0, markers: const [], dayMode: true);
      final b = BearingRingPainter(primaryHeading: 90, markers: const [], dayMode: true);
      expect(b.shouldRepaint(a), isFalse);
      final ra = BearingRingPainter(primaryHeading: 0, markers: const [], dayMode: true, windRoseMode: true);
      final rb = BearingRingPainter(primaryHeading: 90, markers: const [], dayMode: true, windRoseMode: true);
      expect(rb.shouldRepaint(ra), isTrue);
    });

    test('dial geometry: the arrow clears the letters on the ring', () {
      for (final s in [84.0, 96.0]) {
        final tip = BearingRingPainter.arrowSize(s) / 2 * 0.92;
        expect(tip, lessThanOrEqualTo(BearingRingPainter.ringRadius(s) - BearingRingPainter.northFontSize(s) * 0.55));
        expect(BearingRingPainter.northFontSize(s), greaterThanOrEqualTo(16), reason: 'N readable at a glance');
      }
    });
  });

  group('B1 audit: touch targets, MOB card, hints', () {
    testWidgets('POI ⓘ: a ≥ 48 dp target over the icon, every variant, same layout height', (t) async {
      addTearDown(t.view.reset);
      for (final poi in [_longCity, _ref]) {
        for (final (v, w) in [(CityVariant.portrait, 320.0), (CityVariant.landscape, 300.0), (CityVariant.compact, 320.0)]) {
          PoiHit? opened;
          final actions = DashboardActions(
            toggleHeadingArrowMode: () {}, toggleHeadingSource: () {}, toggleCoordFormat: () {},
            toggleLocatorType: () {}, toggleTimeZone: () {}, cycleSpeedUnit: () {}, cyclePoi: () {},
            toggleGpsLock: () {}, togglePocketLock: () {}, openWaypoints: () {}, addMob: () {},
            copy: (_) {}, showPoiDetails: (h) => opened = h, startClear: (_) {}, cancelClear: () {},
          );
          final vm = _vm(true, poi);
          final section = poi.isRef
              ? ReferenceSection(hit: poi, vm: vm, actions: actions, variant: v)
              : CitySection(hit: poi, vm: vm, actions: actions, variant: v);
          await pump(t, const Size(800, 600), Align(alignment: Alignment.topLeft, child: SizedBox(width: w, child: section)));
          final why = '${poi.label} $v';
          expect(t.takeException(), isNull, reason: why);
          final target = t.getRect(find.byKey(const ValueKey('poiInfoTarget')));
          final icon = t.getRect(find.byKey(const ValueKey('poiInfoIcon')));
          final sectionH = t.getSize(find.byType(section.runtimeType)).height;
          expect(target.width, greaterThanOrEqualTo(48), reason: why);
          expect(target.height, v == CityVariant.compact ? sectionH : greaterThanOrEqualTo(48), reason: why);
          expect(target.contains(icon.center), isTrue, reason: '$why: target covers the icon');
          // A tap well off the 24-28 dp glyph, inside the target, opens the details.
          await t.tapAt(Offset(target.left + 3, target.bottom - 3));
          expect(opened, same(poi), reason: why);
        }
      }
    });

    testWidgets('MOB card: stale position age shown (pure red at night), hold hint on MOB + nav', (t) async {
      addTearDown(t.view.reset);
      addTearDown(clearWaypoints);
      clearWaypoints();
      final ws = WaypointService.instance;
      ws.navigateTo('Hut', 50.3, 20.2);
      ws.addEmergency(50.079, 19.939);
      for (final day in [true, false]) {
        final vm = _vm(day, _longCity, mobStaleSince: DateTime.now().subtract(const Duration(seconds: 25)));
        await pump(t, _usable(360, 800, false), _portrait(vm, driving: false));
        expect(t.takeException(), isNull);
        final row = t.widget<Text>(find.byKey(const ValueKey('mobElapsed')));
        expect(row.data, matches(RegExp(r'^pos 2[5-9]s old · ')));
        if (!day) expect(_pureRedOrBlack(row.style!.color!), isTrue);
        expect(find.byKey(const ValueKey('holdToClearHint')), findsNWidgets(2), reason: 'MOB + nav cards');
      }
      // Fresh: just the elapsed time.
      await pump(t, _usable(360, 800, false), _portrait(_vm(true, _longCity), driving: false));
      expect(t.widget<Text>(find.byKey(const ValueKey('mobElapsed'))).data, isNot(contains('old')));
    });

    testWidgets('night MOB button: bright red on the dark card fill (≥ 4.5:1), pure red', (t) async {
      addTearDown(t.view.reset);
      clearWaypoints();
      await pump(t, _usable(360, 800, false), _portrait(_vm(false, null), driving: false));
      final style = t.widget<ElevatedButton>(find.byKey(const ValueKey('mobButton'))).style!;
      final fg = style.foregroundColor!.resolve({})!;
      final bg = style.backgroundColor!.resolve({})!;
      final side = style.side!.resolve({})!;
      double l(Color c) => c.computeLuminance() + 0.05;
      expect(l(fg) / l(bg), greaterThanOrEqualTo(4.5));
      for (final c in [fg, bg, side.color]) {
        expect(_pureRedOrBlack(c), isTrue, reason: '$c');
      }
    });

    // Pixel level (night_pixel_support.dart): the whole dashboard on the app's
    // night theme — every pixel pure red, no large kN0-level area — with the
    // MOB button, then with the POI + nav + MOB cards, portrait and landscape.
    testWidgets('night pixels: pure red, no glare (MOB button, MOB + nav cards)', (t) async {
      addTearDown(t.view.reset);
      addTearDown(clearWaypoints);
      await loadNightTestFonts();
      Future<void> check(String what, Size size, Widget child) async {
        t.view.physicalSize = size;
        t.view.devicePixelRatio = 1;
        await t.pumpWidget(MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: paletteTheme(Palette.of(false)),
            home: Scaffold(backgroundColor: Colors.black, body: child)));
        await t.pump(const Duration(milliseconds: 400));
        await expectNightSafe(t, what);
      }

      clearWaypoints();
      await check('dashboard: POI + MOB button', _usable(360, 800, false), _portrait(_vm(false, _ref), driving: false));
      final ws = WaypointService.instance;
      ws.navigateTo('Hut', 50.3, 20.2);
      ws.addEmergency(50.079, 19.939);
      await check('dashboard: POI + nav + MOB card', _usable(360, 800, false),
          _portrait(_vm(false, _longCity), driving: false));
      await check('dashboard: driving', _usable(360, 800, false),
          _portrait(_vm(false, _ref, speed: 16.7), driving: true));
      await check('dashboard: landscape', _usable(360, 800, true), _landscape(_vm(false, _longCity), driving: false));
    });
  });

  group('settings', () {
    testWidgets('driving layout + secondary info: chips set and persist the choice', (t) async {
      final store = <String, Object?>{};
      DrivingLayoutSetting.bind(read: () => store[DrivingLayoutSetting.key], write: (v) => store[DrivingLayoutSetting.key] = v);
      DrivingSecondarySetting.bind(
          read: () => store[DrivingSecondarySetting.key], write: (v) => store[DrivingSecondarySetting.key] = v);
      expect(DrivingLayoutSetting.pref.value, DrivingLayoutPref.auto);
      expect(DrivingSecondarySetting.pref.value, DrivingSecondary.normal, reason: 'default: no dimming');
      await t.pumpWidget(MaterialApp(home: Scaffold(body: ListView(children: const [DrivingLayoutTile(dayMode: true)]))));
      await t.tap(find.byKey(const ValueKey('drivingLayout_always')));
      await t.tap(find.byKey(const ValueKey('drivingSecondary_subdued')));
      await t.pump();
      expect(store[DrivingLayoutSetting.key], DrivingLayoutPref.always.index);
      expect(store[DrivingSecondarySetting.key], DrivingSecondary.subdued.index);
      // A fresh binding (app restart) reads them back.
      DrivingLayoutSetting.bind(read: () => store[DrivingLayoutSetting.key], write: (_) {});
      DrivingSecondarySetting.bind(read: () => store[DrivingSecondarySetting.key], write: (_) {});
      expect(DrivingLayoutSetting.pref.value, DrivingLayoutPref.always);
      expect(DrivingSecondarySetting.pref.value, DrivingSecondary.subdued);
    });
  });
}
