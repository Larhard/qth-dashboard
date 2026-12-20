"""Topographic map style for the offline-map renderer (PyQGIS).

Builds a QGIS project from the prepared sources and saves it as project.qgz
(open it in QGIS desktop to tweak the style interactively).

Design rules:
- Hiking + sailing: forests, water, contours + hillshade, roads, tracks,
  paths, marked hiking trails (OSM route relations, drawn in their trail
  colour), peaks with elevations, huts, lighthouses, place names, borders.
- The phone recolours tiles to pure red at night (luminance → red), so every
  class must differ in LUMINANCE, not only in hue: land is near-white, forest
  and water are mid-light, contours/tracks mid-dark, roads have dark casings,
  paths/labels are dark with white halos.
- Sizes are in pixels at 96 dpi on 256 px tiles; zoom ranges are converted to
  scale denominators with [scale_for_zoom].
"""
import math

from qgis.core import (
    Qgis,
    QgsBilinearRasterResampler,
    QgsContrastEnhancement,
    QgsCoordinateReferenceSystem,
    QgsFeatureRequest,
    QgsFillSymbol,
    QgsLineSymbol,
    QgsMarkerSymbol,
    QgsPalLayerSettings,
    QgsProject,
    QgsProperty,
    QgsRasterLayer,
    QgsRuleBasedLabeling,
    QgsRuleBasedRenderer,
    QgsSimpleFillSymbolLayer,
    QgsSimpleLineSymbolLayer,
    QgsSimpleMarkerSymbolLayer,
    QgsSingleBandGrayRenderer,
    QgsTextBufferSettings,
    QgsTextFormat,
    QgsVectorLayer,
)
from qgis.PyQt.QtCore import Qt
from qgis.PyQt.QtGui import QColor, QFont, QPainter

PX = Qgis.RenderUnit.Pixels

# Scale denominator of zoom 0 for 256 px tiles at 96 dpi in EPSG:3857 units.
SCALE_Z0 = 2 * 20037508.342789244 / (256 / 96 * 0.0254)

BACKGROUND = '#f4f2ea'      # land
WATER = '#8fbbe0'
WATER_LINE = '#4f87bd'
FOREST = '#c3d8aa'
GRASS = '#e1eac7'
SCRUB = '#d2e0b8'
URBAN = '#e2dbd2'
ROCK = '#dcd7cf'
WETLAND = '#d3e5dc'
BUILDING = '#c8bcae'
BUILDING_LINE = '#9c8e7e'
CONTOUR = '#a87b52'
CASING = '#6f6f6f'
TRACK = '#7d5a2c'
PATH = '#2b1d10'
RAIL = '#4a4a4a'
BORDER = '#7b3294'
PARK = '#2e7d32'
PEAK = '#5b3416'
TEXT = '#1f1f1f'
HALO = '#ffffff'

# OSM trail colours (colour=* / osmc:symbol) → drawn colour, pixel offset so
# segments shared by several trails show side-by-side stripes.
TRAILS = {
    'red': ('#d22b2b', 0), 'blue': ('#1f56c8', 3), 'green': ('#18913a', -3),
    'yellow': ('#e0ad00', 6), 'black': ('#202020', -6),
}


def configure_qgis():
    """Call right after QgsApplication.initQgis() in every process.

    QGIS switches GeoPackages to WAL journaling when it opens them; inside
    Docker that makes every further connection to the same file fail with
    "unable to open database file". The sources are read-only, so turn WAL off.
    """
    from qgis.core import QgsSettings
    QgsSettings().setValue('qgis/walForSqlite3', False)


def scale_for_zoom(z):
    return SCALE_Z0 / (2 ** z)


def zrange(zmin, zmax=None):
    """(maximumScale, minimumScale) for a rule visible at zoom zmin..zmax."""
    lo = int(scale_for_zoom(zmin - 0.5))
    hi = 0 if zmax is None else int(scale_for_zoom(zmax + 0.5))
    return hi, lo


# ── symbol helpers ───────────────────────────────────────────────────────────

