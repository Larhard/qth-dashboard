package com.elgassia.qthdashboard

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.location.Location
import android.os.BatteryManager
import android.os.SystemClock
import kotlin.math.max
import kotlin.math.min

/**
 * Single source of truth for the anchor alarm — a latching state machine.
 *
 * Owned by no single component: [AnchorMonitorService] feeds it GPS / battery /
 * ticks, and [MainActivity] bridges it to Flutter.  Everything runs on the one main
 * thread (the service and activity share it), so there is no locking and no race.
 *
 * Design goals (bulletproof reliability — false alarms make the feature unusable):
 *
 *   • LIVENESS IS DECOUPLED FROM PRECISION, AND COMES FROM THE GPS RECEIVER ONLY.
 *     Any fix from the GPS receiver — at *any* accuracy — proves it is alive and
 *     resets the GPS-loss timer.  Fused / wifi / cell fixes forwarded from Flutter
 *     never do (in a cabin with cell coverage they would hide a dead GPS forever).
 *     "GPS lost" is decided purely by liveness: no GPS fix for a sustained time.
 *
 *   • DISTANCE uses a LENIENT accuracy gate (so real drag is never missed) that
 *     still rejects clearly-broken fixes; forwarded fixes must also be fresh.
 *     A DEBOUNCE counted in FIXES (≥ 3 usable out-of-range fixes spanning the
 *     debounce time; the time advances only while fixes keep arriving) means a
 *     single bad fix — or one outside fix followed by GPS silence — can never
 *     latch the alarm.
 *
 *   • Position level has HYSTERESIS — jitter at the boundary can't chatter.  The
 *     margin is capped so the clear threshold is always above 0 m (a 10 m radius
 *     with a 50 % warning would otherwise never clear).
 *
 *   • The ALARM state LATCHES: once raised it stays until the user mutes it
 *     (3-second hold) — returning inside the radius does NOT silence it.
 *
 *   • INACCURATE POSITION (cause POSITION, WARNING level only, never an alarm):
 *     the GPS receiver is alive (fixes keep arriving) but no fix has passed the
 *     distance gate for [Tuning.Anchor.STALE_POSITION_WARN_MS] — the watch cannot
 *     measure drift.  Not raised while GPS loss is active (no fixes at all: that
 *     is the GPS cause); clears on the first gated fix.  It changes neither the
 *     liveness nor the drag logic.
 *
 *   • MUTE IS PER CAUSE (DRAG, GPS_LOSS, BATTERY, POSITION) and covers only what the user
 *     SAW: the UI sends the causes + levels it showed, and only those are muted, at
 *     ≤ the shown level.  A cause that was not muted, or a muted cause that gets
 *     WORSE, rings again; a cause that clears forgets its mute.  A muted ALARM-level
 *     cause (and the warning-only POSITION cause, which never escalates on its own)
 *     re-rings as a reminder after [Tuning.Anchor.MUTE_REMIND_MS]; a muted
 *     battery alarm re-rings at the final battery step.
 *
 *   • HARDWARE INVARIANT: on every evaluation the alarm hardware is made to match
 *     the state (a quiet test tone is overridden the moment a real alarm exists,
 *     and nothing outside the controller can silence a real alarm).  A siren whose
 *     audio did not actually start is retried with backoff.
 *
 *   • The latch and the mute records are PERSISTED ([store]) and restored when the
 *     same anchor is started again in a fresh process (sticky restart, reboot,
 *     relaunch), so a latched alarm survives a process kill.
 *
 * State ordinals match the Dart AnchorAlarmLevel enum: SAFE=0, WARNING=1, ALARM=2.
 */
object AnchorController {

    enum class State { SAFE, WARNING, ALARM }

    /** The independent alarm causes (index into the per-cause arrays). */
    enum class Cause { DRAG, GPS, BATTERY, POSITION }

    /** Number of causes (size of the per-cause arrays). */
    val CAUSES = Cause.values().size

    /** What the hardware driver is doing right now. */
    enum class HwMode { NONE, WARNING, ALARM, TEST }

