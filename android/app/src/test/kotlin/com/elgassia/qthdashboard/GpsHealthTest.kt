package com.elgassia.qthdashboard

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import com.elgassia.qthdashboard.GpsHealth.Cause

class GpsHealthTest {

    private fun inputs(
        gpsEnabled: Boolean = true, fine: Boolean = true, powerSaveCuts: Boolean = false,
        interactive: Boolean = false, engine: Boolean? = true, used: Int = 0, inView: Int = 0,
        statusAge: Long? = 1_000L, regError: String? = null,
    ) = GpsHealth.Inputs(gpsEnabled, fine, powerSaveCuts, interactive, engine, used, inView,
        statusAge, regError)

    @Test fun registrationFailureWinsOverEverything() {
        assertEquals(Cause.REGISTRATION_FAILED,
            GpsHealth.classify(inputs(gpsEnabled = false, fine = false, regError = "SecurityException")))
    }

    @Test fun settingsTheUserCanFixComeBeforeReceiverState() {
        assertEquals(Cause.NO_PRECISE, GpsHealth.classify(inputs(fine = false, gpsEnabled = false)))
        assertEquals(Cause.PROVIDER_OFF, GpsHealth.classify(inputs(gpsEnabled = false)))
    }

    @Test fun batterySaverOnlyExplainsSilenceWithTheScreenOff() {
        assertEquals(Cause.POWER_SAVER, GpsHealth.classify(inputs(powerSaveCuts = true, interactive = false)))
        // Screen on: Battery Saver does not cut GPS, look further.
        assertEquals(Cause.NO_SATELLITES,
            GpsHealth.classify(inputs(powerSaveCuts = true, interactive = true, used = 0, inView = 9)))
    }

    @Test fun engineStoppedBySystem() {
        assertEquals(Cause.ENGINE_STOPPED, GpsHealth.classify(inputs(engine = false)))
    }

    @Test fun freshSatelliteStatusSplitsBlockedSkyFromDeliveryProblem() {
        assertEquals(Cause.NO_SATELLITES, GpsHealth.classify(inputs(used = 3, inView = 12)))
        assertEquals(Cause.NOT_DELIVERING, GpsHealth.classify(inputs(used = 8, inView = 14)))
    }

    @Test fun staleOrMissingStatusIsUnknown() {
        assertEquals(Cause.UNKNOWN, GpsHealth.classify(inputs(used = 8, statusAge = 60_000L)))
        assertEquals(Cause.UNKNOWN, GpsHealth.classify(inputs(engine = null, statusAge = null)))
    }

    @Test fun hintsNameTheCause() {
        val noSky = inputs(used = 2, inView = 11)
        assertEquals("no satellite fix (2 of 11 used) — sky blocked?",
            GpsHealth.hint(GpsHealth.classify(noSky), noSky))
        val none = inputs(used = 0, inView = 0)
        assertEquals("no satellites in view — open sky needed",
            GpsHealth.hint(GpsHealth.classify(none), none))
        val saver = inputs(powerSaveCuts = true)
        assertTrue(GpsHealth.hint(GpsHealth.classify(saver), saver).contains("Battery Saver"))
        assertEquals("", GpsHealth.hint(Cause.OK, saver))
    }

    @Test fun batterySaverModesThatCutGps() {
        for (m in listOf(1, 2, 4)) assertTrue("mode $m", GpsHealth.powerSaveModeCutsGps(true, m))
        for (m in listOf(0, 3)) assertFalse("mode $m", GpsHealth.powerSaveModeCutsGps(true, m))
        assertFalse(GpsHealth.powerSaveModeCutsGps(false, 1))
    }

    @Test fun warningsListOnlyTheProblems() {
        assertTrue(GpsHealth.warnings(true, true, true, false, true).isEmpty())
        val all = GpsHealth.warnings(false, false, false, true, false)
        assertEquals(5, all.size)
        assertTrue(all.any { it.contains("Battery Saver") })
        assertTrue(all.any { it.contains("Allow all the time") })
    }

    @Test fun logIsBoundedTimestampedAndRestorable() {
        GpsHealth.clearLog()
        GpsHealth.wallClock = { 0L }
        var persisted: List<String> = emptyList()
        GpsHealth.onLogged = { persisted = it }
        try {
            repeat(GpsHealth.LOG_MAX + 5) { GpsHealth.log("e$it") }
            val e = GpsHealth.entries()
            assertEquals(GpsHealth.LOG_MAX, e.size)
            assertTrue(e.first().endsWith("  e5"))
            assertTrue(e.last().endsWith("  e${GpsHealth.LOG_MAX + 4}"))
            assertEquals(e, persisted)
            GpsHealth.clearLog()
            GpsHealth.restore(listOf("a", "b"))
            assertEquals(listOf("a", "b"), GpsHealth.entries())
        } finally {
            GpsHealth.onLogged = null
            GpsHealth.wallClock = { System.currentTimeMillis() }
            GpsHealth.clearLog()
        }
    }

    @Test fun controllerReasonCarriesTheHintAndAFixClearsIt() {
        val c = AnchorController
        c.clock = { 0L }
        try {
            c.start(54.0, 18.0, 50.0, 0.8)
            c.gpsHint = "Battery Saver turns GPS off with the screen off"
            assertEquals("Battery Saver turns GPS off with the screen off", c.snapshot()["gpsHint"])
            c.onPosition(54.0, 18.0, 5.0, fromGps = true)
            assertEquals("", c.gpsHint)
        } finally {
            c.stopAll()
            c.clock = { android.os.SystemClock.elapsedRealtime() }
        }
    }
}
