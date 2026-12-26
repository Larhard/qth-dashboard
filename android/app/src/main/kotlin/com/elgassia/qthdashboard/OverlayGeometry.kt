package com.elgassia.qthdashboard

import kotlin.math.abs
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
    class Placed(val marker: Marker, val shownDeg: Double)

    /**
     * Places [markers] on a ring of radius [ringR] so none overlap: the most
     * important (largest scale: MOB / nav > POI) keeps its bearing; each next
     * one keeps it if clear, else moves along the ring by the smallest whole
     * degree, preferring the side it already lies on. Returned least important
     * first (paint order: waypoints end on top).
     */
    fun placeMarkers(markers: List<Marker>, ringR: Double, baseR: Double, gap: Double): List<Placed> {
        // Stable sort, as Dart's List.sort on these few items keeps equal ones in order.
        val byPriority = markers.withIndex().sortedWith(
            compareByDescending<IndexedValue<Marker>> { it.value.scale }.thenBy { it.index }).map { it.value }
        data class P(val m: Marker, val shown: Double, val ext: Double)
        val placed = ArrayList<P>()
        fun chord(d1: Double, d2: Double) = 2 * ringR * abs(sin(Math.toRadians(abs(d1 - d2)) / 2))
        fun signedDiff(a: Double, b: Double) = ((a - b + 540) % 360) - 180
        for (m in byPriority) {
            val ext = markerExtent(m.shape, baseR * m.scale)
            fun clear(deg: Double) = placed.all { chord(deg, it.shown) >= ext + it.ext + gap }
            var shown = m.bearingDeg
            if (!clear(shown)) {
                var nearest = placed.first()
                for (p in placed) {
                    if (abs(signedDiff(m.bearingDeg, p.shown)) < abs(signedDiff(m.bearingDeg, nearest.shown))) nearest = p
                }
                val pref = if (signedDiff(m.bearingDeg, nearest.shown) < 0) -1.0 else 1.0
                search@ for (step in 1..180) {
                    for (sign in doubleArrayOf(pref, -pref)) {
                        val c = ((m.bearingDeg + sign * step) % 360 + 360) % 360
                        if (clear(c)) { shown = c; break@search }
                    }
                }
            }
            placed.add(P(m, shown, ext))
        }
        return placed.reversed().map { Placed(it.m, it.shown) }
    }
}