    /** The alarm hardware ([AnchorAlarmManager] in production; a fake in tests). */
    interface Hardware {
        val mode: HwMode
        /** The audio the current mode needs is really playing (false: AudioTrack
         *  failed to start). Only meaningful in ALARM mode. */
        val soundOk: Boolean get() = true
        /** Try to start the siren audio again (ALARM mode only). */
        fun retrySound() {}
        fun startWarning()
        fun startAlarm()
        /** Quiet test tone. Only called by the controller when nothing real rings. */
        fun startTest()
        /** Stops the hardware only if it is playing the TEST tone. */
        fun stopTest()
        fun stop()
    }

    /** The persisted part of the live state: latch + mute records, per anchor. */
    data class Persisted(
        val lat: Double,
        val lon: Double,
        val latched: Boolean,
        val mutedLevels: IntArray,     // per Cause ordinal; 0 = not muted
        val muteDragDistM: Double,
        /** clock() when each cause was muted (reminder timer); 0 = unknown. */
        val mutedAtMs: LongArray = LongArray(Cause.values().size),
        /** Battery % when BATTERY was muted (final-step re-ring). */
        val muteBattPct: Int = 100,
    ) {
        override fun equals(other: Any?): Boolean =
            other is Persisted && lat == other.lat && lon == other.lon &&
                latched == other.latched && mutedLevels.contentEquals(other.mutedLevels) &&
                muteDragDistM == other.muteDragDistM &&
                mutedAtMs.contentEquals(other.mutedAtMs) && muteBattPct == other.muteBattPct
        override fun hashCode(): Int =
            ((lat.hashCode() * 31 + lon.hashCode()) * 31 + latched.hashCode()) * 31 +
                mutedLevels.contentHashCode()
    }

    /** Where [Persisted] lives (the service's SharedPreferences in production). */
    interface Store {
        fun load(): Persisted?
        fun save(p: Persisted?)
    }

    // ── Injection points (defaults are the Android implementations) ────────────
    /** Monotonic milliseconds. */
    var clock: () -> Long = { SystemClock.elapsedRealtime() }
    /** (lat1, lon1, lat2, lon2) → [distance m, initial bearing deg]. */
    var distanceFn: (Double, Double, Double, Double) -> DoubleArray = { a, b, c, d ->
        val r = FloatArray(2)
        Location.distanceBetween(a, b, c, d, r)
        doubleArrayOf(r[0].toDouble(), r[1].toDouble())
    }
    var hardware: Hardware? = null
    var store: Store? = null

    // ── Configuration ────────────────────────────────────────────────────────
    @Volatile var active = false;  private set
    @Volatile var lat = 0.0;       private set
    @Volatile var lon = 0.0;       private set
    @Volatile var radiusM = 50.0;  private set   // 10..1000
    @Volatile var warnFrac = 0.80; private set

    // ── Live state ────────────────────────────────────────────────────────────
    @Volatile var distanceM = 0.0;     private set
    @Volatile var bearingDeg = 0.0;    private set
    @Volatile var gpsLostSeconds = 0;  private set
    /** Why the receiver is silent ([GpsHealth.hint]), set by the service while
     *  GPS is lost; "" otherwise. Text only — never affects the levels. */
    @Volatile var gpsHint = ""
    /** User setting (default on): Wi-Fi / cell positions also prove the watch
     *  still has a position, so only a total loss of position raises the
     *  GPS-loss cause.  Their distance still passes the accuracy gate, so
     *  coarse fixes alone end in the POSITION warning ("can't measure drift").
     *  Off = only the GPS receiver counts (the strict 2026-12-23 rule). */
    @Volatile var networkCountsAsAlive = true
    @Volatile var hasFix = false;      private set
    @Volatile var state = State.SAFE;  private set
    @Volatile var batteryPct = 100;    private set
    @Volatile var charging = true;     private set
    /** The foreground service could not start (Android refused it): the watch is
     *  NOT running.  Set by the service / MainActivity, shown by the UI. */
    @Volatile var watchFailed = false

