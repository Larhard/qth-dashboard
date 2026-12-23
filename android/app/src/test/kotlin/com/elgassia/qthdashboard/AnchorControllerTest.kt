package com.elgassia.qthdashboard

import com.elgassia.qthdashboard.AnchorController.Cause
import com.elgassia.qthdashboard.AnchorController.HwMode
import com.elgassia.qthdashboard.AnchorController.State
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import kotlin.math.hypot

/**
 * JVM tests for the anchor alarm authority. The clock, the distance function, the
 * hardware and the persistence store are injected, so no Android runtime is needed.
 *
 * Geometry: "lat"/"lon" are plain metres north/east of the origin here (the fake
 * distance function is Euclidean), the anchor sits at (0, 0).
 */
class AnchorControllerTest {

    private class FakeHw : AnchorController.Hardware {
        override var mode = HwMode.NONE
        var alarmStarts = 0; var warningStarts = 0; var stops = 0
        override fun startWarning() { mode = HwMode.WARNING; warningStarts++ }
        override fun startAlarm() { mode = HwMode.ALARM; alarmStarts++ }
        override fun startTest() { if (mode == HwMode.NONE) mode = HwMode.TEST }
        override fun stopTest() { if (mode == HwMode.TEST) mode = HwMode.NONE }
        override fun stop() { mode = HwMode.NONE; stops++ }
    }

    private class FakeStore : AnchorController.Store {
        var saved: AnchorController.Persisted? = null
        var saves = 0
        override fun load() = saved
        override fun save(p: AnchorController.Persisted?) { saved = p; saves++ }
    }

    private val c = AnchorController
    private var now = 1_000_000L
    private lateinit var hw: FakeHw
    private lateinit var store: FakeStore

    private fun reset(keepStore: Boolean = false) {
        hw = FakeHw()
        if (!keepStore) store = FakeStore()
        c.resetForTest(hw, store, { now }) { a, b, x, y ->
            doubleArrayOf(hypot(a - x, b - y), 0.0)
        }
    }

    @Before fun setUp() = reset()

    /** One second: a fix at [north] m (null = no fix) followed by the 1 Hz tick. */
    private fun second(north: Double?, acc: Double = 5.0) {
        now += 1000
        if (north != null) c.onPosition(north, 0.0, acc)
        c.tick()
    }

    private fun hold(north: Double?, seconds: Int) = repeat(seconds) { second(north) }

    private fun drop(radius: Double = 50.0, warn: Double = 0.8) {
        c.start(0.0, 0.0, radius, warn)
        c.onBattery(80, false)
    }

    // ── Jitter / debounce ─────────────────────────────────────────────────────

    @Test fun jitterInsideNeverWarns() {
        drop()
        val noise = doubleArrayOf(30.0, 38.0, 33.0, 39.5, 31.0, 36.0)
        repeat(120) { second(noise[it % noise.size]) }
        assertEquals(State.SAFE, c.state)
        assertEquals(HwMode.NONE, hw.mode)
        assertEquals(0, hw.alarmStarts + hw.warningStarts)
    }

    @Test fun singleJumpDoesNotAlarm() {
        drop()
        hold(10.0, 5)
        second(400.0)          // one wild fix
        hold(10.0, 30)
        assertEquals(State.SAFE, c.state)
        assertEquals(0, hw.alarmStarts + hw.warningStarts)
    }

    @Test fun inaccurateFixesKeepLivenessButNotDistance() {
        drop()
        repeat(300) { now += 1000; c.onPosition(400.0, 0.0, 500.0); c.tick() }
        assertEquals(0, c.gpsLostSeconds)
        assertEquals(State.SAFE, c.state)
    }

    // ── Warning → alarm → latch ───────────────────────────────────────────────

    @Test fun warnThenAlarmThenLatch() {
        drop()
        hold(45.0, 5)
        assertEquals(State.WARNING, c.state)
        assertEquals(HwMode.WARNING, hw.mode)
        hold(60.0, 9)
        assertEquals(State.ALARM, c.state)
        assertEquals(HwMode.ALARM, hw.mode)
        hold(0.0, 60)          // back at the anchor: the alarm stays latched
        assertEquals(State.ALARM, c.state)
        assertEquals(HwMode.ALARM, hw.mode)
        c.mute()
        assertEquals(State.SAFE, c.state)
        assertEquals(HwMode.NONE, hw.mode)
        assertFalse(c.muted)   // nothing active any more
    }

