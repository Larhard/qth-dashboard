package com.elgassia.qthdashboard

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.view.View
import com.elgassia.qthdashboard.OverlayGeometry as G
import kotlin.math.abs
import kotlin.math.asin
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.sin

/**
 * Compact always-on-top compass, drawn natively to MIRROR the dashboard dial
 * (`BearingRingPainter` + `ArrowWidget`, lib/widgets/compass_painters.dart):
 * the thick ring with N / E / S / W knocked out of it, intercardinal ticks,
 * shaped target markers (POI circle, second POI square, waypoint diamond, MOB
 * triangle) with a black outline, at their exact bearings (moved inward when they
 * overlap); arrow mode shows the heading arrows (secondary dimmed), wind-rose
 * mode rotates the dial under a fixed index with the secondary-heading dash.
 *
 * Layout (≈ 236 dp wide):
 *   [ dial ]  087°
 *             ● <name …>      123°  4.2 km
 *             ■ <name …>       98°  12 km
 *
 * Each text line starts with its marker's shape, so line ↔ ring marker reads
 * at night (when every colour is red). All colours arrive from Dart (the
 * palette and its pure-red night rule stay authoritative); black — valid at
 * night — is the only colour drawn here.
 */
@SuppressLint("ViewConstructor")
class OverlayView(context: Context) : View(context) {

    private val d = resources.displayMetrics.density
    private fun dp(v: Float) = v * d

    // ── Data (set on the main thread, then invalidate) ─────────────────────────
    @Volatile var heading = 0f
    // Until the app's first frame: "---" and no arrow (not a believable 0°).
    @Volatile var headingValid = false
    @Volatile var windRose = false
    /** No GPS fix for a while: distances dimmed, "GPS?" by the heading. */
    @Volatile var gpsStale = false
    @Volatile var secondaryBearing = Float.NaN
    // Fallbacks until Dart pushes its Palette colours (CONSTITUTION §4: they must
    // obey the night pure-red rule, G = B = 0): the kN1 / kN2 / kN0 ramp values.
    @Volatile var primaryColor = 0xFFCC0000.toInt()
    @Volatile var secondaryColor = 0xFF9A0000.toInt()
    @Volatile var northColor = 0xFFFF0000.toInt()
    @Volatile var ringColor = 0xFF9A0000.toInt()
    @Volatile var bgColor = 0xFF000000.toInt()
    /** Heading number fallback and the wind-rose index (the dial's textPrimary). */
    @Volatile var textColor = 0xFFCC0000.toInt()
    // Info lines (POI rows / waypoint / MOB / anchor), each with its palette
    // colour and marker shape (-1: none). The label (name) is croppable; the
    // value (bearing + distance) is drawn flush-right and never pushed off.
    @Volatile var lineLabels = arrayOf<String>()
    @Volatile var lineValues = arrayOf<String>()
    @Volatile var lineColors = IntArray(0)
    @Volatile var lineShapes = IntArray(0)
    // Ring markers (parallel arrays): bearing°, ARGB colour, size scale, shape.
    @Volatile var markerBearings = DoubleArray(0)
    @Volatile var markerColors = IntArray(0)
    @Volatile var markerScales = DoubleArray(0)
    @Volatile var markerShapes = IntArray(0)

    // The size depends only on the number of lines and the names (values are
    // measured as a fixed widest template, so a distance going 999 m → 1.0 km
    // never resizes the pill): re-layout only when those change; every other
    // frame (heading, distances) is a cheap repaint.
    private var measuredLabels: Array<String>? = null
    private var measuredShapes: IntArray? = null

    /** Called (main thread) only after a field changed (OverlayService.update
     *  skips unchanged frames), so every call is a real redraw. */
    fun applyData() {
        val labels = measuredLabels
        if (labels == null || !labels.contentEquals(lineLabels) || !lineShapes.contentEquals(measuredShapes)) {
            measuredLabels = lineLabels
            measuredShapes = lineShapes
            requestLayout()
        }
        invalidate()
    }