def line(color, width, dash=None, opacity=1.0, offset=0.0, cap=Qt.RoundCap):
    sl = QgsSimpleLineSymbolLayer(QColor(color), width)
    sl.setWidthUnit(PX)
    sl.setPenCapStyle(cap)
    sl.setPenJoinStyle(Qt.RoundJoin)
    if dash:
        sl.setUseCustomDashPattern(True)
        sl.setCustomDashVector(dash)
        sl.setCustomDashPatternUnit(PX)
        sl.setPenCapStyle(Qt.FlatCap)
    if offset:
        sl.setOffset(offset)
        sl.setOffsetUnit(PX)
    sym = QgsLineSymbol([sl])
    sym.setOpacity(opacity)
    return sym


def fill(color, stroke=None, stroke_width=0.5, opacity=1.0):
    sl = QgsSimpleFillSymbolLayer(QColor(color), Qt.SolidPattern,
                                  QColor(stroke or color), Qt.SolidLine if stroke else Qt.NoPen,
                                  stroke_width)
    sl.setStrokeWidthUnit(PX)
    sym = QgsFillSymbol([sl])
    sym.setOpacity(opacity)
    return sym


def outline(color, width, dash=None):
    """Polygon boundary only (borders, parks): a line symbol layer inside a fill symbol."""
    ln = QgsSimpleLineSymbolLayer(QColor(color), width)
    ln.setWidthUnit(PX)
    ln.setPenJoinStyle(Qt.RoundJoin)
    if dash:
        ln.setUseCustomDashPattern(True)
        ln.setCustomDashVector(dash)
        ln.setCustomDashPatternUnit(PX)
    return QgsFillSymbol([ln])


def marker(shape, size, color, stroke='#ffffff', stroke_width=0.8):
    sl = QgsSimpleMarkerSymbolLayer(shape, size)
    sl.setSizeUnit(PX)
    sl.setColor(QColor(color))
    sl.setStrokeColor(QColor(stroke))
    sl.setStrokeWidth(stroke_width)
    sl.setStrokeWidthUnit(PX)
    return QgsMarkerSymbol([sl])


def check_fields(layer, *exprs):
    """Fail on expressions that reference columns the layer doesn't have.

    QGIS evaluates an unknown column as NULL without any error, which once
    turned every Czech/Slovak trail purple ("osmc:symbol" vs osmc_symbol).
    """
    from qgis.core import QgsExpression
    names = set(layer.fields().names())
    for e in exprs:
        if not e:
            continue
        x = QgsExpression(e)
        if x.hasParserError():
            raise RuntimeError(f'{layer.name()}: bad expression {e!r}: {x.parserErrorString()}')
        missing = {c for c in x.referencedColumns() if c != QgsFeatureRequest.ALL_ATTRIBUTES} - names
        if missing:
            raise RuntimeError(f'{layer.name()}: expression {e!r} uses unknown column(s) {sorted(missing)}')


def rules(layer, items):
    """items: (symbol, zmin, zmax|None, filter)."""
    check_fields(layer, *(it[3] for it in items))
    root = QgsRuleBasedRenderer.Rule(None)
    for sym, zmin, zmax, flt in items:
        hi, lo = zrange(zmin, zmax)
        root.appendChild(QgsRuleBasedRenderer.Rule(sym, hi, lo, flt or ''))
    layer.setRenderer(QgsRuleBasedRenderer(root))


def text(size, color=TEXT, bold=False, italic=False, halo=1.6, family='DejaVu Sans'):
    fmt = QgsTextFormat()
    f = QFont(family)
    f.setBold(bold)
    f.setItalic(italic)
    fmt.setFont(f)
    fmt.setSize(size)
    fmt.setSizeUnit(PX)
    fmt.setColor(QColor(color))
    if halo:
        buf = QgsTextBufferSettings()
        buf.setEnabled(True)
        buf.setSize(halo)
        buf.setSizeUnit(PX)
        buf.setColor(QColor(HALO))
        fmt.setBuffer(buf)
    return fmt


