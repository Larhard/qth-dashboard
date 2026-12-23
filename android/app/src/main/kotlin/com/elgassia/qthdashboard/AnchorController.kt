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
 *   • LIVENESS IS DECOUPLED FROM PRECISION.  *Any* fix — at *any* accuracy — proves
 *     the receiver is alive and resets the GPS-loss timer.  "GPS lost" is decided
 *     purely by liveness: no fix at all for a sustained time.
 *
 *   • DISTANCE uses a LENIENT accuracy gate (so real drag is never missed) that
 *     still rejects clearly-broken fixes, plus a short DEBOUNCE so a single bad fix
 *     can never latch the alarm — the out-of-range condition must persist.
 *
 *   • Position level has HYSTERESIS — jitter at the boundary can't chatter.  The
 *     margin is capped so the clear threshold is always above 0 m (a 10 m radius
 *     with a 50 % warning would otherwise never clear).
 *
 *   • The ALARM state LATCHES: once raised it stays until the user mutes it
 *     (3-second hold) — returning inside the radius does NOT silence it.
 *
 *   • MUTE IS PER CAUSE (DRAG, GPS_LOSS, BATTERY).  Muting records each active
 *     cause and its severity.  A cause that was not muted, or a muted cause that
 *     gets WORSE, rings again; a cause that clears forgets its mute.  So muting a
 *     low-battery warning can never disable the drag alarm.
 *
 *   • HARDWARE INVARIANT: on every evaluation the alarm hardware is made to match
 *     the state (a quiet test tone is overridden the moment a real alarm exists,
 *     and nothing outside the controller can silence a real alarm).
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
    enum class Cause { DRAG, GPS, BATTERY }

    /** What the hardware driver is doing right now. */
    enum class HwMode { NONE, WARNING, ALARM, TEST }

    /** The alarm hardware ([AnchorAlarmManager] in production; a fake in tests). */
    interface Hardware {
        val mode: HwMode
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
    ) {
        override fun equals(other: Any?): Boolean =
            other is Persisted && lat == other.lat && lon == other.lon &&
                latched == other.latched && mutedLevels.contentEquals(other.mutedLevels) &&
                muteDragDistM == other.muteDragDistM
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
    @Volatile var hasFix = false;      private set
    @Volatile var state = State.SAFE;  private set
    @Volatile var batteryPct = 100;    private set
    @Volatile var charging = true;     private set

    /** Current level (0/1/2) of each cause — debounced for DRAG. */
    private val levels = IntArray(3)
    /** Severity each cause was muted at (0 = not muted). */
    private val mutedLevels = IntArray(3)
    /** Drag distance when DRAG was muted (re-rings if it grows past the margin). */
    private var muteDragDistM = 0.0
    /** ALARM latched (until mute() or lift). */
    private var latched = false

    fun level(c: Cause): Int = levels[c.ordinal]
    /** A cause is muted: it is active and its mute still covers it. */
    fun isMuted(c: Cause): Boolean = levels[c.ordinal] > 0 && mutedLevels[c.ordinal] > 0
    /** Muted while at least one cause is still active ("muted and outside"). */
    val muted: Boolean get() = Cause.values().any { isMuted(it) }

    // ── Internal ───────────────────────────────────────────────────────────────
    private var posLevel = 0                 // effective (debounced) position level
    private var lastFixElapsed = 0L          // clock() of last fix
    private var posWarnSinceMs = 0L          // when distance first reached warn level (0 = not now)
    private var posAlarmSinceMs = 0L         // when distance first reached alarm level (0 = not now)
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
                posLevel = 0; posWarnSinceMs = 0L; posAlarmSinceMs = 0L
                levels[Cause.DRAG.ordinal] = 0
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
        gpsLostSeconds = 0; hasFix = false
        state = State.SAFE; posLevel = 0
        posWarnSinceMs = 0L; posAlarmSinceMs = 0L
        levels.fill(0); mutedLevels.fill(0); muteDragDistM = 0.0; latched = false
        if (!batteryKnown) { batteryPct = 100; charging = true }
        lastFixElapsed = clock()
        lastPersisted = null
        rawPosLevel = 0; fixSinceStart = false
        if (restored != null) {
            // Same anchor in a fresh process: a latched alarm keeps ringing until it
            // is muted or the anchor is lifted; mutes keep covering their causes.
            latched = restored.latched
            for (i in 0 until 3) mutedLevels[i] = restored.mutedLevels.getOrElse(i) { 0 }
            muteDragDistM = restored.muteDragDistM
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
        state = State.SAFE; posLevel = 0
        posWarnSinceMs = 0L; posAlarmSinceMs = 0L
        gpsLostSeconds = 0; hasFix = false
        levels.fill(0); mutedLevels.fill(0); muteDragDistM = 0.0; latched = false
        hardware?.stop()
        store?.save(null); lastPersisted = null
        onStateChanged?.invoke()
    }

    private fun near(aLat: Double, aLon: Double, bLat: Double, bLon: Double) =
        Math.abs(aLat - bLat) < T.SAME_ANCHOR_TOL_DEG && Math.abs(aLon - bLon) < T.SAME_ANCHOR_TOL_DEG

    // ── Inputs ──────────────────────────────────────────────────────────────────

    /**
     * A GPS fix.  [accuracyM] = horizontal accuracy in metres (<0 if unknown).
     *
     * ANY fix resets the liveness timer (a fix means the receiver is alive — that is
     * the whole anti-false-alarm guarantee).  The distance is updated only from a
     * usable fix (lenient gate); the evaluate() debounce then prevents a lone bad
     * fix from latching the alarm.
     */
    fun onPosition(lat: Double, lon: Double, accuracyM: Double = -1.0) {
        if (!active) return
        lastFixElapsed = clock()
        gpsLostSeconds = 0
        fixSinceStart = true
        val gate = max(radiusM, T.POS_GATE_FLOOR_M)
        if (accuracyM < 0 || accuracyM <= gate) {
            val d = distanceFn(lat, lon, this.lat, this.lon)
            distanceM = d[0]
            bearingDeg = (d[1] + 360.0) % 360.0
            hasFix = true
        }
        evaluate()
    }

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

    /** Periodic 1 Hz tick — re-derives the GPS-loss duration (pure liveness). */
    fun tick() {
        if (!active) return
        val noFix = ((clock() - lastFixElapsed) / 1000L).toInt()
        gpsLostSeconds = if (noFix > T.GPS_NOFIX_GRACE_S) noFix else 0
        evaluate()
    }

    /**
     * User acknowledged (3-second hold).  Mutes every cause that is active right
     * now at its current severity and releases the latch.  Causes that are not
     * active are not muted — they ring when they appear.
     */
    fun mute() {
        if (!active) return
        for (c in Cause.values()) {
            val i = c.ordinal
            if (levels[i] > 0) {
                mutedLevels[i] = levels[i]
                if (c == Cause.DRAG) muteDragDistM = distanceM
            }
        }
        latched = false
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
        "testing"        to isTesting,
    )

    // ── Core state machine ────────────────────────────────────────────────────────

    private fun evaluate() {
        if (!active) return
        levels[Cause.DRAG.ordinal] = positionLevelDebounced()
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

        // Per-cause mute bookkeeping: a cleared cause forgets its mute; a muted
        // cause that got worse loses its mute (it rings again).
        var ring = 0
        for (c in Cause.values()) {
            val i = c.ordinal
            val lvl = levels[i]
            if (lvl == 0) {
                if (clearedFor(c)) { mutedLevels[i] = 0; if (c == Cause.DRAG) muteDragDistM = 0.0 }
                continue
            }
            if (mutedLevels[i] > 0 && worse(c, lvl)) {
                mutedLevels[i] = 0
                if (c == Cause.DRAG) muteDragDistM = 0.0
            }
            if (mutedLevels[i] == 0) ring = max(ring, lvl)
        }

        val prev = state
        if (ring == 2) latched = true
        state = when {
            latched   -> State.ALARM   // ALARM latches until muted
            ring == 1 -> State.WARNING
            else      -> State.SAFE
        }

        applyHardware()                 // invariant: re-asserted on every evaluation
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
    }

    /** A muted cause at [lvl] is worse than when it was muted. */
    private fun worse(c: Cause, lvl: Int): Boolean {
        val i = c.ordinal
        if (lvl > mutedLevels[i]) return true
        if (c == Cause.DRAG) {
            val margin = max(radiusM * T.MUTE_DRAG_REARM_FRAC, T.MUTE_DRAG_REARM_MIN_M)
            if (distanceM > muteDragDistM + margin) return true
        }
        return false
    }

    /**
     * Effective position level (0/1/2) after hysteresis AND debounce.
     *
     * The raw level (with hysteresis) must persist for the debounce window before it
     * counts, so a single spurious fix can't raise — or, since ALARM latches, lock
     * in — a false alarm.  A return inside the radius clears the timers immediately.
     */
    private fun positionLevelDebounced(): Int {
        val raw = rawPositionLevel()
        rawPosLevel = raw
        val now = clock()
        posAlarmSinceMs = if (raw >= 2) (if (posAlarmSinceMs == 0L) now else posAlarmSinceMs) else 0L
        posWarnSinceMs  = if (raw >= 1) (if (posWarnSinceMs  == 0L) now else posWarnSinceMs)  else 0L
        val eff = when {
            posAlarmSinceMs != 0L && now - posAlarmSinceMs >= T.POS_ALARM_DEBOUNCE_MS -> 2
            posWarnSinceMs  != 0L && now - posWarnSinceMs  >= T.POS_WARN_DEBOUNCE_MS  -> 1
            else -> 0
        }
        posLevel = eff   // feed back into the hysteresis thresholds
        return eff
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

    /** Make the hardware match the state.  TEST is left alone only while SAFE. */
    private fun applyHardware() {
        val hw = hardware ?: return
        when (state) {
            State.ALARM   -> if (hw.mode != HwMode.ALARM) hw.startAlarm()
            State.WARNING -> if (hw.mode != HwMode.WARNING) hw.startWarning()
            State.SAFE    -> if (hw.mode == HwMode.ALARM || hw.mode == HwMode.WARNING) hw.stop()
        }
    }

    private fun persist() {
        val s = store ?: return
        if (!active) return
        val p = Persisted(lat, lon, latched, mutedLevels.copyOf(), muteDragDistM)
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
        levels.fill(0); mutedLevels.fill(0); muteDragDistM = 0.0
        posLevel = 0; posWarnSinceMs = 0L; posAlarmSinceMs = 0L
        gpsLostSeconds = 0; hasFix = false; distanceM = 0.0; bearingDeg = 0.0
        batteryKnown = false; batteryPct = 100; charging = true
        lastPersisted = null; rawPosLevel = 0; fixSinceStart = false
        onStateChanged = null; onAlarmEscalated = null
        hardware = hw; store = st; clock = now; distanceFn = dist
    }
}