    /** Current level (0/1/2) of each cause — debounced for DRAG. */
    private val levels = IntArray(CAUSES)
    /** Severity each cause was muted at (0 = not muted). */
    private val mutedLevels = IntArray(CAUSES)
    /** Drag distance when DRAG was muted (re-rings if it grows past the margin). */
    private var muteDragDistM = 0.0
    /** clock() when each cause was muted (reminder for muted ALARM-level causes). */
    private val mutedAtMs = LongArray(CAUSES)
    /** clock() since when each muted cause has been continuously clear (0 = not
     *  clear).  Its mute is forgotten only after MUTE_FORGET_CLEAR_MS of that —
     *  GPS jitter across the radius must not re-ring a muted alarm a few
     *  seconds later (field report 2026-12-26).  Not persisted: after a
     *  restart the wait simply starts again. */
    private val clearSinceMs = LongArray(CAUSES)
    /** Battery % when BATTERY was muted (re-rings at the final step below it). */
    private var muteBattPct = 100
    /** ALARM latched (until mute() or lift). */
    private var latched = false

    fun level(c: Cause): Int = levels[c.ordinal]

    /** Muted level per cause (tests). */
    internal fun mutedLevelsForTest(): IntArray = mutedLevels.copyOf()
    /** A cause is muted: it is active and its mute still covers it. */
    fun isMuted(c: Cause): Boolean = levels[c.ordinal] > 0 && mutedLevels[c.ordinal] > 0
    /** Muted while at least one cause is still active ("muted and outside"). */
    val muted: Boolean get() = Cause.values().any { isMuted(it) }

    // ── Internal ───────────────────────────────────────────────────────────────
    private var posLevel = 0                 // effective (debounced) position level
    private var lastFixElapsed = 0L          // clock() of the last GPS-RECEIVER fix (liveness)
    private var lastGatedFixMs = 0L          // clock() of the last fix that updated the distance
    private var armedMs = 0L                 // clock() when this anchor was armed (POSITION reference)
    /** Accuracy (m) of the last GPS fix the distance gate rejected (for the text). */
    @Volatile var lastRejectedAccM = 0.0; private set
    // Fix-counted debounce: out-of-range fixes in a row and the fix time they span.
    private var posWarnFixes = 0;  private var posWarnAccMs = 0L
    private var posAlarmFixes = 0; private var posAlarmAccMs = 0L
    // Siren self-check retries (see Tuning.Anchor.HW_RETRY_*).
    private var hwRetries = 0
    private var hwNextRetryMs = 0L
    private var batteryKnown = false
    private var rawPosLevel = 0              // last raw (pre-debounce) position level
    private var fixSinceStart = false        // a fix arrived since this (re)start
    private var lastPersisted: Persisted? = null

    /** Service sets this to refresh its notification on every state change. */
    var onStateChanged: (() -> Unit)? = null
    /** Service sets this to bring the UI up when WARNING / ALARM is first raised. */
    var onAlarmEscalated: (() -> Unit)? = null

    // All tunables live in Tuning.Anchor (see Tuning.kt).
    private val T = Tuning.Anchor

    // ── Lifecycle ──────────────────────────────────────────────────────────────

    /** Production entry: wires the process-singleton hardware, the prefs store and
     *  the current (sticky) battery reading, then [start]s. */
    fun start(ctx: Context, lat: Double, lon: Double, radiusM: Double, warnFrac: Double) {
        hardware = AnchorAlarmManager.getInstance(ctx)
        store = AnchorMonitorService.PrefsStore(ctx.applicationContext)
        readBattery(ctx)?.let { (pct, chg) -> setBatteryQuietly(pct, chg) }
        start(lat, lon, radiusM, warnFrac)
    }