def label(expr, fmt, placement, priority=5, priority_expr=None, dist=0.0, repeat=0.0):
    s = QgsPalLayerSettings()
    s.fieldName = expr
    s.isExpression = True
    s.setFormat(fmt)
    s.placement = placement
    s.priority = priority
    if dist:
        s.dist = dist
        s.distUnits = PX
    if repeat:
        s.repeatDistance = repeat
        s.repeatDistanceUnit = PX
    if placement == Qgis.LabelPlacement.OverPoint:
        s.quadOffset = Qgis.LabelQuadrantPosition.Below
        s.yOffset = 2
        s.offsetUnits = PX
    if placement not in (Qgis.LabelPlacement.OverPoint, Qgis.LabelPlacement.AroundPoint):
        # Lines/areas (roads, rivers, contours, parks, lakes) must not act as
        # label obstacles, or town and peak names in dense areas get dropped.
        s.obstacleSettings().setIsObstacle(False)
    if priority_expr:
        prop = getattr(QgsPalLayerSettings.Property, 'Priority', None) \
            if hasattr(QgsPalLayerSettings, 'Property') else QgsPalLayerSettings.Priority
        s.dataDefinedProperties().setProperty(prop, QgsProperty.fromExpression(priority_expr))
    return s


def labels(layer, items):
    """items: (settings, zmin, zmax|None, filter)."""
    check_fields(layer, *(it[3] for it in items), *(it[0].fieldName for it in items))
    root = QgsRuleBasedLabeling.Rule(None)
    for s, zmin, zmax, flt in items:
        hi, lo = zrange(zmin, zmax)
        root.appendChild(QgsRuleBasedLabeling.Rule(s, hi, lo, flt or ''))
    layer.setLabeling(QgsRuleBasedLabeling(root))
    layer.setLabelsEnabled(True)


# ── project ──────────────────────────────────────────────────────────────────

