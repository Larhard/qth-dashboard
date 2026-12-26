package com.elgassia.qthdashboard

import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Pure geometry of the floating compass, ported 1:1 from the dashboard dial
 * (`BearingRingPainter` / `placeMarkers` / `paintMarkerShape` in
 * lib/widgets/compass_painters.dart) so the overlay looks like the dial it
 * mirrors. Kept free of Android types: unit-tested on the JVM.
 */
object OverlayGeometry {
    // Marker shapes: the codes Dart sends (MarkerShape.index).
    const val CIRCLE = 0
    const val SQUARE = 1
    const val DIAMOND = 2
    /** MOB: warning triangle with a black "!" (2026-12-26). */
    const val TRIANGLE = 3

    /** Font size of the N letter for a dial of [s] (others are 0.75 of it). */
    fun northFontSize(s: Float) = s * 0.2f

    /** Ring radius: letters centred on it stay inside the dial. */
    fun ringRadius(s: Float) = s / 2f - northFontSize(s) * 0.62f

    /** Base radius of a target marker (× its size scale). */
    fun markerRadius(s: Float) = s * 0.085f

    /** The largest arrow that clears the letters on the ring. */
    fun arrowSize(s: Float) = (ringRadius(s) - northFontSize(s) * 0.6f) * 2f / 0.92f

    /** Radius of the circle enclosing [shape] drawn with "radius" [r]. */
    fun markerExtent(shape: Int, r: Double) = when (shape) {
        SQUARE -> r * 0.9 * sqrt(2.0)
        DIAMOND -> r * 1.25
        TRIANGLE -> r * 1.55
        else -> r
    }

    class Marker(val bearingDeg: Double, val color: Int, val scale: Double, val shape: Int)
    /** Drawn at its true bearing, [radius] from the dial centre. */
    class Placed(val marker: Marker, val radius: Double)

    /** Radial steps tried between the ring and the marker's own extent. */
    const val RADIAL_STEPS = 40
    /** As Dart `markerMinRadiusShare`: the innermost radius, share of the ring. */
    const val MIN_RADIUS_SHARE = 0.6
    /** As Dart `markerOverlapShare`: allowed overlap, share of both extents. */
    const val OVERLAP_SHARE = 0.35

    /**
     * Places [markers] at their bearings, each recognisable (2026-12-26, as
     * Dart `placeMarkers`): MOB first, then by scale (nav > POI); the first
     * sits on the ring of radius [ringR], each next one on the ring if it is
     * clear (by [gap]) or overlaps by at most [OVERLAP_SHARE], else at the
     * first such radius inward (down to [MIN_RADIUS_SHARE] of the ring), else
     * the radius in that band with the least overlap. Directions never change.
     * Returned least important first (paint order: the MOB ends on top).
     */
    fun placeMarkers(markers: List<Marker>, ringR: Double, baseR: Double, gap: Double): List<Placed> {
        // Stable sort, as Dart's List.sort on these few items keeps equal ones in order.
        val byPriority = markers.withIndex().sortedWith(
            compareByDescending<IndexedValue<Marker>> { if (it.value.shape == TRIANGLE) 1 else 0 }
                .thenByDescending { it.value.scale }.thenBy { it.index }).map { it.value }
        data class P(val m: Marker, val r: Double, val ext: Double, val x: Double, val y: Double)
        val placed = ArrayList<P>()
        for (m in byPriority) {
            val ext = markerExtent(m.shape, baseR * m.scale)
            val a = Math.toRadians(m.bearingDeg)
            val sx = sin(a); val sy = -cos(a)
            fun margin(r: Double, share: Double): Double {
                var worst = Double.POSITIVE_INFINITY
                for (p in placed) {
                    val dx = sx * r - p.x; val dy = sy * r - p.y
                    val need = if (share == 0.0) ext + p.ext + gap else (ext + p.ext) * (1 - share)
                    val d = sqrt(dx * dx + dy * dy) - need
                    if (d < worst) worst = d
                }
                return worst
            }
            var radius = ringR
            var best = if (margin(ringR, 0.0) >= 0) 0.0 else margin(ringR, OVERLAP_SHARE)
            if (best < 0) {
                val minR = minOf(ringR, maxOf(ext, ringR * MIN_RADIUS_SHARE))
                for (i in 1..RADIAL_STEPS) {
                    val r = ringR - (ringR - minR) * i / RADIAL_STEPS
                    val mg = margin(r, OVERLAP_SHARE)
                    if (mg >= 0) { radius = r; best = mg; break }
                    if (mg > best + 1e-9) { radius = r; best = mg }
                }
            }
            placed.add(P(m, radius, ext, sx * radius, sy * radius))
        }
        return placed.reversed().map { Placed(it.m, it.r) }
    }
}