    /**
     * Arm (or re-configure) the anchor.
     *
     * start() is delivered TWICE for one drop — once in-process by MainActivity (so
     * the alarm arms instantly) and once by the service (for survival) — and again
     * on every app relaunch / sticky restart / reboot.  So:
     *   • same position + same radius  → keep the LIVE state untouched;
     *   • same position, new radius    → "Change radius": keep fix, GPS liveness,
     *                                     latch and mutes; restart the debounce;
     *   • fresh process, persisted record for this position → restore latch + mutes;
     *   • anything else                → a NEW anchor: reset to SAFE, silence.
     */
    fun start(lat: Double, lon: Double, radiusM: Double, warnFrac: Double) {
        val coercedRadius = radiusM.coerceIn(T.RADIUS_MIN_M, T.RADIUS_MAX_M)
        val coercedWarn = warnFrac.coerceIn(T.WARN_FRAC_MIN, T.WARN_FRAC_MAX)
        val samePos = active && near(this.lat, this.lon, lat, lon)
        if (samePos) {
            val sameCfg = Math.abs(this.radiusM - coercedRadius) < 0.5 &&
                Math.abs(this.warnFrac - coercedWarn) < 1e-3
            if (!sameCfg) {
                // Change radius: the boat has not moved relative to the anchor.
                this.radiusM = coercedRadius; this.warnFrac = coercedWarn
                resetDebounce()
                // Re-derive the raw level against the NEW limits (no hysteresis):
                // a muted DRAG that is still outside keeps its mute (no positive
                // evidence of clearing); one now inside forgets it.
                rawPosLevel = rawPositionLevel()
                levels[Cause.DRAG.ordinal] = 0
                // A deliberate change, not jitter: inside now → the mute goes at
                // once (no MUTE_FORGET_CLEAR_MS wait).
                if (hasFix && rawPosLevel == 0) clearMute(Cause.DRAG)
                evaluate()
            } else {
                onStateChanged?.invoke()
            }
            return
        }

        val restored = store?.load()?.takeIf { near(it.lat, it.lon, lat, lon) }
        this.lat = lat; this.lon = lon
        this.radiusM = coercedRadius
        this.warnFrac = coercedWarn
        active = true
        distanceM = 0.0; bearingDeg = 0.0
        gpsLostSeconds = 0; gpsHint = ""; hasFix = false
        state = State.SAFE
        resetDebounce()
        clearMutes(); latched = false
        if (!batteryKnown) { batteryPct = 100; charging = true }
        lastFixElapsed = clock(); lastGatedFixMs = 0L
        armedMs = clock(); lastRejectedAccM = 0.0
        hwRetries = 0; hwNextRetryMs = 0L
        lastPersisted = null
        rawPosLevel = 0; fixSinceStart = false
        if (restored != null) {
            // Same anchor in a fresh process: a latched alarm keeps ringing until it
            // is muted or the anchor is lifted; mutes keep covering their causes.
            latched = restored.latched
            val now = clock()
            for (i in 0 until CAUSES) {
                mutedLevels[i] = restored.mutedLevels.getOrElse(i) { 0 }
                // elapsedRealtime restarts at a reboot: a time "in the future" (or
                // unknown) restarts the reminder period from now.
                val at = restored.mutedAtMs.getOrElse(i) { 0L }
                mutedAtMs[i] = if (mutedLevels[i] > 0) (if (at in 1..now) at else now) else 0L
            }
            muteDragDistM = restored.muteDragDistM
            muteBattPct = restored.muteBattPct
            if (latched) state = State.ALARM
            lastPersisted = restored
            applyHardware()
            if (state == State.ALARM) onAlarmEscalated?.invoke()
            onStateChanged?.invoke()
            return
        }
        // A new anchor starts SAFE: silence anything the previous state was
        // sounding, so the siren never plays while the UI shows SAFE.
        hardware?.stop()
        persist()
        onStateChanged?.invoke()
    }

    fun stopAll() {
        active = false
        state = State.SAFE
        resetDebounce()
        gpsLostSeconds = 0; gpsHint = ""; hasFix = false; lastGatedFixMs = 0L
        clearMutes(); latched = false
        watchFailed = false
        hardware?.stop()
        store?.save(null); lastPersisted = null
        onStateChanged?.invoke()
    }

    internal fun near(aLat: Double, aLon: Double, bLat: Double, bLon: Double) =
        Math.abs(aLat - bLat) < T.SAME_ANCHOR_TOL_DEG && Math.abs(aLon - bLon) < T.SAME_ANCHOR_TOL_DEG

    private fun resetDebounce() {
        posLevel = 0; rawPosLevel = 0
        posWarnFixes = 0; posWarnAccMs = 0L
        posAlarmFixes = 0; posAlarmAccMs = 0L
        levels[Cause.DRAG.ordinal] = 0
    }

    private fun clearMutes() {
        levels.fill(0); mutedLevels.fill(0); mutedAtMs.fill(0L); clearSinceMs.fill(0L)
        muteDragDistM = 0.0; muteBattPct = 100
    }

    private fun clearMute(c: Cause) {
        val i = c.ordinal
        mutedLevels[i] = 0; mutedAtMs[i] = 0L; clearSinceMs[i] = 0L
        if (c == Cause.DRAG) muteDragDistM = 0.0
        if (c == Cause.BATTERY) muteBattPct = 100
    }