    private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    // Names in medium weight: thin regular strokes in a night red read dim.
    private val regular = Typeface.create("sans-serif-medium", Typeface.NORMAL)
    private val bold = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
    private val text = Paint(Paint.ANTI_ALIAS_FLAG)
    private val letter = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        textAlign = Paint.Align.CENTER
    }
    private val path = Path()
    private val rect = RectF()
    private val fm = Paint.FontMetrics()
    private var ax = 0f
    private var ay = 0f

    // Geometry (kept in sync between onMeasure and onDraw).
    private val padV get() = dp(8f)
    private val padL get() = dp(10f)
    private val padR get() = dp(10f)
    private val dialS get() = dp(78f)
    private val headingH get() = dp(28f)
    // Glanceable from a car mount (UI review): the figures larger and bold, the
    // name a little smaller.
    private val lineH get() = dp(20f)
    private val lineText get() = dp(13f)
    private val valueText get() = dp(15.5f)
    private val glyphR get() = dp(4.6f)

    /** Width of the widest value ([VALUE_TEMPLATE]); set in onMeasure. */
    private var valueTemplateW = 0f
    private val textX get() = padL + dialS + dp(10f)

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val contentH = headingH + lineLabels.size * lineH
        val h = (padV * 2 + max(dialS, contentH)).toInt()
        // Wide enough for the longest name next to the widest value, within
        // [236 dp, 86 % of the screen (≤ 330 dp)]: longer names are ellipsized.
        text.typeface = bold; text.textSize = valueText
        val valueW = text.measureText(VALUE_TEMPLATE)
        valueTemplateW = valueW
        text.typeface = regular; text.textSize = lineText
        var lineW = 0f
        for (i in lineLabels.indices) {
            val glyph = if (i < lineShapes.size && lineShapes[i] >= 0) glyphR * 2 + dp(5f) else 0f
            lineW = max(lineW, glyph + text.measureText(lineLabels[i]) + dp(6f) + valueW)
        }
        // No lines (no fix yet, no anchor): just the dial and the heading.
        text.typeface = bold; text.textSize = dp(24f)
        val minW = if (lineLabels.isEmpty()) textX + text.measureText("359°") + padR else dp(236f)
        val maxW = minOf(dp(330f), resources.displayMetrics.widthPixels * 0.86f)
        val w = (textX + lineW + padR).coerceIn(minW, max(minW, maxW))
        setMeasuredDimension(w.toInt(), h)
    }

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat(); val h = height.toFloat()

        // Background pill
        fill.color = bgColor
        rect.set(0f, 0f, w, h)
        canvas.drawRoundRect(rect, dp(12f), dp(12f), fill)

        drawDial(canvas, padL + dialS / 2f, h / 2f, dialS)

        // ── Numeric heading + per-row info lines ────────────────────────────────
        val tx = textX
        val rightX = w - padR
        val blockH = headingH + lineLabels.size * lineH
        var y = (h - blockH) / 2f + dp(22f)   // baseline of the heading number

        // The heading number in the SOURCE colour (GPS / TRK / MAG), as on the dashboard.
        text.color = primaryColor; text.typeface = bold; text.textSize = dp(24f)
        text.textAlign = Paint.Align.LEFT
        val hs = if (headingValid) "${Math.round(heading) % 360}°" else "---"
        canvas.drawText(hs, tx, y, text)
        if (gpsStale) {
            // The distances below are old: say so (GPS not delivering).
            val hx = tx + text.measureText(hs) + dp(8f)
            text.textSize = lineText; text.color = textColor
            canvas.drawText("GPS?", hx, y, text)
        }

        val glyphR = glyphR
        for (i in lineLabels.indices) {
            y += lineH
            val color = if (i < lineColors.size) lineColors[i] else textColor
            val shape = if (i < lineShapes.size) lineShapes[i] else -1
            var lx = tx
            if (shape >= 0) {
                val gy = y - lineText * 0.36f
                if (shape == ANCHOR) drawAnchor(canvas, lx + glyphR, gy, glyphR * 1.15f, color)
                else {
                    // One r for every shape, as on the dashboard (MarkerGlyph).
                    val r = glyphR
                    fill.color = color; shapePath(lx + glyphR, gy, r, shape); canvas.drawPath(path, fill)
                    if (shape == G.TRIANGLE) drawBang(canvas, lx + glyphR, gy, r)
                }
                lx += glyphR * 2 + dp(5f)
            }
            // Stale fix: only the figures are old — they are drawn dimmed (not
            // the name, which stays readable; "GPS?" says why).
            val nameColor = color
            text.color = if (gpsStale && shape != ANCHOR) withAlpha(color, 150) else color
            // The value flush-right FIRST (always visible), bold like the dashboard's
            // distance; then the label cropped to the room that is left.
            val value = if (i < lineValues.size) lineValues[i] else ""
            text.typeface = bold; text.textSize = valueText
            text.textAlign = Paint.Align.RIGHT
            canvas.drawText(value, rightX, y, text)
            // The name's room is measured against the widest value (not this
            // one): it changes only on re-layout, so the ellipsis is cached.
            text.typeface = regular; text.textSize = lineText
            text.textAlign = Paint.Align.LEFT
            text.color = nameColor
            canvas.drawText(fitted(i, lineLabels[i], rightX - lx - valueTemplateW - dp(6f)), lx, y, text)
        }
    }

    // ── The dial (BearingRingPainter + ArrowWidget) ─────────────────────────────

    /** Half-gap (degrees) of the ring under each cardinal letter. */
    private val gapDeg = FloatArray(4)

    private fun drawDial(c: Canvas, cx: Float, cy: Float, s: Float) {
        val ringR = G.ringRadius(s)
        val nFs = G.northFontSize(s)
        val ringW = max(dp(2f), s * 0.035f)
        val rot = if (windRose) heading.toDouble() else 0.0
        // Sets (ax, ay): no allocation per point (redrawn at compass rate).
        fun at(deg: Double, r: Float) {
            val a = Math.toRadians(deg - rot) - Math.PI / 2
            ax = cx + r * cos(a).toFloat(); ay = cy + r * sin(a).toFloat()
        }

        // Ring + intercardinal ticks. The ring is 4 arcs with a gap under
        // each cardinal letter (not a background-coloured patch over it), so
        // a translucent pill shows evenly through the gaps too.
        for ((i, lb) in LETTERS.withIndex()) {
            val north = lb.first == "N"
            letter.textSize = if (north) nFs else nFs * 0.75f
            val k = max(letter.measureText(lb.first), letter.textSize) * 0.62f
            gapDeg[i] = Math.toDegrees(2 * asin(minOf(1.0, k / (2.0 * ringR)))).toFloat()
        }
        stroke.color = ringColor; stroke.strokeWidth = ringW; stroke.strokeCap = Paint.Cap.BUTT
        rect.set(cx - ringR, cy - ringR, cx + ringR, cy + ringR)
        for (i in 0 until 4) {
            val from = (LETTERS[i].second - rot).toFloat() - 90f + gapDeg[i]
            val sweep = 90f - gapDeg[i] - gapDeg[(i + 1) % 4]
            if (sweep > 0f) c.drawArc(rect, from, sweep, false, stroke)
        }
        stroke.strokeWidth = max(dp(1.5f), s * 0.03f); stroke.strokeCap = Paint.Cap.ROUND
        for (i in 0 until 4) {
            val b = 45.0 + i * 90
            at(b, ringR + ringW / 2); val ox = ax; val oy = ay; at(b, ringR - s * 0.09f); val ix = ax; val iy = ay
            c.drawLine(ox, oy, ix, iy, stroke)
        }

        // Cardinal letters ON the ring, knocked out of it (N largest, north colour)
        for ((l, b) in LETTERS) {
            val north = l == "N"
            letter.textSize = if (north) nFs else nFs * 0.75f
            letter.color = if (north) northColor else ringColor
            at(b, ringR); val px = ax; val py = ay
            // Vertically centre the text on the ring point.
            letter.getFontMetrics(fm)
            c.drawText(l, px, py - (fm.ascent + fm.descent) / 2f, letter)
        }

        if (windRose) {
            // Fixed heading index at 12 o'clock + the secondary-heading dash.
            val t = s * 0.07f
            val top = cy - ringR + nFs * 0.62f + dp(1f)
            fill.color = textColor
            path.reset(); path.moveTo(cx, top); path.lineTo(cx - t, top + t * 1.5f); path.lineTo(cx + t, top + t * 1.5f)
            path.close(); c.drawPath(path, fill)
            stroke.color = textColor; stroke.strokeWidth = max(dp(2f), s * 0.035f)
            c.drawLine(cx, top + t * 1.4f, cx, cy - s * 0.04f, stroke)
            if (!secondaryBearing.isNaN()) {
                val sb = secondaryBearing.toDouble()
                at(sb, ringR + ringW); val ox = ax; val oy = ay; at(sb, ringR - s * 0.14f); val ix = ax; val iy = ay
                stroke.color = withAlpha(secondaryColor, 217) // 0.85
                stroke.strokeWidth = max(dp(2.5f), s * 0.045f)
                c.drawLine(ox, oy, ix, iy, stroke)
            }
        }

        // Arrow mode (north-up dial): the heading arrows, secondary dimmed (0.38).
        if (!windRose) {
            val size = G.arrowSize(s)
            if (!secondaryBearing.isNaN()) {
                drawArrow(c, cx, cy, size, secondaryBearing.toDouble(), withAlpha(secondaryColor, 97))
            }
            if (headingValid) drawArrow(c, cx, cy, size, heading.toDouble(), primaryColor)
        }

        // Target markers, last = on top of the ring, letters and arrows: each
        // at its exact bearing; ones that would overlap a more important one
        // move inward along it (no leader lines).
        val dotR = G.markerRadius(s)
        val outlineW = max(dp(2f), s * 0.028f)
        for (p in placed(ringR, dotR, outlineW)) {
            at(p.marker.bearingDeg, p.radius.toFloat()); val x = ax; val y = ay
            shapePath(x, y, dotR * p.marker.scale.toFloat(), p.marker.shape)
            fill.color = p.marker.color; c.drawPath(path, fill)
            stroke.color = Color.BLACK; stroke.strokeWidth = outlineW; stroke.strokeJoin = Paint.Join.MITER
            c.drawPath(path, stroke)
            if (p.marker.shape == G.TRIANGLE) drawBang(c, x, y, dotR * p.marker.scale.toFloat())
        }
    }

    // Marker placement depends only on the markers and the dial: computed once
    // per change of them, not per compass-rate repaint (no allocation then:
    // the arrays are compared to the ones it was computed for).
    private var pB: DoubleArray? = null
    private var pS: DoubleArray? = null
    private var pSh: IntArray? = null
    private var pC: IntArray? = null
    private var pR = -1f
    private var placedCache: List<G.Placed> = emptyList()

    private fun placed(ringR: Float, dotR: Float, outlineW: Float): List<G.Placed> {
        if (pR != ringR || !markerBearings.contentEquals(pB) || !markerScales.contentEquals(pS) ||
            !markerShapes.contentEquals(pSh) || !markerColors.contentEquals(pC)) {
            val ms = markerBearings.indices.map { i ->
                G.Marker(
                    markerBearings[i],
                    if (i < markerColors.size) markerColors[i] else primaryColor,
                    if (i < markerScales.size) markerScales[i] else 1.0,
                    if (i < markerShapes.size) markerShapes[i] else G.CIRCLE)
            }
            placedCache = G.placeMarkers(ms, ringR.toDouble(), dotR.toDouble(), (outlineW + dp(1f)).toDouble())
            pB = markerBearings; pS = markerScales; pSh = markerShapes; pC = markerColors; pR = ringR
        }
        return placedCache
    }

    /** [path] = [shape] centred on (x, y) with "radius" r (as paintMarkerShape). */
    private fun shapePath(x: Float, y: Float, r: Float, shape: Int) {
        path.reset()
        when (shape) {
            G.SQUARE -> { val h = r * 0.9f; path.addRect(x - h, y - h, x + h, y + h, Path.Direction.CW) }
            G.DIAMOND -> {
                val dd = r * 1.25f
                path.moveTo(x, y - dd); path.lineTo(x + dd, y); path.lineTo(x, y + dd); path.lineTo(x - dd, y); path.close()
            }
            G.TRIANGLE -> {
                val t = r * 1.55f // circumradius (= the diamond's area), centred on the centroid
                path.moveTo(x, y - t); path.lineTo(x + t * 0.866f, y + t * 0.5f); path.lineTo(x - t * 0.866f, y + t * 0.5f)
                path.close()
            }
            else -> path.addCircle(x, y, r, Path.Direction.CW)
        }
    }

    /** The dashboard's ArrowWidget: a needle with a notch, tip 0.92, barbs 0.46 at ±140°. */
    private fun drawArrow(c: Canvas, cx: Float, cy: Float, size: Float, deg: Double, color: Int) {
        val rr = size / 2f
        val a = Math.toRadians(deg)
        val b = Math.toRadians(140.0)
        val t = rr * 0.92f; val br = rr * 0.46f
        val tx = cx + t * sin(a).toFloat(); val ty = cy - t * cos(a).toFloat()
        val lx = cx + br * sin(a - b).toFloat(); val ly = cy - br * cos(a - b).toFloat()
        val rx = cx + br * sin(a + b).toFloat(); val ry = cy - br * cos(a + b).toFloat()
        path.reset(); path.moveTo(tx, ty); path.lineTo(rx, ry); path.lineTo(cx, cy); path.lineTo(lx, ly); path.close()
        fill.color = color
        c.drawPath(path, fill)
    }

    private fun withAlpha(color: Int, a: Int) =
        Color.argb(a, Color.red(color), Color.green(color), Color.blue(color))

    // Ellipsized names, per line: recomputed only when the name or its room
    // changes (the value beside it changes with every few metres).
    private val fitIn = HashMap<Int, Triple<String, Float, String>>()

    private fun fitted(i: Int, s: String, maxW: Float): String {
        val hit = fitIn[i]
        if (hit != null && hit.first == s && abs(hit.second - maxW) < 0.5f) return hit.third
        val out = ellipsize(s, maxW)
        fitIn[i] = Triple(s, maxW, out)
        return out
    }

    private fun ellipsize(s: String, maxW: Float): String {
        if (maxW <= 0f) return ""
        if (text.measureText(s) <= maxW) return s
        val n = text.breakText(s, true, max(0f, maxW - text.measureText("…")), null)
        return s.substring(0, n).trimEnd() + "…"
    }

    /** The black "!" in the MOB triangle of "radius" r (as paintMarkerShape). */
    private fun drawBang(c: Canvas, x: Float, y: Float, r: Float) {
        val t = r * 1.55f
        stroke.color = Color.BLACK; stroke.strokeWidth = t * 0.17f; stroke.strokeCap = Paint.Cap.ROUND
        c.drawLine(x, y - t * 0.42f, x, y + t * 0.02f, stroke)
        fill.color = Color.BLACK; c.drawCircle(x, y + t * 0.25f, t * 0.095f, fill)
    }

    /** A small anchor (the anchor-watch line): ring, shank, stock and arms. */
    private fun drawAnchor(c: Canvas, x: Float, y: Float, r: Float, color: Int) {
        stroke.color = color; stroke.strokeWidth = max(dp(1.4f), r * 0.28f); stroke.strokeCap = Paint.Cap.ROUND
        c.drawCircle(x, y - r * 0.78f, r * 0.22f, stroke)          // ring
        c.drawLine(x, y - r * 0.56f, x, y + r, stroke)              // shank
        c.drawLine(x - r * 0.5f, y - r * 0.25f, x + r * 0.5f, y - r * 0.25f, stroke) // stock
        rect.set(x - r * 0.85f, y - r * 0.15f, x + r * 0.85f, y + r)
        c.drawArc(rect, 20f, 140f, false, stroke)                   // arms
    }

    private companion object {
        /** The widest value a line shows (bearing + distance), for the width. */
        const val VALUE_TEMPLATE = "359°  88.8 km"
        /** Line glyph code for the anchor watch (after the marker shapes). */
        const val ANCHOR = 10
        val LETTERS = listOf("N" to 0.0, "E" to 90.0, "S" to 180.0, "W" to 270.0)
    }
}
