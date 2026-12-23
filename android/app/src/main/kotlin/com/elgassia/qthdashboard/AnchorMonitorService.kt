package com.elgassia.qthdashboard

import android.Manifest
import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.location.LocationListener
import android.location.LocationManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import kotlin.math.roundToInt

/**
 * Foreground service that keeps the anchor alarm alive even when the Flutter
 * activity is killed.  It feeds GPS / GNSS / battery / ticks into [AnchorController]
 * (the single authority) and owns the persistent notification.
 *
 * Reliability measures:
 *   • Holds a PARTIAL_WAKE_LOCK while anchored so Doze/idle can't stop GPS — the
 *     root cause of "stationary stops updating".
 *   • Requests GPS_PROVIDER updates at 1 Hz / 0 m so a stationary receiver keeps
 *     delivering the same fix.
 *   • Registers a GNSS status callback so the controller can tell "stationary"
 *     (satellites still used) from "really lost" (no satellites).
 *   • Monitors battery natively (works even when the app is closed).
 *
 * Survival: config AND the controller's latch / per-cause mutes are persisted to
 * SharedPreferences ([PrefsStore]); START_STICKY + the null-intent restore path +
 * [BootReceiver] bring it back after a kill or reboot, still ringing if it was.
 *
 * Alarm UI from the background: Android blocks background activity starts, so on
 * WARNING / ALARM a high-importance ALARM-category notification with a full-screen
 * intent is posted (it opens MainActivity over the lock screen); the direct
 * activity launch is still attempted.  There is deliberately NO mute action on the
 * notification — muting stays a deliberate 3-second hold in the app.
 *
 * Start order: startForeground() FIRST, then the controller (which may restore a
 * ringing siren).  On Android 14+ a location FGS started from the background
 * (sticky restart, BOOT_COMPLETED) without ACCESS_BACKGROUND_LOCATION throws; that
 * failure is caught: the controller is NOT armed by the service (so no siren is left
 * without a service), a high-importance "Anchor watch NOT running — open the app"
 * notification is posted, and the service stops itself.
 */
class AnchorMonitorService : Service() {

    companion object {
        const val ACTION_START = "com.elgassia.qthdashboard.ANCHOR_START"
        const val ACTION_STOP  = "com.elgassia.qthdashboard.ANCHOR_STOP"
        const val NOTIF_ID     = 2001
        const val CHANNEL_ID   = "anchor_monitor"
        const val PREFS_NAME   = "anchor_monitor_state"
        const val ALARM_CHANNEL_ID = "anchor_alarm_v1"
        const val ALARM_NOTIF_ID   = 2002
        /** "Anchor watch NOT running — open the app" (the service could not start). */
        const val FAIL_NOTIF_ID    = 2003
        /** Intent extra: MainActivity was opened for an anchor alarm. */
        const val EXTRA_ANCHOR_ALARM = "anchor_alarm"

        /** Creates the two channels (idempotent). */
        fun ensureChannels(ctx: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
            nm.createNotificationChannel(NotificationChannel(CHANNEL_ID, "Anchor Monitor",
                NotificationManager.IMPORTANCE_LOW).apply {
                description = "Persistent anchor status — tap to return to QTH Dashboard"
                setSound(null, null); setShowBadge(true)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            })
            // The app plays the siren itself (alarm stream, speaker, DND bypass), so
            // the channel is silent: it exists for the heads-up + full-screen intent.
            nm.createNotificationChannel(NotificationChannel(ALARM_CHANNEL_ID, "Anchor alarm",
                NotificationManager.IMPORTANCE_HIGH).apply {
                description = "Anchor drag / GPS loss / low battery alarm — opens the alarm screen"
                setSound(null, null); enableVibration(false)
                setBypassDnd(true)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            })
        }

        /**
         * What the user has allowed: "notifications" (the alarm can post at all —
         * POST_NOTIFICATIONS on 13+, app + alarm channel enabled), "fullScreen"
         * (Android 14+ full-screen intent), "canRequest" (the runtime prompt can
         * still be shown, i.e. API 33+ and not granted).
         */
        fun notificationStatus(ctx: Context): Map<String, Any> {
            ensureChannels(ctx)
            val nm = ctx.getSystemService(NotificationManager::class.java)
            val granted = Build.VERSION.SDK_INT < 33 ||
                ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                    PackageManager.PERMISSION_GRANTED
            val enabled = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N)
                nm?.areNotificationsEnabled() != false else true
            val channelOn = Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                nm?.getNotificationChannel(ALARM_CHANNEL_ID)?.importance !=
                    NotificationManager.IMPORTANCE_NONE
            val fullScreen = Build.VERSION.SDK_INT < 34 || nm?.canUseFullScreenIntent() != false
            return mapOf(
                "notifications" to (granted && enabled && channelOn),
                "fullScreen" to fullScreen,
                "canRequest" to (Build.VERSION.SDK_INT >= 33 && !granted),
            )
        }