    // ── Inputs ──────────────────────────────────────────────────────────────────

    /**
     * A position fix.  [accuracyM] = horizontal accuracy in metres (<0 if unknown).
     *
     * [fromGps] = the fix comes from the GPS receiver (the service's GPS_PROVIDER
     * listener, or a forwarded fix whose provider is known to be gps).  Only those
     * reset the liveness timer — at ANY accuracy (a working receiver on a still
     * boat reports fluctuating accuracy; treating that as "lost" caused regular
     * false alarms).  A forwarded fused fix may be wifi / cell: it never proves the
     * GPS is alive.
     *
     * The distance is updated only from a usable fix: within the lenient accuracy
     * gate and, for a forwarded fix, fresh ([ageMs] within the FWD_FIX limits).
     * Each usable fix advances the fix-counted debounce.
     */
    fun onPosition(lat: Double, lon: Double, accuracyM: Double = -1.0,
                   fromGps: Boolean = true, ageMs: Long = 0L, fromNetwork: Boolean = false) {
        if (!active) return
        val now = clock()
        val fresh = fromGps || (ageMs <= T.FWD_FIX_MAX_AGE_MS && ageMs >= -T.FWD_FIX_MAX_FUTURE_MS)
        val alive = fromGps || (fromNetwork && networkCountsAsAlive && fresh)
        if (alive) {
            lastFixElapsed = now
            gpsLostSeconds = 0
            gpsHint = ""
            fixSinceStart = true
        }
        val gate = max(radiusM, T.POS_GATE_FLOOR_M)
        if (fresh && (accuracyM < 0 || accuracyM <= gate)) {
            val d = distanceFn(lat, lon, this.lat, this.lon)
            distanceM = d[0]
            bearingDeg = (d[1] + 360.0) % 360.0
            hasFix = true
            onUsableFix(now)
        } else if (alive && accuracyM > gate) {
            lastRejectedAccM = accuracyM   // only for the POSITION cause's text
        }
        evaluate()
    }

    /**
     * Advance the fix-counted debounce with the distance just updated.  The time
     * accrued is the span of the out-of-range fixes, each gap capped at
     * POS_FIX_GAP_CAP_MS — so it advances only while fixes keep arriving (GPS
     * silence freezes it), and sparse fixes still escalate, just a bit later.
     */
    private fun onUsableFix(now: Long) {
        val dt = if (lastGatedFixMs > 0L) min(now - lastGatedFixMs, T.POS_FIX_GAP_CAP_MS).coerceAtLeast(0L) else 0L
        lastGatedFixMs = now
        val raw = rawPositionLevel()
        rawPosLevel = raw
        if (raw >= 2) {
            if (posAlarmFixes == 0) posAlarmAccMs = 0L else posAlarmAccMs += dt
            posAlarmFixes++
        } else { posAlarmFixes = 0; posAlarmAccMs = 0L }
        if (raw >= 1) {
            if (posWarnFixes == 0) posWarnAccMs = 0L else posWarnAccMs += dt
            posWarnFixes++
        } else { posWarnFixes = 0; posWarnAccMs = 0L }
        val n = T.POS_DEBOUNCE_MIN_FIXES
        posLevel = when {
            posAlarmFixes >= n && posAlarmAccMs >= T.POS_ALARM_DEBOUNCE_MS -> 2
            posWarnFixes  >= n && posWarnAccMs  >= T.POS_WARN_DEBOUNCE_MS  -> 1
            else -> 0
        }
    }

    /** Seconds since the last fix that updated the distance (0 without a fix). */
    fun positionAgeS(): Int =
        if (!hasFix || lastGatedFixMs == 0L) 0 else ((clock() - lastGatedFixMs) / 1000L).toInt()

    /** Battery state from the service's ACTION_BATTERY_CHANGED receiver. */
    fun onBattery(pct: Int, charging: Boolean) {
        setBatteryQuietly(pct, charging)
        evaluate()
    }

    private fun setBatteryQuietly(pct: Int, charging: Boolean) {
        this.batteryPct = pct
        this.charging = charging
        batteryKnown = true
    }

