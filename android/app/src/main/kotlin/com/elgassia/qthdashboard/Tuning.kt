package com.elgassia.qthdashboard

/**
 * Centralized native tunables — the ONE place to adjust anchor thresholds, the
 * background GPS cadence, and the alarm-audio parameters.  Call sites reference
 * these named constants; never inline a magic number for a tunable value.
 *
 * `Tuning.Anchor` mirrors the simplified Dart spec in `lib/utils/anchor_math.dart`.
 * The native side is the runtime AUTHORITY (the background service evaluates the
 * alarm with the Flutter engine dead) and has additional robustness the Dart spec
 * does not (hysteresis, debounce, liveness-based GPS loss).  Dart and Kotlin cannot
 * share a compile-time constant, so the GPS-loss timings that must agree are
 * duplicated here and in tuning.dart — keep them in sync (constitution §7.6).
 */
object Tuning {

    /** Anchor alarm state-machine thresholds (see AnchorController). */
    object Anchor {
        const val RADIUS_MIN_M = 10.0
        const val RADIUS_MAX_M = 1000.0
        const val WARN_FRAC_MIN = 0.50
        const val WARN_FRAC_MAX = 0.95

        // GPS-loss escalation (pure liveness: seconds since the last fix FROM THE GPS
        // RECEIVER, of any accuracy). Fused / wifi / cell fixes never count: in a
        // cabin with cell coverage they would hide a dead GPS forever.
        const val GPS_NOFIX_GRACE_S = 10   // brief gaps are normal; ignore them
        const val GPS_WARN_S = 60
        const val GPS_ALARM_S = 180

        // Low-battery escalation (only while NOT charging).
        const val BATT_WARN_PCT = 20
        const val BATT_ALARM_PCT = 7
        // Final battery step: a MUTED battery alarm rings once more at this level,
        // and again at every further 1 % drop below the level it was muted at.
        const val BATT_FINAL_PCT = 3

        // Distance is updated only from a fix at least this accurate (lenient, so a
        // real drag is never missed; clearly-broken fixes are still rejected).
        const val POS_GATE_FLOOR_M = 50.0

        // A FORWARDED (Flutter, fused) fix updates the distance only while fresh:
        // its age must be within [-FUTURE, MAX] ms (a future timestamp is clock
        // skew; beyond 2 s it is not trusted). Forwarded fixes never feed liveness.
        const val FWD_FIX_MAX_AGE_MS = 5_000L
        const val FWD_FIX_MAX_FUTURE_MS = 2_000L

        // Display only (no sound): the card shows "position N s old" instead of
        // a confident distance once the last usable fix is this old.
        const val POS_STALE_DISPLAY_S = 60

        // POSITION cause (WARNING only, never an alarm): GPS fixes keep arriving
        // but none has passed the distance gate (accuracy worse than
        // max(radius, POS_GATE_FLOOR_M)) for this long — drift cannot be measured.
        const val STALE_POSITION_WARN_MS = 5 * 60_000L

        // Persistent status notification (battery): the distance it shows moves
        // at most once per NOTIF_DIST_MIN_INTERVAL_MS, except a jump of at least
        // NOTIF_DIST_JUMP_M which shows at once — GPS jitter (even ±5 m) must not
        // re-post the notification every second.  Level / cause changes always
        // post at once; the alarm itself never depends on this.
        const val NOTIF_DIST_JUMP_M = 10
        const val NOTIF_DIST_MIN_INTERVAL_MS = 5_000L

        // start() with an anchor this close to the one being monitored (≈ 1 m) is
        // the SAME drop re-delivered (app restore, service restart): the live state
        // (a latched or muted alarm) is kept. Coordinates were once persisted as
        // floats (≈ 0.4 m error), so an exact comparison wrongly reset the state.
        const val SAME_ANCHOR_TOL_DEG = 1e-5

        // The out-of-range condition must persist this long before escalating, so a
        // lone spurious fix can't raise (or latch) a false alarm.
        // The time is FIX time, not wall time: it advances only while usable fixes
        // keep arriving (each fix-to-fix gap counts at most POS_FIX_GAP_CAP_MS), and
        // at least POS_DEBOUNCE_MIN_FIXES out-of-range fixes are required. So one
        // outside fix followed by GPS silence can never latch a DRAG alarm — the
        // silence becomes a GPS-loss alarm (the correct cause) instead.
        const val POS_WARN_DEBOUNCE_MS = 4_000L
        const val POS_ALARM_DEBOUNCE_MS = 8_000L
        const val POS_DEBOUNCE_MIN_FIXES = 3
        const val POS_FIX_GAP_CAP_MS = 3_000L