        /**
         * What the persistent status notification shows (title to text), with the
         * distance [distM] as chosen by [StatusNotifGate], or null when it must
         * be CANCELLED (no active anchor — e.g. ACTION_STOP on a service that was
         * never foreground must not leave a stale "Anchor Active" behind).  The
         * notification is re-posted only when this visible content changes.
         */
        fun statusContent(c: AnchorController, distM: Int = c.distanceM.roundToInt()): Pair<String, String>? =
            if (!c.active) null else when {
                c.state == AnchorController.State.ALARM -> "⚓ ANCHOR ALARM" to reasonText(c, distM = distM)
                c.state == AnchorController.State.WARNING -> "⚓ Anchor Warning" to reasonText(c, distM = distM)
                c.muted -> "⚓ Anchor alarm MUTED" to reasonText(c, muted = true, distM = distM)
                else -> "⚓ Anchor Active" to ridingText(c, distM)
            }

        /** Key of the alarm (heads-up / full-screen) notification: state + the
         *  ringing causes; null = nothing rings → cancel it.  Distance alone never
         *  changes it (no re-alert per metre). */
        fun alarmKey(c: AnchorController): String? {
            if (!c.active || c.state == AnchorController.State.SAFE) return null
            val ringing = AnchorController.Cause.values()
                .filter { c.level(it) > 0 && !c.isMuted(it) }.joinToString(",")
            return "${c.state}|$ringing"
        }

        /** The active causes, worded per level exactly like the app's banner /
         *  alarm screen (AnchorService.reasons): "Near the limit: 58 m of 60 m"
         *  (warning), "Dragging 63 m (radius 50 m)" (alarm), "GPS lost 75 s",
         *  "Battery low: 18 %".  [muted] = list the muted causes instead. */
        fun reasonText(c: AnchorController, muted: Boolean = false,
                       distM: Int = c.distanceM.roundToInt()): String {
            val parts = mutableListOf<String>()
            fun show(cause: AnchorController.Cause) =
                c.level(cause) > 0 && c.isMuted(cause) == muted
            if (show(AnchorController.Cause.DRAG)) {
                val r = c.radiusM.roundToInt()
                parts += if (c.level(AnchorController.Cause.DRAG) >= 2) "Dragging $distM m (radius $r m)"
                         else "Near the limit: $distM m of $r m"
            }
            if (show(AnchorController.Cause.GPS)) parts += "GPS lost ${c.gpsLostSeconds} s"
            if (show(AnchorController.Cause.BATTERY)) parts += "Battery low: ${c.batteryPct} %"
            if (show(AnchorController.Cause.POSITION))
                parts += "Can't measure drift — position too inaccurate (±${c.lastRejectedAccM.roundToInt()} m)"
            if (parts.isEmpty()) {
                // Latched with the cause gone (e.g. back inside): still ringing.
                return "Alarm latched — open the app and hold to mute"
            }
            return parts.joinToString(" · ")
        }