    /** Periodic 1 Hz tick — re-derives the GPS-loss duration (pure liveness).
     *  It does NOT re-evaluate the (possibly stale) distance: the position level
     *  only moves on a usable fix. */
    fun tick() {
        if (!active) return
        val noFix = ((clock() - lastFixElapsed) / 1000L).toInt()
        gpsLostSeconds = if (noFix > T.GPS_NOFIX_GRACE_S) noFix else 0
        evaluate()
    }

    /**
     * User acknowledged (3-second hold).
     *
     * [shownLevels] = the level (per Cause ordinal) of each RINGING cause the UI
     * showed while the user held; [shownState] = the overall level shown.  Only
     * those causes are muted, at ≤ the shown level: a cause that appeared or got
     * worse since the UI drew it keeps ringing (mute races a new cause → the new
     * cause wins).  The latch is released only when the user saw the ALARM.
     * null = mute every active cause at its current level (legacy / tests).
     */
    fun mute(shownLevels: IntArray? = null, shownState: Int = State.ALARM.ordinal) {
        if (!active) return
        val now = clock()
        for (c in Cause.values()) {
            val i = c.ordinal
            val cur = levels[i]
            if (cur <= 0) continue
            val shown = shownLevels?.getOrElse(i) { 0 } ?: cur
            if (shown <= 0) continue
            mutedLevels[i] = min(cur, shown)
            mutedAtMs[i] = now
            if (c == Cause.DRAG) muteDragDistM = distanceM
            if (c == Cause.BATTERY) muteBattPct = batteryPct
        }
        if (shownLevels == null || shownState >= State.ALARM.ordinal) latched = false
        evaluate()
    }

    /** Quiet test tone.  Refused (false) while a real WARNING or ALARM is active. */
    fun startTest(): Boolean {
        val hw = hardware ?: return false
        if (active && state != State.SAFE) return false
        if (hw.mode == HwMode.WARNING || hw.mode == HwMode.ALARM) return false
        hw.startTest()
        return true
    }

    /** Stops the test tone only — never a real alarm. */
    fun stopTest() { hardware?.stopTest() }

    val isTesting: Boolean get() = hardware?.mode == HwMode.TEST

    // ── Snapshot for the Flutter side ────────────────────────────────────────────

    fun snapshot(): Map<String, Any> = mapOf(
        "active"         to active,
        "level"          to state.ordinal,   // 0 safe, 1 warning, 2 alarm
        "distanceM"      to distanceM,
        "bearingDeg"     to bearingDeg,
        "gpsLossSeconds" to gpsLostSeconds,
        "gpsHint"        to gpsHint,
        "muted"          to muted,
        "hasFix"         to hasFix,
        "radiusM"        to radiusM,
        "warnFrac"       to warnFrac,
        "batteryPct"     to batteryPct,
        "charging"       to charging,
        "dragLevel"      to levels[Cause.DRAG.ordinal],
        "gpsLevel"       to levels[Cause.GPS.ordinal],
        "battLevel"      to levels[Cause.BATTERY.ordinal],
        "mutedDrag"      to isMuted(Cause.DRAG),
        "mutedGps"       to isMuted(Cause.GPS),
        "mutedBatt"      to isMuted(Cause.BATTERY),
        "posLevel"       to levels[Cause.POSITION.ordinal],
        "mutedPos"       to isMuted(Cause.POSITION),
        "posAccuracyM"   to lastRejectedAccM,
        "testing"        to isTesting,
        "positionAgeS"   to positionAgeS(),
        "positionStale"  to (hasFix && positionAgeS() >= T.POS_STALE_DISPLAY_S),
        "soundOk"        to (hardware?.soundOk ?: true),
        "watchFailed"    to watchFailed,
    )

    // ── Core state machine ────────────────────────────────────────────────────────