    @Test fun warningAutoClears() {
        drop()
        hold(45.0, 5)
        assertEquals(State.WARNING, c.state)
        hold(10.0, 1)
        assertEquals(State.SAFE, c.state)
        assertEquals(HwMode.NONE, hw.mode)
    }

    // ── Per-cause mute ────────────────────────────────────────────────────────

    @Test fun mutedDragRingsAgainWhenItGrowsBeyondMargin() {
        drop()
        hold(60.0, 9)
        assertEquals(State.ALARM, c.state)
        c.mute()
        assertEquals(State.SAFE, c.state)
        assertTrue(c.muted)
        assertTrue(c.isMuted(Cause.DRAG))
        // margin = max(0.5 × 50, 20) = 25 m beyond 60 m
        hold(84.0, 10)
        assertEquals(State.SAFE, c.state)
        hold(86.0, 1)
        assertEquals(State.ALARM, c.state)
        assertEquals(HwMode.ALARM, hw.mode)
    }

    @Test fun mutedDragWarningRingsWhenItReachesAlarmLevel() {
        drop()
        hold(45.0, 5)
        c.mute()
        assertEquals(State.SAFE, c.state)
        hold(55.0, 9)
        assertEquals(State.ALARM, c.state)
    }

    @Test fun lowBatteryMuteNeverDisablesDragAlarm() {
        // The emulator repro: low battery, alarm, hold to mute, move 150 m.
        drop()
        c.onBattery(15, false)
        assertEquals(State.WARNING, c.state)
        hold(60.0, 9)
        assertEquals(State.ALARM, c.state)
        c.mute()
        assertEquals(State.SAFE, c.state)
        assertTrue(c.isMuted(Cause.BATTERY))
        assertTrue(c.isMuted(Cause.DRAG))
        hold(150.0, 2)
        assertEquals(State.ALARM, c.state)
        assertEquals(HwMode.ALARM, hw.mode)
    }

    @Test fun batteryOnlyMuteThenDragRings() {
        drop()
        c.onBattery(15, false)
        c.mute()
        assertEquals(State.SAFE, c.state)
        hold(45.0, 5)
        assertEquals(State.WARNING, c.state)   // drag was not muted
        hold(60.0, 9)
        assertEquals(State.ALARM, c.state)
    }

    @Test fun clearedCauseForgetsItsMute() {
        drop()
        hold(45.0, 5)
        c.mute()
        hold(10.0, 2)                          // back inside: DRAG cleared
        assertFalse(c.isMuted(Cause.DRAG))
        hold(45.0, 5)
        assertEquals(State.WARNING, c.state)   // rings again
    }

    @Test fun batteryLevels() {
        drop()
        c.onBattery(21, false); assertEquals(0, c.level(Cause.BATTERY))
        c.onBattery(20, false); assertEquals(1, c.level(Cause.BATTERY))
        assertEquals(State.WARNING, c.state)
        c.mute()
        c.onBattery(8, false); assertEquals(State.SAFE, c.state)
        c.onBattery(7, false); assertEquals(2, c.level(Cause.BATTERY))
        assertEquals(State.ALARM, c.state)     // warn → alarm re-rings
        c.mute()
        c.onBattery(5, true)                   // charging: cleared
        assertEquals(0, c.level(Cause.BATTERY))
        assertEquals(State.SAFE, c.state)
        assertFalse(c.muted)
    }

    // ── GPS loss (liveness) ───────────────────────────────────────────────────

    @Test fun gpsLossWarnsAt60AlarmsAt180() {
        drop()
        hold(5.0, 3)
        hold(null, 59)
        assertEquals(State.SAFE, c.state)
        hold(null, 2)
        assertEquals(1, c.level(Cause.GPS))
        assertEquals(State.WARNING, c.state)
        c.mute()
        assertEquals(State.SAFE, c.state)
        hold(null, 120)
        assertEquals(2, c.level(Cause.GPS))
        assertEquals(State.ALARM, c.state)     // muted warn → alarm re-rings
    }