        // Hysteresis: a level is only left after coming back inside by this margin.
        const val HYSTERESIS_MIN_M = 5.0
        const val HYSTERESIS_FRAC = 0.05
        // …but never more than this fraction of the WARNING radius, so the clear
        // threshold stays > 0 m (10 m radius at 50 % would otherwise clear at 0 m
        // — never — and a mute would then cover everything).
        const val HYSTERESIS_MAX_WARN_FRAC = 0.5

        // Per-cause mute: a muted DRAG rings again when the distance grows by more
        // than min(max(FRAC × radius, MIN), MAX) beyond the distance at mute time
        // (or when it goes from warning to alarm level).
        const val MUTE_DRAG_REARM_FRAC = 0.5
        const val MUTE_DRAG_REARM_MIN_M = 20.0
        const val MUTE_DRAG_REARM_MAX_M = 50.0

        // A muted ALARM-level cause that is still active rings again after this
        // long (a reminder: a muted alarm must not be forgotten for hours).
        const val MUTE_REMIND_MS = 15 * 60_000L
        /** A muted cause must stay clear this long before its mute is forgotten
         *  (a later return then rings as new).  Shorter flickers (GPS jitter
         *  across the radius) keep the mute; getting WORSE still rings at once. */
        const val MUTE_FORGET_CLEAR_MS = 60_000L

        // Siren self-check: when the alarm mode is set but the audio is not
        // actually playing (AudioTrack failed), retry with exponential backoff
        // (BASE, 2×BASE, 4×BASE…) at most HW_RETRY_MAX times per ringing period.
        const val HW_RETRY_BASE_MS = 2_000L
        const val HW_RETRY_MAX = 5
    }

    /** Background GPS feed (AnchorMonitorService). */
    object Gps {
        const val UPDATE_INTERVAL_MS = 1_000L   // 1 Hz: stationary receiver keeps delivering
        const val UPDATE_MIN_DISTANCE_M = 0f
        const val TICK_INTERVAL_MS = 1_000L     // drives the GPS-loss timer
        /** Watchdog: re-request GPS after this long without a receiver fix… */
        const val REREGISTER_AFTER_S = 30
        /** …and at most this often (each renewal can restart the GNSS search). */
        const val REREGISTER_MIN_GAP_MS = 120_000L
        /** Wi-Fi / cell positions (setting on): enough to prove "a position",
         *  cheap on power. */
        const val NETWORK_INTERVAL_MS = 10_000L
    }

    /**
     * Native compass stream (MainActivity's CompassStreamHandler). One rotation-
     * vector sensor at ~10 Hz (accelerometer + magnetometer only on devices
     * without it); events are throttled and change-gated natively so a phone
     * lying still sends nothing. MIN_INTERVAL_MS and MIN_DELTA_DEG mirror
     * DisplayTuning.compassMinIntervalMs / compassRedrawMinDeltaDeg in
     * tuning.dart (guarded by tuning_sync_test.dart).
     */
    object Compass {
        const val SAMPLING_US = 100_000        // sensor sampling hint (≈ SENSOR_DELAY_UI)
        const val MIN_INTERVAL_MS = 100        // ≤ 10 events/s to Dart
        const val MIN_DELTA_DEG = 0.5          // smaller changes are not sent
        const val LOW_PASS_ALPHA = 0.45f       // accel+mag fallback smoothing
    }

    /** Alarm audio synthesis (AnchorAlarmManager). */
    object Audio {
        const val SAMPLE_RATE = 44_100

        const val WARNING_PING_INTERVAL_MS = 8_000L  // one gentle ping every 8 s
        const val WARNING_FREQ_HZ = 880.0
        const val WARNING_PING_MS = 250
        const val WARNING_AMPLITUDE = 0.32

        const val TEST_AUTOSTOP_MS = 60_000L          // safety auto-stop for the test tone
        const val TEST_VOLUME_SCALE = 0.10f           // test plays at 10 % volume

        // Continuous siren: two oscillators a tritone apart, the fundamental wailing
        // LOW → LOW+SWEEP → LOW across one loop, summed and hard-clipped.
        const val SIREN_LOOP_SEC = 2.0
        const val SIREN_FREQ_LOW_HZ = 400.0
        const val SIREN_FREQ_SWEEP_HZ = 800.0         // peak = LOW + SWEEP = 1200 Hz
        const val SIREN_TRITONE = 1.4142              // √2, the most dissonant interval
        const val SIREN_FADE_MS = 6                   // click-free loop seam
        const val SIREN_CLIP = 0.9                    // hard-clip threshold
        const val SIREN_AMPLITUDE = 0.9
    }
}