    private fun evaluate() {
        if (!active) return
        val now = clock()
        levels[Cause.DRAG.ordinal] = posLevel   // moves only on a usable fix
        levels[Cause.GPS.ordinal] = when {
            gpsLostSeconds >= T.GPS_ALARM_S -> 2
            gpsLostSeconds >= T.GPS_WARN_S  -> 1
            else -> 0
        }
        levels[Cause.BATTERY.ordinal] = when {
            !charging && batteryPct in 0..T.BATT_ALARM_PCT -> 2
            !charging && batteryPct in 0..T.BATT_WARN_PCT  -> 1
            else -> 0
        }
        levels[Cause.POSITION.ordinal] = if (positionUnmeasurable(now)) 1 else 0

        // Per-cause mute bookkeeping: a cleared cause forgets its mute; a muted
        // cause that got worse loses its mute (it rings again).
        var ring = 0
        for (c in Cause.values()) {
            val i = c.ordinal
            val lvl = levels[i]
            if (lvl == 0) {
                if (mutedLevels[i] > 0 && clearedFor(c)) {
                    if (clearSinceMs[i] == 0L) clearSinceMs[i] = now
                    if (now - clearSinceMs[i] >= T.MUTE_FORGET_CLEAR_MS) clearMute(c)
                } else if (mutedLevels[i] == 0) {
                    clearSinceMs[i] = 0L
                }
                continue
            }
            clearSinceMs[i] = 0L // back (at ≤ the muted level it stays muted; worse rings below)
            if (mutedLevels[i] > 0 && (worse(c, lvl) || remindDue(c, lvl, now))) clearMute(c)
            if (mutedLevels[i] == 0) ring = max(ring, lvl)
        }

        val prev = state
        if (ring == 2) latched = true
        state = when {
            latched   -> State.ALARM   // ALARM latches until muted
            ring == 1 -> State.WARNING
            else      -> State.SAFE
        }

        applyHardware(now)              // invariant: re-asserted on every evaluation
        if (state != prev && state != State.SAFE &&
            (prev == State.SAFE || state == State.ALARM)) onAlarmEscalated?.invoke()
        persist()
        onStateChanged?.invoke()  // always — keeps the notification distance fresh
    }

    /**
     * Positive evidence that a cause has cleared, so its mute may be forgotten.
     * A level of 0 alone is not enough: right after a restore there is no fix yet,
     * the GPS grace hides a loss, and the drag debounce reports 0 while the boat is
     * still outside — none of those may wipe a restored mute.
     */
    private fun clearedFor(c: Cause): Boolean = when (c) {
        Cause.DRAG    -> hasFix && rawPosLevel == 0
        Cause.GPS     -> fixSinceStart
        Cause.BATTERY -> batteryKnown
        // A gated fix arrived (GPS loss alone is no evidence: it keeps the mute).
        Cause.POSITION -> lastGatedFixMs > 0L && clock() - lastGatedFixMs < T.STALE_POSITION_WARN_MS
    }

    /**
     * POSITION cause: the GPS receiver is alive (no GPS loss) and has delivered
     * fixes since the (re)start, but none passed the distance gate for
     * STALE_POSITION_WARN_MS (counted from the last gated fix, or from the drop).
     * Warning level only.  Never while GPS loss is active (that is the GPS cause).
     */
    private fun positionUnmeasurable(now: Long): Boolean {
        if (!fixSinceStart || gpsLostSeconds > 0) return false
        val since = max(lastGatedFixMs, armedMs)
        return now - since >= T.STALE_POSITION_WARN_MS
    }

    /** A muted cause at [lvl] is worse than when it was muted. */
    private fun worse(c: Cause, lvl: Int): Boolean {
        val i = c.ordinal
        if (lvl > mutedLevels[i]) return true
        if (c == Cause.DRAG && distanceM > muteDragDistM + muteDragRearmMarginM()) return true
        // Final battery step: ≤ BATT_FINAL_PCT and lower than when it was muted.
        if (c == Cause.BATTERY && batteryPct <= T.BATT_FINAL_PCT && batteryPct < muteBattPct) return true
        return false
    }

    /** How far a muted DRAG may grow before it rings again:
     *  min(max(FRAC × radius, MIN), MAX). */
    fun muteDragRearmMarginM(): Double =
        min(max(radiusM * T.MUTE_DRAG_REARM_FRAC, T.MUTE_DRAG_REARM_MIN_M), T.MUTE_DRAG_REARM_MAX_M)

    /** A muted cause still at ALARM level re-rings after MUTE_REMIND_MS.  So does
     *  the POSITION cause, which is warning-only: without the reminder a muted
     *  "can't measure drift" could hide an unwatched anchor for hours. */
    private fun remindDue(c: Cause, lvl: Int, now: Long): Boolean {
        val i = c.ordinal
        return (lvl >= 2 || c == Cause.POSITION) && mutedAtMs[i] > 0L && now - mutedAtMs[i] >= T.MUTE_REMIND_MS
    }