def build_project(path, src, cfg):
    proj = QgsProject.instance()
    proj.clear()
    proj.setCrs(QgsCoordinateReferenceSystem('EPSG:3857'))
    layers = []

    def vec(name, table, subset=None, gpkg=None):
        lyr = QgsVectorLayer(f'{gpkg or src["osm"]}|layername={table}', name, 'ogr')
        if not lyr.isValid():
            raise RuntimeError(f'invalid layer {name} ({table})')
        if subset:
            lyr.setSubsetString(subset)
        layers.append(lyr)
        return lyr

    # 1. sea
    if src.get('sea'):
        rules(vec('sea', 'sea', gpkg=src['sea']), [(fill(WATER), 0, None, None)])

    # 2. land cover
    lc = vec('landcover', 'multipolygons',
             "landuse IN ('forest','meadow','grass','residential','retail','commercial','industrial',"
             "'quarry','allotments','cemetery') OR natural IN ('wood','scrub','heath','grassland',"
             "'bare_rock','scree','wetland','beach','sand') OR leisure IN ('park')")
    rules(lc, [
        (fill(FOREST), 7, None, "landuse = 'forest' OR natural = 'wood'"),
        (fill(SCRUB), 11, None, "natural IN ('scrub','heath')"),
        (fill(GRASS), 11, None, "landuse IN ('meadow','grass') OR natural = 'grassland' OR leisure = 'park'"),
        (fill(URBAN), 9, None, "landuse IN ('residential','retail','commercial','industrial','allotments',"
                               "'cemetery','quarry')"),
        (fill(ROCK), 11, None, "natural IN ('bare_rock','scree')"),
        (fill('#efe6c4'), 11, None, "natural IN ('beach','sand')"),
        (fill(WETLAND), 11, None, "natural = 'wetland'"),
    ])

    # 3. hillshade (multiply, flat ground stays white)
    if src.get('hillshade'):
        hs = QgsRasterLayer(src['hillshade'], 'hillshade')
        if not hs.isValid():
            raise RuntimeError('invalid hillshade raster')
        r = QgsSingleBandGrayRenderer(hs.dataProvider(), 1)
        ce = QgsContrastEnhancement(Qgis.DataType.Byte)
        ce.setContrastEnhancementAlgorithm(QgsContrastEnhancement.ContrastEnhancementAlgorithm.StretchAndClipToMinimumMaximum)
        ce.setMinimumValue(25)
        ce.setMaximumValue(190)
        r.setContrastEnhancement(ce)
        r.setOpacity(0.45)
        hs.setRenderer(r)
        hs.resampleFilter().setZoomedInResampler(QgsBilinearRasterResampler())
        hs.resampleFilter().setZoomedOutResampler(QgsBilinearRasterResampler())
        hs.setBlendMode(QPainter.CompositionMode_Multiply)
        layers.append(hs)

    # 4. water areas
    wa = vec('water', 'multipolygons',
             "natural = 'water' OR water IS NOT NULL OR waterway = 'riverbank' OR landuse IN ('reservoir','basin')")
    rules(wa, [
        (fill(WATER), 6, 9, '$area > 4000000'),
        (fill(WATER), 10, 12, '$area > 20000'),
        (fill(WATER, WATER_LINE, 0.5), 13, None, None),
    ])

    # 5. contours (index every 5 intervals or 50 m at mid zoom)
    if src.get('contours'):
        iv = src['contourInterval']
        idx = max(iv * 5, 50)
        # elev > 0: the DEM is a surface model, so sea/harbour noise around 0 m
        # would draw rings of "0" contours offshore.
        ct = vec('contours', 'contours', '"elev" > 0', gpkg=src['contours'])
        rules(ct, [
            (line(CONTOUR, 0.9, opacity=0.8), 12, 13, f'"elev" % {idx} = 0'),
            (line(CONTOUR, 0.55, opacity=0.75), 14, None, f'"elev" % {idx} <> 0'),
            (line(CONTOUR, 1.1, opacity=0.9), 14, None, f'"elev" % {idx} = 0'),
        ])
        labels(ct, [(label('round("elev")', text(9, CONTOUR, halo=1.2), Qgis.LabelPlacement.Curved,
                           priority=1, repeat=220), 14, None, f'"elev" % {idx} = 0')])

    # 6. waterways
    ww = vec('waterways', 'lines', "waterway IN ('river','canal','stream','ditch','drain') OR natural = 'coastline'")
    rules(ww, [
        (line(WATER_LINE, 0.8), 8, 10, "waterway = 'river'"),
        (line(WATER_LINE, 1.6), 11, 13, "waterway IN ('river','canal')"),
        (line(WATER_LINE, 2.6), 14, None, "waterway IN ('river','canal')"),
        (line(WATER_LINE, 0.8), 13, 14, "waterway = 'stream'"),
        (line(WATER_LINE, 1.1), 15, None, "waterway = 'stream'"),
        (line(WATER_LINE, 0.6), 15, None, "waterway IN ('ditch','drain')"),
        (line(WATER_LINE, 0.8), 8, None, "natural = 'coastline'"),
    ])
    labels(ww, [(label('"name"', text(10, '#1d4f8c', italic=True, halo=1.2), Qgis.LabelPlacement.Curved,
                       priority=3, repeat=300), 12, None, "waterway IN ('river','canal') AND name IS NOT NULL")])

    # 7. protected areas, buildings, piers
    pa = vec('protected', 'multipolygons', "boundary IN ('national_park','protected_area') OR leisure = 'nature_reserve'")
    rules(pa, [(outline(PARK, 1.4, dash=[6, 3]), 9, None, "boundary = 'national_park'"),
               (outline(PARK, 0.9, dash=[3, 3]), 12, None, "boundary <> 'national_park' OR boundary IS NULL")])
    labels(pa, [(label('"name"', text(11, PARK, italic=True), Qgis.LabelPlacement.Horizontal, priority=2),
                 10, None, "boundary = 'national_park' AND name IS NOT NULL")])
    bld = vec('buildings', 'multipolygons', 'building IS NOT NULL')
    rules(bld, [(fill(BUILDING, BUILDING_LINE, 0.5), 14, None, None)])
    pier = vec('piers', 'lines', "man_made IN ('pier','breakwater','groyne')")
    rules(pier, [(line('#7a7a7a', 2.0, cap=Qt.FlatCap), 13, None, None)])

    # 8. roads: casings then fills (two layers so junctions merge cleanly)
    road_sql = ("highway IN ('motorway','motorway_link','trunk','trunk_link','primary','primary_link',"
                "'secondary','secondary_link','tertiary','tertiary_link','unclassified','residential',"
                "'living_street','service','road')")
    major = "highway IN ('motorway','motorway_link','trunk','trunk_link')"
    prim = "highway IN ('primary','primary_link')"
    sec = "highway IN ('secondary','secondary_link')"
    ter = "highway IN ('tertiary','tertiary_link')"
    minor = "highway IN ('unclassified','residential','living_street','road')"
    svc = "highway = 'service'"
    cas = vec('road-casing', 'lines', road_sql)
    rules(cas, [
        (line(CASING, 3.6), 10, 12, major), (line(CASING, 6.0), 13, None, major),
        (line(CASING, 3.0), 11, 12, prim), (line(CASING, 5.4), 13, None, prim),
        (line(CASING, 2.8), 12, 13, sec), (line(CASING, 5.0), 14, None, sec),
        (line(CASING, 2.4), 11, 12, ter), (line(CASING, 4.2), 13, None, ter),
        (line(CASING, 2.2), 12, 13, minor), (line(CASING, 3.6), 14, None, minor),
        (line(CASING, 2.2), 14, None, svc),
    ])
    rd = vec('road-fill', 'lines', road_sql)
    rules(rd, [
        (line('#e07b39', 1.4), 6, 9, major), (line('#f09a5a', 2.6), 10, 12, major),
        (line('#f09a5a', 4.6), 13, None, major),
        (line('#e8a33d', 1.1), 8, 10, prim), (line('#f5c05f', 2.0), 11, 12, prim),
        (line('#f5c05f', 4.0), 13, None, prim),
        (line('#e8c85a', 0.9), 9, 11, sec), (line('#f8df8c', 1.8), 12, 13, sec),
        (line('#f8df8c', 3.6), 14, None, sec),
        (line('#ffffff', 1.4), 11, 12, ter), (line('#ffffff', 3.0), 13, None, ter),
        (line('#ffffff', 1.3), 12, 13, minor), (line('#ffffff', 2.6), 14, None, minor),
        (line('#ffffff', 1.2), 14, None, svc),
    ])
    labels(rd, [(label('"name"', text(10), Qgis.LabelPlacement.Curved, priority=3, repeat=400),
                 15, None, f"({minor} OR {ter} OR {sec} OR {prim}) AND name IS NOT NULL")])

    # 9. tracks and paths (sac_scale ≥ demanding → dotted)
    tp = vec('tracks-paths', 'lines', "highway IN ('track','path','footway','bridleway','steps','cycleway')")
    hard = "coalesce(sac_scale, '') IN ('demanding_mountain_hiking','alpine_hiking','demanding_alpine_hiking','difficult_alpine_hiking')"
    rules(tp, [
        (line(TRACK, 1.0, dash=[4, 2]), 12, 13, "highway = 'track'"),
        (line(TRACK, 1.5, dash=[5, 2]), 14, None, "highway = 'track'"),
        (line(PATH, 1.0, dash=[3, 2]), 13, None, f"highway IN ('path','footway','bridleway') AND NOT ({hard})"),
        (line(PATH, 1.1, dash=[1, 2.5]), 13, None, f"highway IN ('path','footway','bridleway') AND {hard}"),
        (line(PATH, 2.2, dash=[1, 1.2]), 15, None, "highway = 'steps'"),
        (line('#1f56c8', 0.9, dash=[3, 2]), 14, None, "highway = 'cycleway'"),
    ])

    # 10. marked hiking trails (route relations), under-laid colour bands
    tr = vec('hiking-trails', 'multilinestrings', "route IN ('hiking','foot')")
    # OGR launders the tag key osmc:symbol to the column osmc_symbol.
    col = "lower(coalesce(\"colour\", regexp_substr(\"osmc_symbol\", '^([a-z]+)')))"
    trail_rules = []
    for name, (color, off) in TRAILS.items():
        trail_rules.append((line(color, 2.4, opacity=0.75, offset=off * 0.7), 11, 13, f"{col} = '{name}'"))
        trail_rules.append((line(color, 3.0, opacity=0.75, offset=off), 14, None, f"{col} = '{name}'"))
    known = ','.join(f"'{n}'" for n in TRAILS)
    trail_rules.append((line('#a040a0', 2.4, opacity=0.6), 11, None, f"{col} IS NULL OR {col} NOT IN ({known})"))
    rules(tr, trail_rules)

    # 11. railways, aerialways
    rl = vec('railways', 'lines', "railway IN ('rail','narrow_gauge','light_rail') AND (tunnel IS NULL OR tunnel = 'no')")
    rules(rl, [(line(RAIL, 1.2), 8, 11, None), (line(RAIL, 2.2), 12, None, None)])
    rd2 = vec('railways-dash', 'lines', "railway IN ('rail','narrow_gauge') AND (tunnel IS NULL OR tunnel = 'no')")
    rules(rd2, [(line('#ffffff', 1.0, dash=[5, 5]), 12, None, None)])
    aw = vec('aerialways', 'lines', "aerialway IN ('cable_car','gondola','chair_lift','mixed_lift','drag_lift','t-bar')")
    rules(aw, [(line('#202020', 1.0), 12, None, None)])
    labels(aw, [(label('"name"', text(9), Qgis.LabelPlacement.Line, priority=2), 14, None, 'name IS NOT NULL')])

    # 12. country borders
    bd = vec('borders', 'multipolygons', "boundary = 'administrative' AND admin_level = '2'")
    rules(bd, [(outline(BORDER, 1.6, dash=[8, 3, 2, 3]), 5, 9, None),
               (outline(BORDER, 2.2, dash=[10, 4, 2, 4]), 10, None, None)])

    # 13. points: peaks, passes, huts, lighthouses
    pts = vec('points', 'points',
              "natural IN ('peak','saddle','volcano') OR mountain_pass = 'yes' OR tourism IN ('alpine_hut','wilderness_hut') "
              "OR amenity = 'shelter' OR man_made = 'lighthouse' OR leisure = 'marina'")
    ele = "to_real(regexp_substr(\"ele\", '^([0-9]+(\\\\.[0-9]+)?)'))"
    rules(pts, [
        (marker(Qgis.MarkerShape.Triangle, 7, PEAK), 12, None, "natural IN ('peak','volcano')"),
        (marker(Qgis.MarkerShape.Triangle, 6, PEAK), 10, 11, f"natural IN ('peak','volcano') AND {ele} >= 1200"),
        (marker(Qgis.MarkerShape.Diamond, 6, PEAK), 13, None, "natural = 'saddle' OR mountain_pass = 'yes'"),
        (marker(Qgis.MarkerShape.Square, 7, '#b03a1a'), 12, None,
         "tourism IN ('alpine_hut','wilderness_hut') OR amenity = 'shelter'"),
        (marker(Qgis.MarkerShape.Star, 10, '#c8102e', stroke='#000000'), 9, None, "man_made = 'lighthouse'"),
        (marker(Qgis.MarkerShape.Circle, 6, '#1f56c8'), 12, None, "leisure = 'marina'"),
    ])
    peak_label = f"\"name\" || if({ele} IS NOT NULL, '\\n' || round({ele}), '')"
    peak_noname = f"round({ele})"
    labels(pts, [
        (label(peak_label, text(10, PEAK, bold=True), Qgis.LabelPlacement.AroundPoint, 6,
               f"min(10, coalesce({ele}, 0) / 250)", dist=2),
         12, None, "natural IN ('peak','volcano') AND name IS NOT NULL"),
        (label(peak_noname, text(9, PEAK), Qgis.LabelPlacement.AroundPoint, 3, dist=2),
         14, None, f"natural IN ('peak','volcano') AND name IS NULL AND {ele} IS NOT NULL"),
        (label(peak_label, text(10, PEAK, bold=True), Qgis.LabelPlacement.AroundPoint, 6,
               f"min(10, coalesce({ele}, 0) / 250)", dist=2),
         10, 11, f"natural IN ('peak','volcano') AND name IS NOT NULL AND {ele} >= 1200"),
        (label('"name"', text(9, PEAK, italic=True), Qgis.LabelPlacement.AroundPoint, 3, dist=2),
         14, None, "(natural = 'saddle' OR mountain_pass = 'yes') AND name IS NOT NULL"),
        (label('"name"', text(9, '#b03a1a', bold=True), Qgis.LabelPlacement.AroundPoint, 5, dist=2),
         13, None, "(tourism IN ('alpine_hut','wilderness_hut') OR amenity = 'shelter') AND name IS NOT NULL"),
        (label('"name"', text(10, '#1d4f8c', bold=True), Qgis.LabelPlacement.AroundPoint, 5, dist=2),
         12, None, "(man_made = 'lighthouse' OR leisure = 'marina') AND name IS NOT NULL"),
    ])

    # 14. lake / sea-area names, place names (top)
    labels(wa, [(label('"name"', text(10, '#1d4f8c', italic=True, halo=1.2), Qgis.LabelPlacement.Horizontal,
                       priority=2), 13, None, 'name IS NOT NULL AND $area > 50000')])
    pl = vec('places', 'points', "place IN ('city','town','village','hamlet','suburb','locality','island')")
    # Labels only. QGIS labels only features its renderer draws, so draw an
    # invisible marker (an empty renderer would drop the labels too).
    hidden = marker(Qgis.MarkerShape.Circle, 1, '#000000')
    hidden.setOpacity(0)
    rules(pl, [(hidden, 5, None, None)])
    pop = 'coalesce(to_int("population"), 0)'
    labels(pl, [
        (label('"name"', text(14, bold=True, halo=2), Qgis.LabelPlacement.OverPoint, 10), 5, 8,
         f"place = 'city' AND {pop} >= 100000"),
        (label('"name"', text(15, bold=True, halo=2), Qgis.LabelPlacement.OverPoint, 10), 9, None, "place = 'city'"),
        (label('"name"', text(12, bold=True, halo=2), Qgis.LabelPlacement.OverPoint, 9), 8, 9, "place = 'town'"),
        (label('"name"', text(13, bold=True, halo=2), Qgis.LabelPlacement.OverPoint, 9), 10, None, "place = 'town'"),
        (label('"name"', text(11, halo=1.8), Qgis.LabelPlacement.OverPoint, 8), 11, None, "place = 'village'"),
        (label('"name"', text(10, halo=1.6), Qgis.LabelPlacement.OverPoint, 6), 13, None, "place IN ('hamlet','suburb')"),
        (label('"name"', text(10, '#444444', italic=True, halo=1.6), Qgis.LabelPlacement.OverPoint, 4), 14, None,
         "place = 'locality'"),
        (label('"name"', text(11, '#1d4f8c', italic=True, halo=1.6), Qgis.LabelPlacement.OverPoint, 7), 10, None,
         "place = 'island'"),
    ])

    # layer order: first added = bottom
    for lyr in layers:
        proj.addMapLayer(lyr, False)
    root = proj.layerTreeRoot()
    for lyr in reversed(layers):
        root.addLayer(lyr)
    proj.setTitle(cfg.get('name', 'offline map'))
    if not proj.write(path):
        raise RuntimeError(f'cannot write {path}')
    return path


if __name__ == '__main__':
    print(f'zoom → scale: {[round(scale_for_zoom(z)) for z in range(5, 16)]}; '
          f'1 deg ≈ {math.pi / 180 * 6378137:.0f} m')