    @Test fun anyFixResetsGpsLoss() {
        drop()
        hold(null, 61)
        assertEquals(State.WARNING, c.state)
        now += 1000
        c.onPosition(5.0, 0.0, 900.0)          // a terrible fix is still a fix
        assertEquals(0, c.gpsLostSeconds)
        assertEquals(State.SAFE, c.state)
    }

    // ── Hysteresis boundaries ─────────────────────────────────────────────────

    private fun marginFor(r: Double, w: Double): Double { c.start(0.0, 0.0, r, w); return c.hysteresisMarginM() }

    @Test fun hysteresisMarginIsCappedAtHalfTheWarnRadius() {
        assertEquals(2.5, marginFor(10.0, 0.5), 1e-9)
        assertEquals(4.75, marginFor(10.0, 0.95), 1e-9)
        assertEquals(50.0, marginFor(1000.0, 0.5), 1e-9)
        assertEquals(50.0, marginFor(1000.0, 0.95), 1e-9)
        for (r in doubleArrayOf(10.0, 1000.0)) for (w in doubleArrayOf(0.5, 0.95)) {
            c.start(0.0, 0.0, r, w)
            assertTrue("clear threshold > 0 at $r m / $w", r * w - c.hysteresisMarginM() > 0)
        }
    }

    @Test fun tenMetresFiftyPercentClears() {
        drop(radius = 10.0, warn = 0.5)        // warn at 5 m, clears below 2.5 m
        hold(6.0, 5)
        assertEquals(State.WARNING, c.state)
        hold(3.0, 3)
        assertEquals(State.WARNING, c.state)   // inside the hysteresis band
        hold(2.0, 1)
        assertEquals(State.SAFE, c.state)
        // …and a mute at warning is forgotten once clear, so it rings again.
        hold(6.0, 5); c.mute(); hold(1.0, 1); hold(6.0, 5)
        assertEquals(State.WARNING, c.state)
    }

    @Test fun thousandMetresBoundaries() {
        drop(radius = 1000.0, warn = 0.95)     // warn at 950, margin 50
        hold(949.0, 10); assertEquals(State.SAFE, c.state)
        hold(951.0, 5);  assertEquals(State.WARNING, c.state)
        hold(901.0, 2);  assertEquals(State.WARNING, c.state)
        hold(899.0, 1);  assertEquals(State.SAFE, c.state)
        hold(1000.0, 9); assertEquals(State.ALARM, c.state)
    }

    // ── Test tone ─────────────────────────────────────────────────────────────

    @Test fun testRefusedWhileWarningOrAlarm() {
        drop()
        assertTrue(c.startTest()); assertEquals(HwMode.TEST, hw.mode)
        c.stopTest(); assertEquals(HwMode.NONE, hw.mode)
        hold(45.0, 5)
        assertFalse(c.startTest())
        assertEquals(HwMode.WARNING, hw.mode)
        hold(60.0, 9)
        assertFalse(c.startTest())
        assertEquals(HwMode.ALARM, hw.mode)
    }

    @Test fun realAlarmReplacesTestAndStopTestNeverStopsIt() {
        drop()
        assertTrue(c.startTest())
        hold(60.0, 9)                          // drift while the test plays
        assertEquals(State.ALARM, c.state)
        assertEquals(HwMode.ALARM, hw.mode)
        c.stopTest()                           // the sheet closes
        assertEquals(HwMode.ALARM, hw.mode)
        second(60.0)
        assertEquals(HwMode.ALARM, hw.mode)
    }

    @Test fun testToneSurvivesSafeTicks() {
        drop()
        assertTrue(c.startTest())
        hold(5.0, 10)
        assertEquals(HwMode.TEST, hw.mode)
    }

    // ── Hardware invariant ────────────────────────────────────────────────────