    /** The hysteresis margin: ≥5 m or 5 % of the radius, but never more than
     *  half the warning radius — so the clear threshold is always > 0 m. */
    fun hysteresisMarginM(): Double =
        min(max(T.HYSTERESIS_MIN_M, radiusM * T.HYSTERESIS_FRAC),
            radiusM * warnFrac * T.HYSTERESIS_MAX_WARN_FRAC)

    /**
     * Raw position level with hysteresis: once a level is entered it is only left
     * after coming back inside by [hysteresisMarginM].
     */
    private fun rawPositionLevel(): Int {
        if (!hasFix) return 0
        val margin = hysteresisMarginM()
        val alarmThresh = if (posLevel >= 2) radiusM - margin else radiusM
        val warnThresh  = if (posLevel >= 1) radiusM * warnFrac - margin else radiusM * warnFrac
        return when {
            distanceM >= alarmThresh -> 2
            distanceM >= warnThresh  -> 1
            else -> 0
        }
    }

    /**
     * Make the hardware match the state.  TEST is left alone only while SAFE.
     * In ALARM the audio itself is checked too: a siren whose AudioTrack failed
     * is retried with exponential backoff, at most HW_RETRY_MAX times, so a
     * broken device does not spin.
     */
    private fun applyHardware(now: Long = clock()) {
        val hw = hardware ?: return
        when (state) {
            State.ALARM -> {
                if (hw.mode != HwMode.ALARM) {
                    hw.startAlarm()
                    hwRetries = 0; hwNextRetryMs = now + T.HW_RETRY_BASE_MS
                } else if (hw.soundOk) {
                    hwRetries = 0; hwNextRetryMs = now + T.HW_RETRY_BASE_MS
                } else if (hwRetries < T.HW_RETRY_MAX && now >= hwNextRetryMs) {
                    hwRetries++
                    hw.retrySound()
                    hwNextRetryMs = now + (T.HW_RETRY_BASE_MS shl hwRetries)
                }
            }
            State.WARNING -> if (hw.mode != HwMode.WARNING) hw.startWarning()
            State.SAFE    -> if (hw.mode == HwMode.ALARM || hw.mode == HwMode.WARNING) hw.stop()
        }
    }

    private fun persist() {
        val s = store ?: return
        if (!active) return
        val p = Persisted(lat, lon, latched, mutedLevels.copyOf(), muteDragDistM,
                          mutedAtMs.copyOf(), muteBattPct)
        if (p == lastPersisted) return
        lastPersisted = p
        s.save(p)
    }

    /** The current battery from the sticky ACTION_BATTERY_CHANGED intent. */
    fun readBattery(ctx: Context): Pair<Int, Boolean>? = try {
        ctx.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))?.let { parseBattery(it) }
    } catch (_: Exception) { null }

    fun parseBattery(intent: Intent): Pair<Int, Boolean> {
        val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
        val pct = if (level >= 0 && scale > 0) (level * 100 / scale) else 100
        val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
        val chg = status == BatteryManager.BATTERY_STATUS_CHARGING ||
                  status == BatteryManager.BATTERY_STATUS_FULL
        return pct to chg
    }

    /** Test-only: forget everything (the object is a process singleton). */
    internal fun resetForTest(hw: Hardware?, st: Store?, now: () -> Long,
                              dist: (Double, Double, Double, Double) -> DoubleArray) {
        active = false; state = State.SAFE; latched = false
        clearMutes(); resetDebounce()
        lastGatedFixMs = 0L; hwRetries = 0; hwNextRetryMs = 0L; watchFailed = false
        armedMs = 0L; lastRejectedAccM = 0.0
        gpsLostSeconds = 0; gpsHint = ""; hasFix = false; distanceM = 0.0; bearingDeg = 0.0
        batteryKnown = false; batteryPct = 100; charging = true
        lastPersisted = null; rawPosLevel = 0; fixSinceStart = false
        // Tests default to the strict GPS-only rule; the setting tests turn it on.
        networkCountsAsAlive = false
        onStateChanged = null; onAlarmEscalated = null
        hardware = hw; store = st; clock = now; distanceFn = dist
    }
}
