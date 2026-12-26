package com.elgassia.qthdashboard

import com.elgassia.qthdashboard.OverlayGeometry as G
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The overlay's dial geometry must match the dashboard's (compass_painters.dart).
 * Expected values below were produced by the Dart `placeMarkers` /
 * `BearingRingPainter` for the same inputs (dial 78, gap = outline 2.184 + 1).
 */
class OverlayGeometryTest {
    private val s = 78f
    private val ringR = G.ringRadius(s).toDouble()
    private val dotR = G.markerRadius(s).toDouble()
    private val gap = 2.184 + 1

    private fun m(b: Double, scale: Double, shape: Int) = G.Marker(b, 0, scale, shape)
    private fun run(vararg ms: G.Marker) =
        G.placeMarkers(ms.toList(), ringR, dotR, gap).map { it.marker.bearingDeg to it.radius }

    private fun assertPlaced(want: List<Pair<Double, Double>>, got: List<Pair<Double, Double>>) {
        assertEquals(want.map { it.first }, got.map { it.first })
        for ((w, g) in want.zip(got)) assertEquals("bearing ${w.first}", w.second, g.second, 1e-6)
    }

    @Test fun sizesMatchTheDial() {
        assertEquals(29.328, ringR, 1e-4)
        assertEquals(6.63, dotR, 1e-4)
        assertEquals(43.4087, G.arrowSize(s).toDouble(), 1e-3)
    }

    @Test fun clearMarkersStayOnTheRing() {
        assertPlaced(listOf(200.0 to ringR, 90.0 to ringR), run(m(90.0, 1.0, G.CIRCLE), m(200.0, 1.0, G.SQUARE)))
    }

    @Test fun waypointKeepsTheRingPoisMoveInwardAtTheirBearings() {
        // Least important first (paint order: the waypoint ends on top).
        assertPlaced(
            listOf(14.0 to 21.70272, 10.0 to 17.5968, 12.0 to ringR),
            run(m(10.0, 1.0, G.CIRCLE), m(12.0, 1.45, G.DIAMOND), m(14.0, 1.0, G.SQUARE)))
    }

    @Test fun mobWinsTheRingAcrossNorth() {
        assertPlaced(
            listOf(359.0 to 22.58256, 1.0 to 17.5968, 0.0 to ringR),
            run(m(359.0, 1.0, G.CIRCLE), m(1.0, 1.45, G.DIAMOND), m(0.0, 1.45, G.TRIANGLE)))
        assertPlaced(listOf(0.0 to 17.5968, 3.0 to ringR),
            run(m(0.0, 1.45, G.DIAMOND), m(3.0, 1.45, G.TRIANGLE)))
    }

    @Test fun nothingMovesInsideSixtyPercentOfTheRing() {
        // Five markers at one bearing: all stay in [0.6 ringR, ringR] (a slight
        // overlap instead of a marker near the centre, user request 2026-12-26).
        val got = run(m(5.0, 1.0, G.CIRCLE), m(5.0, 1.0, G.SQUARE), m(5.0, 1.45, G.DIAMOND),
            m(5.0, 1.0, G.CIRCLE), m(5.0, 1.45, G.TRIANGLE))
        for ((_, r) in got) assert(r >= ringR * G.MIN_RADIUS_SHARE - 1e-9 && r <= ringR) { "radius $r" }
    }

    @Test fun extents() {
        assertEquals(1.0, G.markerExtent(G.CIRCLE, 1.0), 1e-9)
        assertEquals(0.9 * Math.sqrt(2.0), G.markerExtent(G.SQUARE, 1.0), 1e-9)
        assertEquals(1.25, G.markerExtent(G.DIAMOND, 1.0), 1e-9)
        assertEquals(1.55, G.markerExtent(G.TRIANGLE, 1.0), 1e-9)
        // Codes = Dart MarkerShape.index (circle, square, diamond, triangle).
        assertEquals(listOf(0, 1, 2, 3), listOf(G.CIRCLE, G.SQUARE, G.DIAMOND, G.TRIANGLE))
    }
}
