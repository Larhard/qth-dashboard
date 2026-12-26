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
        override var soundOk = true
        var retries = 0
        val retryTimes = mutableListOf<Long>()
        var clock: () -> Long = { 0L }
        override fun retrySound() { retries++; retryTimes += clock() }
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

    /** One second: a FORWARDED (fused, Flutter) fix — provider unknown, so it
     *  arrives as a possible Wi-Fi / cell fix, like MainActivity sends it — + tick. */
    private fun fwdSecond(north: Double, acc: Double, ageMs: Long = 0L) {
        now += 1000
        c.onPosition(north, 0.0, acc, fromGps = false, ageMs = ageMs, fromNetwork = true)
        c.tick()
    }

    // ── Setting: Wi-Fi / cell positions count as "having a position" ──────────

    @Test fun withNetworkOnCoarseFixesPreventGpsLossButWarnThatDriftIsUnmeasurable() {
        c.networkCountsAsAlive = true
        drop()
        hold(10.0, 5)                                  // GPS receiver fixes first
        // Receiver silent; Wi-Fi/cell fixes every 10 s at ±800 m.
        repeat(400) { i ->
            now += 1000
            if (i % 10 == 0) c.onPosition(500.0, 0.0, 800.0, fromGps = false, fromNetwork = true)
            c.tick()
        }
        assertEquals(0, c.gpsLostSeconds)
        assertEquals(0, c.level(Cause.GPS))
        assertEquals(0, c.level(Cause.DRAG))           // ±800 m never moves the distance
        assertEquals(1, c.level(Cause.POSITION))       // …but the watch says it is blind
        assertEquals(800.0, c.lastRejectedAccM, 0.0)
        assertEquals(State.WARNING, c.state)
        assertEquals(0, hw.alarmStarts)
    }

    @Test fun withNetworkOnAPreciseWifiFixStillMeasuresDrift() {
        c.networkCountsAsAlive = true
        drop()
        repeat(30) { now += 1000; c.onPosition(70.0, 0.0, 15.0, fromGps = false, fromNetwork = true); c.tick() }
        assertEquals(0, c.level(Cause.GPS))
        assertEquals(2, c.level(Cause.DRAG))
    }

    @Test fun withNetworkOnTotalSilenceIsStillGpsLoss() {
        c.networkCountsAsAlive = true
        drop()
        hold(10.0, 5)
        hold(null, Tuning.Anchor.GPS_ALARM_S + 2)
        assertEquals(2, c.level(Cause.GPS))
    }

    @Test fun withNetworkOnStaleForwardedFixesDoNotCount() {
        c.networkCountsAsAlive = true
        drop()
        hold(10.0, 5)
        repeat(Tuning.Anchor.GPS_WARN_S + 15) { fwdSecond(10.0, 20.0, ageMs = 10 * 60_000L) }
        assertTrue(c.gpsLostSeconds > 0)
    }

    @Test fun withNetworkOffOnlyTheGpsReceiverCounts() {
        c.networkCountsAsAlive = false
        drop()
        hold(10.0, 5)
        repeat(Tuning.Anchor.GPS_WARN_S + 15) {
            now += 1000; c.onPosition(10.0, 0.0, 20.0, fromGps = false, fromNetwork = true); c.tick()
        }
        assertEquals(1, c.level(Cause.GPS))
    }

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

    @Test fun inaccurateGpsReceiverFixesKeepLivenessButNotDistance() {
        // The user rule: a still boat with a working GPS (phone flat / obstructed)
        // reports poor accuracy — that must never become a "GPS lost" alarm.
        drop()
        repeat(290) { now += 1000; c.onPosition(400.0, 0.0, 500.0, fromGps = true); c.tick() }
        assertEquals(0, c.gpsLostSeconds)
        assertEquals(0, c.level(Cause.GPS))
        assertEquals(State.SAFE, c.state)
        assertEquals(0, hw.alarmStarts + hw.warningStarts)
        // From 5 min on: the POSITION warning ("can't measure drift"), still
        // never GPS loss and never an alarm.
        repeat(600) { now += 1000; c.onPosition(400.0, 0.0, 500.0, fromGps = true); c.tick() }
        assertEquals(0, c.level(Cause.GPS))
        assertEquals(1, c.level(Cause.POSITION))
        assertEquals(State.WARNING, c.state)
        assertEquals(0, hw.alarmStarts)
    }

    // ── Liveness from the GPS receiver only (cabin scenario) ──────────────────

    @Test fun cabinFusedOnlyFixesDoNotHideADeadGps() {
        // In a cabin with cell coverage: fused gives 300–1500 m fixes, the GPS
        // receiver gives nothing. Those fixes must not keep "GPS alive".
        drop()
        val accs = doubleArrayOf(300.0, 800.0, 1500.0)
        repeat(59) { fwdSecond(200.0, accs[it % 3]) }
        assertEquals(0, c.level(Cause.GPS))
        repeat(2) { fwdSecond(200.0, 900.0) }
        assertEquals(1, c.level(Cause.GPS))
        assertEquals(State.WARNING, c.state)
        repeat(120) { fwdSecond(200.0, 1200.0) }
        assertEquals(2, c.level(Cause.GPS))
        assertEquals(State.ALARM, c.state)
        assertEquals(0, c.level(Cause.DRAG))       // coarse fixes never moved the distance
        assertFalse(c.hasFix)
    }

    @Test fun freshAccurateForwardedFixesUpdateDistanceOnly() {
        drop()
        hold(5.0, 3)                               // GPS receiver alive
        repeat(10) { fwdSecond(60.0, 8.0, ageMs = 500) }
        assertEquals(60.0, c.distanceM, 1e-9)
        assertEquals(State.ALARM, c.state)          // a real, fresh drag counts
        assertEquals(0, c.level(Cause.GPS))         // 10 s: still inside the grace
    }

    @Test fun staleOrFutureForwardedFixesAreIgnored() {
        drop()
        hold(5.0, 2)
        repeat(5) { fwdSecond(60.0, 8.0, ageMs = 6_000) }      // too old
        assertEquals(5.0, c.distanceM, 1e-9)
        repeat(5) { fwdSecond(61.0, 8.0, ageMs = -3_000) }     // clock skew > 2 s
        assertEquals(5.0, c.distanceM, 1e-9)
        fwdSecond(62.0, 8.0, ageMs = -1_500)                   // small skew: fresh
        assertEquals(62.0, c.distanceM, 1e-9)
    }

    @Test fun forwardedFixWithKnownGpsProviderFeedsLiveness() {
        drop()
        hold(null, 61)
        assertEquals(1, c.level(Cause.GPS))
        now += 1000
        c.onPosition(5.0, 0.0, 900.0, fromGps = true, ageMs = 0)
        assertEquals(0, c.gpsLostSeconds)
    }

    // ── Fix-counted debounce ──────────────────────────────────────────────────

    @Test fun oneOutsideFixThenSilenceIsGpsLossNotDrag() {
        drop()
        hold(5.0, 5)
        second(200.0)                              // one (accurate) outside fix
        hold(null, 61)                             // …then the GPS goes silent
        assertEquals(0, c.level(Cause.DRAG))
        assertEquals(1, c.level(Cause.GPS))
        assertEquals(State.WARNING, c.state)
        hold(null, 120)
        assertEquals(0, c.level(Cause.DRAG))       // never a false DRAG latch
        assertEquals(2, c.level(Cause.GPS))        // the correct cause
        assertEquals(State.ALARM, c.state)
    }

    @Test fun twoOutsideFixesAreNotEnoughEvenAfterLongTime() {
        drop()
        hold(5.0, 3)
        second(200.0)
        repeat(9) { second(null) }
        second(200.0)                              // 2 fixes, 10 s apart
        assertEquals(0, c.level(Cause.DRAG))
        assertEquals(State.SAFE, c.state)
    }

    @Test fun sparseOutsideFixesStillEscalate() {
        drop()
        hold(5.0, 3)
        // An outside fix every 10 s (gaps count at most 3 s each).
        var alarmAt = -1
        for (k in 0 until 8) {
            second(200.0)
            if (c.state == State.ALARM && alarmAt < 0) alarmAt = k
            repeat(9) { second(null) }
        }
        assertEquals(2, c.level(Cause.DRAG))
        assertEquals(3, alarmAt)                   // 4th fix: 3 gaps × 3 s = 9 s ≥ 8 s
    }

    @Test fun positionAgeIsReportedForDisplay() {
        drop()
        hold(5.0, 3)
        hold(null, 30)
        assertEquals(30, c.positionAgeS())
        assertEquals(false, c.snapshot()["positionStale"])
        hold(null, 31)
        assertEquals(true, c.snapshot()["positionStale"])
        second(5.0)
        assertEquals(0, c.positionAgeS())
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

    @Test fun clearedCauseForgetsItsMuteOnlyAfterStayingClear() {
        drop()
        hold(45.0, 5)
        c.mute()
        hold(10.0, 2)                          // back inside briefly: still muted
        assertTrue(c.mutedLevelsForTest()[Cause.DRAG.ordinal] > 0)
        hold(10.0, 60)                         // clear for a minute: forgotten
        assertEquals(0, c.mutedLevelsForTest()[Cause.DRAG.ordinal])
        hold(45.0, 5)
        assertEquals(State.WARNING, c.state)   // a new drag rings
    }

    @Test fun jitterAcrossTheRadiusAfterAMuteDoesNotReRing() {
        // Field report 2026-12-26: mute, then the alarm came back seconds later
        // as GPS jitter took the boat in and out across the radius.
        drop()
        hold(60.0, 9)
        assertEquals(State.ALARM, c.state)
        c.mute()
        assertEquals(State.SAFE, c.state)
        repeat(6) {
            hold(30.0, 3)                      // a few fixes back inside (cleared)
            hold(62.0, 9)                      // outside again, same level
            assertEquals(State.SAFE, c.state)
            assertEquals(HwMode.NONE, hw.mode)
        }
        hold(90.0, 2)                          // really worse (beyond the margin): rings
        assertEquals(State.ALARM, c.state)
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
        // …and a mute at warning is forgotten once clear for a minute, so it
        // rings again (a shorter return keeps it: GPS jitter).
        hold(6.0, 5); c.mute(); hold(1.0, 1); hold(6.0, 5)
        assertEquals(State.SAFE, c.state)
        hold(1.0, 65); hold(6.0, 5)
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

    @Test fun restoredGpsMuteSurvivesUntilAGpsFix() {
        drop()
        hold(5.0, 2)
        hold(null, 181)
        assertEquals(State.ALARM, c.state)
        c.mute()
        assertEquals(2, store.saved!!.mutedLevels[Cause.GPS.ordinal])
        reset(keepStore = true)
        c.start(0.0, 0.0, 50.0, 0.8)
        c.onBattery(80, false)
        hold(null, 20)                             // no evidence yet: keep the mute
        assertEquals(2, store.saved!!.mutedLevels[Cause.GPS.ordinal])
        hold(null, 170)                            // still lost, at the muted level
        assertEquals(2, c.level(Cause.GPS))
        assertTrue(c.isMuted(Cause.GPS))
        assertEquals(State.SAFE, c.state)
        second(5.0)                                // a GPS fix: positive evidence…
        assertEquals(2, store.saved!!.mutedLevels[Cause.GPS.ordinal])
        hold(5.0, 60)                              // …kept for a minute of it
        assertEquals(0, store.saved!!.mutedLevels[Cause.GPS.ordinal])
    }

    @Test fun restoredBatteryMuteSurvivesUntilAReading() {
        drop()
        c.onBattery(5, false)
        assertEquals(State.ALARM, c.state)
        c.mute()
        reset(keepStore = true)                    // battery unknown in the new process
        c.start(0.0, 0.0, 50.0, 0.8)
        hold(5.0, 5)
        assertEquals(2, store.saved!!.mutedLevels[Cause.BATTERY.ordinal])
        c.onBattery(5, false)
        assertTrue(c.isMuted(Cause.BATTERY))
        assertEquals(State.SAFE, c.state)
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

    @Test fun changeRadiusWithMutedDrag() {
        drop()
        hold(60.0, 9)
        c.mute()
        c.start(0.0, 0.0, 55.0, 0.8)               // still outside the new radius
        assertTrue(store.saved!!.mutedLevels[Cause.DRAG.ordinal] > 0)
        hold(60.0, 12)
        assertTrue(c.isMuted(Cause.DRAG))
        assertEquals(State.SAFE, c.state)
        c.start(0.0, 0.0, 200.0, 0.8)              // now well inside: the mute goes
        assertEquals(0, store.saved!!.mutedLevels[Cause.DRAG.ordinal])
        c.start(0.0, 0.0, 50.0, 0.8)               // back to 50 m: rings again
        hold(60.0, 9)
        assertEquals(State.ALARM, c.state)
    }

    @Test fun sameAnchorToleranceBoundary() {
        val tol = Tuning.Anchor.SAME_ANCHOR_TOL_DEG
        assertTrue(c.near(0.0, 0.0, tol * 0.99, 0.0))
        assertTrue(c.near(0.0, 0.0, 0.0, -tol * 0.99))
        assertFalse(c.near(0.0, 0.0, tol * 1.01, 0.0))
        assertFalse(c.near(0.0, 0.0, 0.0, tol))
        drop()
        hold(60.0, 9)
        c.start(tol * 0.99, 0.0, 50.0, 0.8)        // same drop re-delivered
        assertEquals(State.ALARM, c.state)
        c.start(tol * 2, 0.0, 50.0, 0.8)           // a different anchor
        assertEquals(State.SAFE, c.state)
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

    // ── Mute: only what the user saw ──────────────────────────────────────────

    @Test fun muteRacingANewCauseLetsTheNewCauseRing() {
        drop()
        c.onBattery(15, false)                     // UI shows: WARNING, BATTERY 1
        hold(60.0, 9)                              // meanwhile DRAG reaches ALARM
        assertEquals(State.ALARM, c.state)
        c.mute(intArrayOf(0, 0, 1), State.WARNING.ordinal)
        assertTrue(c.isMuted(Cause.BATTERY))
        assertFalse(c.isMuted(Cause.DRAG))
        assertEquals(State.ALARM, c.state)
        assertEquals(HwMode.ALARM, hw.mode)
    }

    @Test fun muteAtShownLevelReRingsWhenItWorsened() {
        drop()
        hold(45.0, 5)                              // UI shows DRAG warning
        hold(60.0, 9)                              // native is at ALARM now
        c.mute(intArrayOf(1, 0, 0), State.WARNING.ordinal)
        assertFalse(c.isMuted(Cause.DRAG))         // muted at 1 < 2: rings
        assertEquals(State.ALARM, c.state)
        c.mute(intArrayOf(2, 0, 0), State.ALARM.ordinal)
        assertEquals(State.SAFE, c.state)
    }

    @Test fun warningMuteDoesNotReleaseAnUnseenLatch() {
        drop()
        hold(60.0, 9)                              // latched ALARM
        hold(0.0, 3)                               // cause cleared, still latched
        c.mute(intArrayOf(0, 0, 0), State.WARNING.ordinal)
        assertEquals(State.ALARM, c.state)
        c.mute(intArrayOf(0, 0, 0), State.ALARM.ordinal)
        assertEquals(State.SAFE, c.state)
    }

    // ── Reminders / final battery step / re-arm cap ───────────────────────────

    @Test fun mutedAlarmRemindsAfterFifteenMinutes() {
        drop()
        hold(60.0, 9)
        c.mute()
        val remindS = (Tuning.Anchor.MUTE_REMIND_MS / 1000).toInt()
        hold(60.0, remindS - 2)
        assertEquals(State.SAFE, c.state)
        hold(60.0, 3)
        assertEquals(State.ALARM, c.state)
        assertEquals(HwMode.ALARM, hw.mode)
    }

    @Test fun mutedWarningDoesNotRemind() {
        drop()
        hold(45.0, 5)
        c.mute()
        hold(45.0, (Tuning.Anchor.MUTE_REMIND_MS / 1000).toInt() + 60)
        assertEquals(State.SAFE, c.state)
    }

    @Test fun mutedBatteryRingsAtTheFinalStepAndEachPercentBelow() {
        drop()
        c.onBattery(7, false); assertEquals(State.ALARM, c.state)
        c.mute()
        c.onBattery(5, false); assertEquals(State.SAFE, c.state)
        c.onBattery(4, false); assertEquals(State.SAFE, c.state)
        c.onBattery(3, false); assertEquals(State.ALARM, c.state)
        c.mute()
        c.onBattery(3, false); assertEquals(State.SAFE, c.state)
        c.onBattery(2, false); assertEquals(State.ALARM, c.state)
        c.mute()
        c.onBattery(1, false); assertEquals(State.ALARM, c.state)
    }

    @Test fun dragReArmMarginIsCapped() {
        c.start(0.0, 0.0, 30.0, 0.8);   assertEquals(20.0, c.muteDragRearmMarginM(), 1e-9)
        c.start(0.0, 0.0, 60.0, 0.8);   assertEquals(30.0, c.muteDragRearmMarginM(), 1e-9)
        c.start(0.0, 0.0, 1000.0, 0.8); assertEquals(50.0, c.muteDragRearmMarginM(), 1e-9)
        c.stopAll()
        drop(radius = 400.0)
        hold(400.0, 9)
        c.mute()
        hold(449.0, 5); assertEquals(State.SAFE, c.state)
        hold(451.0, 1); assertEquals(State.ALARM, c.state)
    }

    // ── Siren self-check ──────────────────────────────────────────────────────

    @Test fun sirenThatFailsToStartIsRetriedWithBackoffAndALimit() {
        hw.clock = { now }
        hw.soundOk = false
        drop()
        hold(60.0, 9)
        assertEquals(HwMode.ALARM, hw.mode)
        val t0 = now
        hold(60.0, 300)
        assertEquals(Tuning.Anchor.HW_RETRY_MAX, hw.retries)
        val gaps = hw.retryTimes.zipWithNext { a, b -> b - a }
        assertTrue("backoff grows: $gaps", gaps.zipWithNext().all { (a, b) -> b > a })
        assertTrue(hw.retryTimes.first() - t0 >= Tuning.Anchor.HW_RETRY_BASE_MS - 1000)
        assertEquals(false, c.snapshot()["soundOk"])
    }

    @Test fun workingSirenIsNeverRetried() {
        drop()
        hold(60.0, 60)
        assertEquals(0, hw.retries)
        assertEquals(1, hw.alarmStarts)
    }

    // ── Service notification keys (pure; JVM-testable) ────────────────────────

    @Test fun notificationKeys() {
        assertNull(AnchorMonitorService.statusContent(c))           // inactive: cancel
        assertNull(AnchorMonitorService.alarmKey(c))
        drop()
        hold(5.0, 3)
        assertNotNull(AnchorMonitorService.statusContent(c))
        assertNull(AnchorMonitorService.alarmKey(c))            // SAFE: no alarm notif
        hold(60.0, 9)
        val k1 = AnchorMonitorService.alarmKey(c)
        hold(70.0, 3)
        assertEquals(k1, AnchorMonitorService.alarmKey(c))      // distance alone: same
        assertTrue(AnchorMonitorService.reasonText(c).startsWith("Dragging 70 m"))
        c.onBattery(5, false)
        assertTrue(AnchorMonitorService.alarmKey(c) != k1)       // new cause: re-alert
        c.mute()
        assertNull(AnchorMonitorService.alarmKey(c))
        assertTrue(AnchorMonitorService.reasonText(c, muted = true).contains("Battery low: 5 %"))
        c.stopAll()                                             // lift / ACTION_STOP
        assertNull(AnchorMonitorService.statusContent(c))           // never re-post "Active"
    }

    @Test fun ridingTextIsHonestAboutAStalePosition() {
        drop()
        assertEquals("Waiting for a GPS position…", AnchorMonitorService.ridingText(c))
        hold(12.0, 2)
        assertTrue(AnchorMonitorService.ridingText(c).startsWith("Riding — 12 m"))
        hold(null, 61)
        assertTrue(AnchorMonitorService.ridingText(c).startsWith("Position 61 s old"))
    }

    // Same wording as the app's banner / alarm screen (AnchorService.reasons), per level.
    @Test fun notificationWordingMatchesTheBannerPerLevel() {
        drop(radius = 60.0, warn = 0.8)
        hold(58.0, 6)                                           // warning band (48..60 m)
        assertEquals(State.WARNING, c.state)
        assertEquals("Near the limit: 58 m of 60 m", AnchorMonitorService.reasonText(c))
        assertEquals("⚓ Anchor Warning" to "Near the limit: 58 m of 60 m",
            AnchorMonitorService.statusContent(c))
        hold(70.0, 10)
        assertEquals(State.ALARM, c.state)
        assertEquals("Dragging 70 m (radius 60 m)", AnchorMonitorService.reasonText(c))
        c.onBattery(15, false)
        assertTrue(AnchorMonitorService.reasonText(c).endsWith("Battery low: 15 %"))
    }

    // Status notification re-post decision: only on a visible change; the shown
    // distance follows GPS jitter only in >= 2 m steps or every 5 s.
    @Test fun statusNotificationIsNotRepostedOnJitter() {
        val g = AnchorMonitorService.StatusNotifGate(jumpM = 10, minIntervalMs = 5_000L)
        fun riding(d: Int) = "⚓ Anchor Active" to "Riding — $d m of 50 m"
        var t = 0L
        var posts = 0
        fun feed(live: Int, title: String = "⚓ Anchor Active"): Int {
            val d = g.distanceToShow(live, t)
            val content = if (title == "⚓ Anchor Active") riding(d) else title to "Near the limit: $d m of 50 m"
            if (g.shouldPost(content, d, t)) posts++
            return d
        }
        assertEquals(12, feed(12)); assertEquals(1, posts)        // first: always posts
        // Steady SAFE with ±1 m jitter, 1 Hz for 60 s: at most one post per 5 s.
        for (i in 1..60) { t += 1000; feed(if (i % 2 == 0) 12 else 13) }
        assertTrue("posts=$posts", posts <= 1 + 60 / 5)
        // Identical content is never re-posted, however long it lasts.
        val before = posts
        for (i in 1..30) { t += 1000; feed(12) }
        assertTrue(posts - before <= 1)                           // at most the 13 -> 12 settle
        val settled = posts
        for (i in 1..30) { t += 1000; feed(12) }
        assertEquals(settled, posts)
        // A jump of >= 10 m posts at once.
        t += 1000
        assertEquals(25, feed(25)); assertEquals(settled + 1, posts)
        // A smaller change (even 4 m) right after a post is held back…
        t += 1000
        assertEquals(25, feed(29)); assertEquals(settled + 1, posts)
        // …and shown once 5 s have passed since the last post.
        t += 4000
        assertEquals(29, feed(29)); assertEquals(settled + 2, posts)
        // A level change posts at once, even within the jitter window.
        t += 500
        feed(16, title = "⚓ Anchor Warning"); assertEquals(settled + 3, posts)
        // Reset (notification cancelled): the next content posts again.
        g.reset()
        t += 100
        feed(16, title = "⚓ Anchor Warning"); assertEquals(settled + 4, posts)
    }

    @Test fun statusNotificationRateWithHarshJitter() {
        // Emulator-style independent ±5 m jitter around 20 m, 1 Hz for 120 s:
        // still at most one post per 5 s.
        val g = AnchorMonitorService.StatusNotifGate(jumpM = 10, minIntervalMs = 5_000L)
        val rnd = java.util.Random(7)
        var posts = 0
        for (i in 0 until 120) {
            val t = i * 1000L
            val d = g.distanceToShow(20 + rnd.nextInt(11) - 5, t)
            if (g.shouldPost("⚓ Anchor Active" to "Riding — $d m of 50 m", d, t)) posts++
        }
        assertTrue("posts=$posts", posts <= 1 + 120 / 5)
    }

    // ── POSITION cause: fixes arrive but none passes the distance gate ────────

    private fun poor(seconds: Int, acc: Double = 120.0) = repeat(seconds) { second(5.0, acc) }

    @Test fun inaccurateFixesFor5MinRaiseAWarningNeverAnAlarm() {
        drop()                                       // gate = max(50, 50) = 50 m
        poor(Tuning.Anchor.STALE_POSITION_WARN_MS.toInt() / 1000 - 2)
        assertEquals(State.SAFE, c.state)
        assertEquals(0, c.level(Cause.POSITION))
        poor(3)
        assertEquals(State.WARNING, c.state)
        assertEquals(1, c.level(Cause.POSITION))
        assertEquals(0, c.level(Cause.GPS))          // liveness untouched
        assertEquals(0, c.level(Cause.DRAG))
        assertEquals(1, c.snapshot()["posLevel"])
        assertEquals("Can't measure drift — position too inaccurate (±120 m)",
            AnchorMonitorService.reasonText(c))
        poor(30 * 60)                                // never escalates
        assertEquals(State.WARNING, c.state)
        assertEquals(0, hw.alarmStarts)
        assertEquals(HwMode.WARNING, hw.mode)
    }

    @Test fun aGatedFixClearsThePositionWarning() {
        drop()
        hold(5.0, 3)                                 // measured at first
        poor(301)
        assertEquals(1, c.level(Cause.POSITION))
        second(6.0, acc = 8.0)                       // one gated fix
        assertEquals(0, c.level(Cause.POSITION))
        assertEquals(State.SAFE, c.state)
        assertEquals(HwMode.NONE, hw.mode)
    }

    @Test fun noFixesAtAllIsOnlyGpsLoss() {
        drop()
        hold(5.0, 2)
        hold(null, 400)
        assertEquals(2, c.level(Cause.GPS))
        assertEquals(0, c.level(Cause.POSITION))
        // Never any fix since the drop: GPS loss only, too.
        reset(); drop()
        hold(null, 400)
        assertEquals(2, c.level(Cause.GPS))
        assertEquals(0, c.level(Cause.POSITION))
        // Inaccurate fixes, then silence: the GPS cause takes over, POSITION drops.
        reset(); drop()
        poor(301)
        assertEquals(1, c.level(Cause.POSITION))
        hold(null, Tuning.Anchor.GPS_NOFIX_GRACE_S + 1)
        assertEquals(0, c.level(Cause.POSITION))
    }

    @Test fun mutedPositionWarningRemindsAfter15Min() {
        drop()
        poor(301)
        assertEquals(State.WARNING, c.state)
        val starts = hw.warningStarts
        c.mute(intArrayOf(0, 0, 0, 1), State.WARNING.ordinal)
        assertEquals(State.SAFE, c.state)
        assertTrue(c.isMuted(Cause.POSITION))
        assertEquals(true, c.snapshot()["mutedPos"])
        poor((Tuning.Anchor.MUTE_REMIND_MS / 1000).toInt() - 5)
        assertEquals(State.SAFE, c.state)
        poor(6)
        assertEquals(State.WARNING, c.state)          // reminder
        assertFalse(c.isMuted(Cause.POSITION))
        assertTrue(hw.warningStarts > starts)
        assertEquals(0, hw.alarmStarts)
        // A mute that did not include POSITION leaves it ringing.
        c.mute(intArrayOf(0, 0, 0, 0), State.WARNING.ordinal)
        assertEquals(State.WARNING, c.state)
    }
}