        /** Status line while nothing rings: distance, or an honest "position N s
         *  old" when the last usable fix is stale. */
        fun ridingText(c: AnchorController, distM: Int = c.distanceM.roundToInt()): String {
            val age = c.positionAgeS()
            return when {
                !c.hasFix -> "Waiting for a GPS position…"
                age >= Tuning.Anchor.POS_STALE_DISPLAY_S -> "Position $age s old — radius ${c.radiusM.roundToInt()} m"
                else -> "Riding — $distM m of ${c.radiusM.roundToInt()} m"
            }
        }

        /** A saved anchor coordinate, full precision ("<key>_bits"); older
         *  saves had only the float "<key>". */
        fun hasCoord(p: android.content.SharedPreferences, key: String): Boolean =
            p.contains("${key}_bits") || p.contains(key)

        fun readCoord(p: android.content.SharedPreferences, key: String): Double =
            if (p.contains("${key}_bits")) java.lang.Double.longBitsToDouble(p.getLong("${key}_bits", 0L))
            else p.getFloat(key, 0f).toDouble()
    }

    /**
     * Decides when the persistent status notification is re-posted (pure,
     * JVM-tested).  The controller reports every fix / tick (~1 Hz); the
     * notification is re-posted only when its visible content changes, and the
     * distance it shows follows the live one only when it moved by at least
     * [stepM] or [minIntervalMs] passed since the last post — so a boat riding
     * still with ±1 m GPS jitter re-posts at most once per [minIntervalMs]
     * instead of every second.  A level / cause / mute change always posts at
     * once (its title or text differs).
     */
    class StatusNotifGate(
        private val stepM: Int = Tuning.Anchor.NOTIF_DIST_STEP_M,
        private val minIntervalMs: Long = Tuning.Anchor.NOTIF_DIST_MIN_INTERVAL_MS,
    ) {
        private var shownDistM: Int? = null
        private var lastContent: Pair<String, String>? = null
        private var lastPostMs = 0L

        /** The distance to show for a live [distM] at [nowMs]: the one already
         *  shown while the change is jitter, else the live one. */
        fun distanceToShow(distM: Int, nowMs: Long): Int {
            val prev = shownDistM ?: return distM
            return if (kotlin.math.abs(distM - prev) >= stepM || nowMs - lastPostMs >= minIntervalMs) distM
                   else prev
        }

        /** True = post [content] (built with [distM]) now: it differs from what
         *  is shown.  Records it as shown. */
        fun shouldPost(content: Pair<String, String>, distM: Int, nowMs: Long): Boolean {
            if (content == lastContent) return false
            lastContent = content
            shownDistM = distM
            lastPostMs = nowMs
            return true
        }

        /** Forget what is shown (notification cancelled / service restarted). */
        fun reset() { shownDistM = null; lastContent = null; lastPostMs = 0L }
    }

    /**
     * The controller's latch + per-cause mutes, keyed by the anchor position, in
     * the same prefs file as the config (so ACTION_STOP's clear() removes both).
     */
    class PrefsStore(private val ctx: Context) : AnchorController.Store {
        private fun prefs(): SharedPreferences = ctx.getSharedPreferences(PREFS_NAME, MODE_PRIVATE)

        override fun load(): AnchorController.Persisted? {
            val p = prefs()
            if (!p.contains("rt_lat_bits")) return null
            return AnchorController.Persisted(
                lat = java.lang.Double.longBitsToDouble(p.getLong("rt_lat_bits", 0L)),
                lon = java.lang.Double.longBitsToDouble(p.getLong("rt_lon_bits", 0L)),
                latched = p.getBoolean("rt_latched", false),
                mutedLevels = intArrayOf(p.getInt("rt_mute_drag", 0),
                                         p.getInt("rt_mute_gps", 0),
                                         p.getInt("rt_mute_batt", 0),
                                         p.getInt("rt_mute_pos", 0)),
                muteDragDistM = java.lang.Double.longBitsToDouble(p.getLong("rt_mute_drag_dist_bits", 0L)),
            )
        }

        override fun save(p: AnchorController.Persisted?) {
            val e = prefs().edit()
            if (p == null) {
                for (k in listOf("rt_lat_bits", "rt_lon_bits", "rt_latched", "rt_mute_drag",
                                 "rt_mute_gps", "rt_mute_batt", "rt_mute_pos",
                                 "rt_mute_drag_dist_bits")) e.remove(k)
            } else {
                e.putLong("rt_lat_bits", java.lang.Double.doubleToRawLongBits(p.lat))
                 .putLong("rt_lon_bits", java.lang.Double.doubleToRawLongBits(p.lon))
                 .putBoolean("rt_latched", p.latched)
                 .putInt("rt_mute_drag", p.mutedLevels[0])
                 .putInt("rt_mute_gps", p.mutedLevels[1])
                 .putInt("rt_mute_batt", p.mutedLevels[2])
                 .putInt("rt_mute_pos", p.mutedLevels.getOrElse(3) { 0 })
                 .putLong("rt_mute_drag_dist_bits", java.lang.Double.doubleToRawLongBits(p.muteDragDistM))
            }
            // commit(), not apply(): a latched alarm must be on disk before a kill.
            e.commit()
        }
    }

    private var locManager: LocationManager? = null
    private val handler = Handler(Looper.getMainLooper())
    private var wakeLock: PowerManager.WakeLock? = null

    // ── Lifecycle ──────────────────────────────────────────────────────────────

    override fun onCreate() {
        super.onCreate()
        ensureChannels(this)
        AnchorController.onStateChanged   = { updateNotification() }
        AnchorController.onAlarmEscalated = { launchActivity() }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val ok = when (intent?.action) {
            // No coordinates = a broken intent: refuse rather than arm 0,0 (§5.4).
            ACTION_START -> if (!intent.hasExtra("lat") || !intent.hasExtra("lon")) {
                stopSelf(); false
            } else startMonitoring(
                intent.getDoubleExtra("lat", 0.0),
                intent.getDoubleExtra("lon", 0.0),
                intent.getDoubleExtra("radius", 50.0),
                intent.getDoubleExtra("warnFrac", 0.80),
                persist = true)
            ACTION_STOP -> {
                // Order: persisted config first (a kill mid-stop must not resurrect
                // the watch), then the authority (silences the siren), then the
                // foreground state, then cancel BOTH notifications explicitly — a
                // service created just for this STOP was never foreground, and
                // stopForeground() would leave its "Anchor Active" behind.
                clearState()
                AnchorController.stopAll()
                stopEverything()
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N)
                    stopForeground(STOP_FOREGROUND_REMOVE)
                else @Suppress("DEPRECATION") stopForeground(true)
                cancelAlarmNotification()
                cancelNotif(NOTIF_ID)
                cancelNotif(FAIL_NOTIF_ID)
                statusGate.reset(); statusShown = false
                stopSelf()
                return START_NOT_STICKY
            }
            null -> {
                // START_STICKY restart after a kill — restore from prefs.
                val p = getSharedPreferences(PREFS_NAME, MODE_PRIVATE)
                if (!p.getBoolean("active", false)) { stopSelf(); return START_NOT_STICKY }
                if (!hasCoord(p, "lat") || !hasCoord(p, "lon")) {
                    // Corrupt record: never arm 0,0. Tell the user instead (§5.4).
                    onForegroundRefused("The saved anchor position is unreadable. " +
                        "Open QTH Dashboard and drop the anchor again.")
                    return START_NOT_STICKY
                }
                startMonitoring(
                    readCoord(p, "lat"),
                    readCoord(p, "lon"),
                    p.getFloat("radius", 50f).toDouble(),
                    p.getFloat("warnFrac", 0.80f).toDouble(),
                    persist = false)
            }
            else -> true
        }
        // Refused foreground start: do not ask to be restarted into the same refusal.
        return if (ok) START_STICKY else START_NOT_STICKY
    }

    override fun onDestroy() {
        stopEverything()
        AnchorController.onStateChanged = null
        AnchorController.onAlarmEscalated = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    /** False when Android refused the foreground start (nothing was armed). */
    private fun startMonitoring(lat: Double, lon: Double, r: Double, wf: Double, persist: Boolean): Boolean {
        if (persist) saveState(lat, lon, r, wf)
        statusGate.reset()
        // Foreground FIRST: if Android refuses it, nothing has been armed (or
        // restored to ringing) by the service.
        try {
            startForeground(NOTIF_ID, buildNotification())
        } catch (e: Exception) {
            // Android 14+: a location FGS started from the background without
            // ACCESS_BACKGROUND_LOCATION (SecurityException), or a background-start
            // refusal (ForegroundServiceStartNotAllowedException, API 31+).
            onForegroundRefused()
            return false
        }
        statusShown = true
        AnchorController.watchFailed = false
        cancelNotif(FAIL_NOTIF_ID)
        // start(ctx, …) reads the sticky battery intent first (no "100 % and
        // charging" assumption) and restores a persisted latch / mutes for this
        // anchor (sticky restart, reboot).
        AnchorController.start(this, lat, lon, r, wf)
        acquireWakeLock()
        startGps()
        registerBattery()
        startTicker()
        return true
    }

    /**
     * The watch could not be started.  Never leave a siren with no service: if the
     * controller is not armed in-process by a visible activity, silence the
     * hardware.  Tell the user loudly (high-importance notification) and stop.
     * The config stays persisted, so opening the app restarts the watch.
     */
    private fun onForegroundRefused(
        reason: String = "Android did not allow the anchor watch to start in the " +
            "background. Open QTH Dashboard to resume it.") {
        AnchorController.watchFailed = true
        if (!AnchorController.active) {
            try { AnchorAlarmManager.getInstance(this).stop() } catch (_: Exception) {}
        }
        try {
            getSystemService(NotificationManager::class.java)
                ?.notify(FAIL_NOTIF_ID, buildFailNotification(reason))
        } catch (_: Exception) {}
        stopEverything()
        stopSelf()
    }

    private fun buildFailNotification(reason: String): Notification {
        val open = PendingIntent.getActivity(this, 2,
            Intent(this, MainActivity::class.java).addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            Notification.Builder(this, ALARM_CHANNEL_ID) else
            @Suppress("DEPRECATION") Notification.Builder(this)
                .setPriority(Notification.PRIORITY_MAX)
        return b.setContentTitle("⚓ Anchor watch NOT running — open the app")
            .setContentText(reason)
            .setStyle(Notification.BigTextStyle().bigText(reason))
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setCategory(Notification.CATEGORY_ALARM)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(open)
            .setAutoCancel(true)
            .build()
    }

    private fun cancelNotif(id: Int) {
        try { getSystemService(NotificationManager::class.java)?.cancel(id) } catch (_: Exception) {}
    }

    private fun stopEverything() {
        stopGps(); stopTicker(); unregisterBattery(); releaseWakeLock()
    }

    // ── State persistence ────────────────────────────────────────────────────────

    private fun saveState(lat: Double, lon: Double, r: Double, wf: Double) =
        getSharedPreferences(PREFS_NAME, MODE_PRIVATE).edit()
            .putBoolean("active", true)
            .putFloat("lat", lat.toFloat()).putFloat("lon", lon.toFloat())
            .putLong("lat_bits", java.lang.Double.doubleToRawLongBits(lat))
            .putLong("lon_bits", java.lang.Double.doubleToRawLongBits(lon))
            .putFloat("radius", r.toFloat()).putFloat("warnFrac", wf.toFloat())
            .apply()

    // commit(): a kill right after a lift must not resurrect the watch.
    private fun clearState() {
        getSharedPreferences(PREFS_NAME, MODE_PRIVATE).edit().clear().commit()
    }

    // ── Wake lock (defeats Doze so GPS keeps flowing when stationary) ────────────

    @SuppressLint("WakelockTimeout")
    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        try {
            val pm = getSystemService(POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "QTHDashboard:Anchor")
            wakeLock?.acquire()  // held until the anchor is lifted
        } catch (_: Exception) {}
    }

    private fun releaseWakeLock() {
        try { if (wakeLock?.isHeld == true) wakeLock?.release() } catch (_: Exception) {}
        wakeLock = null
    }

    // ── GPS + GNSS ────────────────────────────────────────────────────────────────

    @SuppressLint("MissingPermission")
    private fun startGps() {
        locManager = getSystemService(LOCATION_SERVICE) as LocationManager
        try {
            // GPS only at 1 Hz / 0 m: a stationary receiver keeps delivering fixes
            // (GPS noise guarantees a new fix each epoch), which is exactly what keeps
            // the controller's liveness timer reset so a still boat never false-alarms.
            // We deliberately do NOT request NETWORK_PROVIDER — its coarse fixes would
            // only add noise.
            locManager?.requestLocationUpdates(
                LocationManager.GPS_PROVIDER,
                Tuning.Gps.UPDATE_INTERVAL_MS, Tuning.Gps.UPDATE_MIN_DISTANCE_M, locationListener)
        } catch (_: Exception) {}
    }

    private fun stopGps() {
        try { locManager?.removeUpdates(locationListener) } catch (_: Exception) {}
        locManager = null
    }

    // GPS_PROVIDER fixes: from the receiver itself, so they feed liveness (at any
    // accuracy) as well as the gated distance.
    private val locationListener = LocationListener { loc ->
        val acc = if (loc.hasAccuracy()) loc.accuracy.toDouble() else -1.0
        AnchorController.onPosition(loc.latitude, loc.longitude, acc, fromGps = true)
    }

    // ── Battery (native — works even when the app is closed) ─────────────────────

    private var batteryReceiver: BroadcastReceiver? = null

    private fun registerBattery() {
        if (batteryReceiver != null) return
        batteryReceiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                val (pct, charging) = AnchorController.parseBattery(intent)
                AnchorController.onBattery(pct, charging)
            }
        }
        // Registering for the sticky broadcast also delivers the current reading.
        registerReceiver(batteryReceiver, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
    }

    private fun unregisterBattery() {
        try { batteryReceiver?.let { unregisterReceiver(it) } } catch (_: Exception) {}
        batteryReceiver = null
    }

    // ── 1 Hz ticker (drives the GPS-loss timer) ──────────────────────────────────

    private val ticker = object : Runnable {
        override fun run() {
            AnchorController.tick(); handler.postDelayed(this, Tuning.Gps.TICK_INTERVAL_MS)
        }
    }
    private fun startTicker() { handler.removeCallbacks(ticker); handler.post(ticker) }
    private fun stopTicker()  { handler.removeCallbacks(ticker) }

    // ── Activity launch when the alarm is raised ─────────────────────────────────

    private fun alarmActivityIntent() = Intent(this, MainActivity::class.java).apply {
        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or
                 Intent.FLAG_ACTIVITY_SINGLE_TOP or
                 Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
        putExtra(EXTRA_ANCHOR_ALARM, true)
    }

    /** Attempted on every escalation.  Usually blocked from the background on
     *  Android 10+ — the full-screen notification is what reliably brings the UI. */
    private fun launchActivity() {
        try { startActivity(alarmActivityIntent()) } catch (_: Exception) {}
    }

    // ── Notification ──────────────────────────────────────────────────────────────

    /** The persistent status notification showing [content] (see
     *  [statusContent]); "starting" before the controller is armed. */
    private fun buildNotification(
        content: Pair<String, String>? = statusContent(AnchorController),
    ): Notification {
        val tap = PendingIntent.getActivity(this, 0,
            Intent(this, MainActivity::class.java)
                .apply { flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)

        val (title, text) = content ?: ("⚓ Anchor watch starting…" to "Arming the anchor alarm")
        val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            Notification.Builder(this, CHANNEL_ID) else
            @Suppress("DEPRECATION") Notification.Builder(this)
        return b.setContentTitle(title).setContentText(text)
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentIntent(tap).setOngoing(true).setOnlyAlertOnce(true).build()
    }

    /** "Open" only — NO mute action: muting is a deliberate hold in the app. */
    private fun buildAlarmNotification(): Notification {
        val open = PendingIntent.getActivity(this, 1, alarmActivityIntent(),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val alarm = AnchorController.state == AnchorController.State.ALARM
        val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            Notification.Builder(this, ALARM_CHANNEL_ID) else
            @Suppress("DEPRECATION") Notification.Builder(this)
                .setPriority(Notification.PRIORITY_MAX)
        val action = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M)
            Notification.Action.Builder(
                android.graphics.drawable.Icon.createWithResource(this, android.R.drawable.ic_menu_view),
                "Open", open).build()
        else @Suppress("DEPRECATION") Notification.Action.Builder(
                android.R.drawable.ic_menu_view, "Open", open).build()
        return b.setContentTitle(if (alarm) "⚓ ANCHOR ALARM" else "⚓ Anchor warning")
            .setContentText(reasonText(AnchorController))
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setCategory(Notification.CATEGORY_ALARM)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(open)
            .setFullScreenIntent(open, true)
            .addAction(action)
            .setOngoing(true).setAutoCancel(false)
            .build()
    }

    // What the status notification shows — skips redundant notify() calls and
    // keeps GPS jitter from re-posting it every second.
    private val statusGate = StatusNotifGate()
    // True while the status notification is posted (null content cancels it once).
    private var statusShown = false
    // Last alarm notification posted (state + ringing causes); null = none shown.
    private var lastAlarmKey: String? = null

    private fun cancelAlarmNotification() {
        lastAlarmKey = null
        try { getSystemService(NotificationManager::class.java)?.cancel(ALARM_NOTIF_ID) }
        catch (_: Exception) {}
    }

    /** Post / re-post (re-alerts: heads-up + full-screen) when the state or the set
     *  of ringing causes changes; cancel when nothing rings. Distance changes alone
     *  never re-post. */
    private fun updateAlarmNotification() {
        val key = alarmKey(AnchorController)
        if (key == null) {
            if (lastAlarmKey != null) cancelAlarmNotification()
            return
        }
        if (key == lastAlarmKey) return
        lastAlarmKey = key
        try { getSystemService(NotificationManager::class.java)?.notify(ALARM_NOTIF_ID, buildAlarmNotification()) }
        catch (_: Exception) {}
    }

    private fun updateNotification() {
        // onStateChanged fires on every position / battery update and every 1 Hz
        // tick; the status notification is re-posted only when what it SHOWS
        // changes (StatusNotifGate: the distance moves in ≥ 2 m steps or every
        // 5 s at most), never on GPS jitter alone.
        updateAlarmNotification()
        val c = AnchorController
        if (statusContent(c) == null) {
            // No active anchor (lifted / stopping): never (re-)post "Anchor Active".
            if (statusShown) { statusShown = false; statusGate.reset(); cancelNotif(NOTIF_ID) }
            return
        }
        val now = android.os.SystemClock.elapsedRealtime()
        val dist = statusGate.distanceToShow(c.distanceM.roundToInt(), now)
        val content = statusContent(c, dist) ?: return
        if (!statusGate.shouldPost(content, dist, now)) return
        statusShown = true
        try { getSystemService(NotificationManager::class.java)?.notify(NOTIF_ID, buildNotification(content)) }
        catch (_: Exception) {}
    }
}