    @Test fun hardwareIsReassertedOnEveryEvaluation() {
        drop()
        hold(60.0, 9)
        assertEquals(HwMode.ALARM, hw.mode)
        hw.stop()                              // something silenced it
        second(60.0)
        assertEquals(HwMode.ALARM, hw.mode)
        hold(0.0, 3)                           // latched, still re-asserted
        hw.mode = HwMode.TEST
        second(0.0)
        assertEquals(HwMode.ALARM, hw.mode)
    }

    @Test fun safeDoesNotHammerStop() {
        drop()
        val before = hw.stops
        hold(5.0, 30)
        assertEquals(before, hw.stops)
    }

    // ── Persistence / restore ─────────────────────────────────────────────────

    @Test fun latchedAlarmIsRestoredInAFreshProcess() {
        drop()
        hold(60.0, 9)
        hold(0.0, 5)                           // back inside, still latched
        assertTrue(store.saved!!.latched)
        reset(keepStore = true)                // process killed
        c.start(0.0, 0.0, 50.0, 0.8)           // sticky restart / reboot
        assertEquals(State.ALARM, c.state)
        assertEquals(HwMode.ALARM, hw.mode)
        hold(0.0, 10)
        assertEquals(State.ALARM, c.state)     // keeps ringing until muted
        c.mute()
        assertEquals(State.SAFE, c.state)
        assertFalse(store.saved!!.latched)
    }

    @Test fun mutesAreRestoredInAFreshProcess() {
        drop()
        hold(60.0, 9)
        c.mute()
        reset(keepStore = true)
        c.start(0.0, 0.0, 50.0, 0.8)
        c.onBattery(80, false)
        hold(60.0, 12)                         // same drag, still muted
        assertEquals(State.SAFE, c.state)
        assertTrue(c.isMuted(Cause.DRAG))
        hold(90.0, 2)                          // worse than at mute: rings
        assertEquals(State.ALARM, c.state)
    }

    @Test fun otherAnchorIsNotRestored() {
        drop()
        hold(60.0, 9)
        reset(keepStore = true)
        c.start(500.0, 0.0, 50.0, 0.8)         // a different drop position
        assertEquals(State.SAFE, c.state)
        assertEquals(HwMode.NONE, hw.mode)
        assertNotNull(store.saved)
        assertFalse(store.saved!!.latched)
        c.stopAll()
        assertNull(store.saved)                // lift clears the record
    }

    @Test fun storeIsWrittenOnlyOnChange() {
        drop()
        val n = store.saves
        hold(5.0, 60)
        assertEquals(n, store.saves)
    }

    // ── Re-drop / change radius / battery at start ────────────────────────────

    @Test fun sameDropRedeliveredKeepsLiveState() {
        drop()
        hold(60.0, 9)
        c.start(0.0, 0.0, 50.0, 0.8)           // MainActivity + service double start
        assertEquals(State.ALARM, c.state)
        assertEquals(HwMode.ALARM, hw.mode)
    }

    @Test fun changeRadiusKeepsPositionAndLatch() {
        drop()
        hold(60.0, 9)
        c.start(0.0, 0.0, 200.0, 0.8)
        assertEquals(200.0, c.radiusM, 0.0)
        assertEquals(0.0, c.lat, 0.0)
        assertEquals(State.ALARM, c.state)     // still latched until muted
        c.mute()
        hold(60.0, 10)
        assertEquals(State.SAFE, c.state)      // 60 m is fine with 200 m
        assertTrue(c.hasFix)
    }

    @Test fun reDropStartsSafeAndSilences() {
        drop()
        hold(60.0, 9)
        c.start(60.0, 0.0, 50.0, 0.8)          // re-drop here
        assertEquals(State.SAFE, c.state)
        assertEquals(HwMode.NONE, hw.mode)
        hold(60.0, 10)
        assertEquals(State.SAFE, c.state)      // now at the new anchor
    }

    @Test fun reDropKeepsTheRealBatteryReading() {
        c.onBattery(15, false)                 // known before the drop
        c.start(0.0, 0.0, 50.0, 0.8)
        assertEquals(15, c.batteryPct)
        assertFalse(c.charging)
        second(5.0)
        assertEquals(State.WARNING, c.state)
    }
}
