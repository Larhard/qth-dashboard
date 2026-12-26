package com.elgassia.qthdashboard

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.PixelFormat
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import kotlin.math.abs

/**
 * Hosts the floating compass overlay ([OverlayView]) in a system window so it
 * stays on top of other apps.  Runs as a foreground service so the process stays
 * alive while the user is in another app.  Only ever started when the user
 * explicitly enables the overlay.
 *
 * Data source: ONLY the foreground Flutter app, via [update]. It alone knows the
 * heading-source rules (GPS/TRK/MAG, auto vs explicit) and the live nav data, so it
 * is the single authority for what the overlay shows. There is deliberately NO
 * native compass fallback — a sensor-driven fallback would show a raw MAG heading
 * that ignores those rules and freeze stale POI data. Instead, a watchdog closes
 * the overlay when the app stops pushing (e.g. swiped away): better gone than stale.
 */
class OverlayService : Service() {

    companion object {
        const val ACTION_SHOW = "com.elgassia.qthdashboard.OVERLAY_SHOW"
        const val ACTION_HIDE = "com.elgassia.qthdashboard.OVERLAY_HIDE"
        const val NOTIF_ID    = 3001
        const val CHANNEL_ID  = "overlay_monitor"
        // No frame from the app for this long → assume it's gone; close the overlay.
        const val WATCHDOG_MS = 3000L

        // Live instance so MainActivity's channel can push data without binding.
        @Volatile var instance: OverlayService? = null
        val isRunning: Boolean get() = instance != null

        // When the app last asked for the window: the service starts a moment
        // later, so meanwhile it counts as up ([isUpOrStarting]).
        @Volatile var requestedAt = 0L
        /** The window is up, or was asked for in the last 5 s. */
        val isUpOrStarting: Boolean
            get() = instance != null || SystemClock.elapsedRealtime() - requestedAt < 5000L
    }

    private var wm: WindowManager? = null
    private var view: OverlayView? = null
    private lateinit var params: WindowManager.LayoutParams

    // Watchdog: the overlay is driven only by the foreground app. If no frame
    // arrives for WATCHDOG_MS (the app was swiped away / killed), close the overlay
    // rather than leave it frozen on stale data.
    @Volatile private var lastFlutterUpdate = 0L
    private var startedAt = 0L
    private val handler = Handler(Looper.getMainLooper())
    private val watchdog = object : Runnable {
        override fun run() {
            // Reference the later of "service started" and "last frame" so we allow
            // a brief grace for the first push after show().
            val ref = maxOf(lastFlutterUpdate, startedAt)
            if (SystemClock.elapsedRealtime() - ref > WATCHDOG_MS) {
                teardown(); stopSelf(); return   // stop rescheduling
            }
            handler.postDelayed(this, 1000L)
        }
    }

    // Screen off: nothing is visible and the app stops pushing frames (it releases
    // its sensors), so the watchdog pauses instead of closing the overlay and
    // waking the CPU every second. Screen on: the watchdog restarts with a fresh
    // grace period; if the app is gone by then, it closes the overlay as usual.
    private var screenOn = true
    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                Intent.ACTION_SCREEN_OFF -> { screenOn = false; stopWatchdog() }
                // The lock screen hides the overlay and the app does not feed it
                // there: "on" is when the user can see it — unlocked.
                Intent.ACTION_SCREEN_ON -> if (!keyguardLocked()) onVisible()
                Intent.ACTION_USER_PRESENT -> onVisible()
            }
        }
    }

    private fun onVisible() {
        screenOn = true
        if (view != null) startWatchdog()
    }

    private fun keyguardLocked(): Boolean =
        (getSystemService(KEYGUARD_SERVICE) as android.app.KeyguardManager).isKeyguardLocked

    override fun onCreate() {
        super.onCreate()
        createChannel()
        registerReceiver(screenReceiver, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_USER_PRESENT)
        })
        screenOn = (getSystemService(POWER_SERVICE) as android.os.PowerManager).isInteractive && !keyguardLocked()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_HIDE -> { teardown(); stopSelf(); return START_NOT_STICKY }
            null -> { stopSelf(); return START_NOT_STICKY } // restarted after a kill: no app to feed it
            else -> {
                if (!canDraw()) { stopSelf(); return START_NOT_STICKY }
                startForegroundTyped()
                addOverlay()
            }
        }
        // Not sticky: after the process is killed nothing could drive it.
        return START_NOT_STICKY
    }

    /**
     * Foreground with the LOCATION type too: started as the app leaves the
     * screen (still allowed), it gives the process location access for as
     * long as the overlay is up — so the app's background GPS, restarted after
     * a screen off / on over another app, still gets fixes (a location service
     * started from the background alone gets none, Android 11+). Refused
     * (started too late / no permission): the plain overlay type.
     */
    private fun startForegroundTyped() {
        val n = notification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val loc = android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION
            val base = if (Build.VERSION.SDK_INT >= 34)
                android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0
            try { startForeground(NOTIF_ID, n, base or loc); return } catch (_: Exception) {}
            try { startForeground(NOTIF_ID, n, base); return } catch (_: Exception) {}
        }
        startForeground(NOTIF_ID, n)
    }

    override fun onDestroy() {
        try { unregisterReceiver(screenReceiver) } catch (_: Exception) {}
        teardown(); super.onDestroy()
    }
    override fun onBind(intent: Intent?): IBinder? = null

    private fun canDraw(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(this)

    // ── Overlay window ──────────────────────────────────────────────────────────

    private fun addOverlay() {
        if (view != null) return
        wm = getSystemService(WINDOW_SERVICE) as WindowManager
        val v = OverlayView(this)
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        else @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE

        params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = (24 * resources.displayMetrics.density).toInt()
            y = (120 * resources.displayMetrics.density).toInt()
        }

        attachDragAndTap(v)
        // The pill grows with the names and the screen rotates: keep it on screen.
        v.addOnLayoutChangeListener { _, l, t, r, b, ol, ot, or, ob ->
            if (r - l != or - ol || b - t != ob - ot) keepOnScreen(v)
        }
        try { wm?.addView(v, params); view = v; instance = this } catch (_: Exception) { stopSelf() }
        startWatchdog()
    }

    // ── Watchdog (close the overlay when the app stops driving it) ───────────────

    private fun startWatchdog() {
        if (!screenOn) return
        startedAt = SystemClock.elapsedRealtime()
        handler.removeCallbacks(watchdog)
        handler.postDelayed(watchdog, 1000L)
    }

    private fun stopWatchdog() {
        handler.removeCallbacks(watchdog)
    }

    /** Clamps the pill inside the screen (it must stay visible and draggable). */
    private fun keepOnScreen(v: View) {
        val dm = resources.displayMetrics
        val maxX = maxOf(0, dm.widthPixels - v.width)
        val maxY = maxOf(0, dm.heightPixels - v.height)
        val x = params.x.coerceIn(0, maxX); val y = params.y.coerceIn(0, maxY)
        if (x != params.x || y != params.y) {
            params.x = x; params.y = y
            try { wm?.updateViewLayout(v, params) } catch (_: Exception) {}
        }
    }

    override fun onConfigurationChanged(newConfig: android.content.res.Configuration) {
        super.onConfigurationChanged(newConfig)
        view?.let { v -> v.post { keepOnScreen(v) } } // rotation: new screen size
    }

    private fun attachDragAndTap(v: View) {
        var downX = 0f; var downY = 0f
        var startX = 0; var startY = 0
        var moved = false
        val touchSlop = 8 * resources.displayMetrics.density
        v.setOnTouchListener { _, e ->
            when (e.action) {
                MotionEvent.ACTION_DOWN -> {
                    downX = e.rawX; downY = e.rawY
                    startX = params.x; startY = params.y; moved = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = e.rawX - downX; val dy = e.rawY - downY
                    if (abs(dx) > touchSlop || abs(dy) > touchSlop) moved = true
                    params.x = startX + dx.toInt()
                    params.y = startY + dy.toInt()
                    try { wm?.updateViewLayout(v, params) } catch (_: Exception) {}
                    true
                }
                MotionEvent.ACTION_UP -> {
                    if (moved) keepOnScreen(v)
                    if (!moved) openApp()   // tap (not drag) → open the app
                    true
                }
                else -> false
            }
        }
    }

    private fun openApp() {
        try {
            startActivity(Intent(this, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or
                         Intent.FLAG_ACTIVITY_SINGLE_TOP or
                         Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
            })
        } catch (_: Exception) {}
    }

    private fun teardown() {
        stopWatchdog()
        try { view?.let { wm?.removeView(it) } } catch (_: Exception) {}
        view = null
        instance = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N)
            stopForeground(STOP_FOREGROUND_REMOVE)
        else @Suppress("DEPRECATION") stopForeground(true)
    }

    // ── Data push (called by MainActivity channel) ──────────────────────────────

    /** An unchanged frame: the app is alive, nothing to redraw. */
    fun ping() {
        lastFlutterUpdate = SystemClock.elapsedRealtime()
    }

    fun update(
        heading: Double, headingValid: Boolean, windRose: Boolean, gpsStale: Boolean,
        secondaryBearing: Double?, primaryColor: Long, secondaryColor: Long,
        northColor: Long, ringColor: Long, bgColor: Long, textColor: Long,
        lineLabels: Array<String>, lineValues: Array<String>, lineColors: IntArray,
        lineShapes: IntArray,
        markerBearings: DoubleArray, markerColors: IntArray, markerScales: DoubleArray,
        markerShapes: IntArray,
    ) {
        lastFlutterUpdate = SystemClock.elapsedRealtime() // Flutter is alive → it drives
        val v = view ?: return
        val sec = secondaryBearing?.toFloat() ?: Float.NaN
        // Redraw only when something visible changed (the app already sends only
        // changed frames; this also covers a repeated frame).
        val same = v.heading == heading.toFloat() && v.headingValid == headingValid &&
            v.windRose == windRose && v.gpsStale == gpsStale &&
            (v.secondaryBearing == sec || (v.secondaryBearing.isNaN() && sec.isNaN())) &&
            v.primaryColor == primaryColor.toInt() && v.secondaryColor == secondaryColor.toInt() &&
            v.northColor == northColor.toInt() && v.ringColor == ringColor.toInt() &&
            v.bgColor == bgColor.toInt() && v.textColor == textColor.toInt() &&
            v.lineLabels.contentEquals(lineLabels) && v.lineValues.contentEquals(lineValues) &&
            v.lineColors.contentEquals(lineColors) && v.markerBearings.contentEquals(markerBearings) &&
            v.markerColors.contentEquals(markerColors) && v.markerScales.contentEquals(markerScales) &&
            v.lineShapes.contentEquals(lineShapes) && v.markerShapes.contentEquals(markerShapes)
        if (same) return
        v.heading = heading.toFloat()
        v.headingValid = headingValid
        v.windRose = windRose
        v.gpsStale = gpsStale
        v.secondaryBearing = sec
        v.primaryColor = primaryColor.toInt()
        v.secondaryColor = secondaryColor.toInt()
        v.northColor = northColor.toInt()
        v.ringColor = ringColor.toInt()
        v.bgColor = bgColor.toInt()
        v.textColor = textColor.toInt()
        v.lineLabels = lineLabels
        v.lineValues = lineValues
        v.lineColors = lineColors
        v.markerBearings = markerBearings
        v.markerColors = markerColors
        v.markerScales = markerScales
        v.lineShapes = lineShapes
        v.markerShapes = markerShapes
        v.applyData()
    }

    // ── Notification ──────────────────────────────────────────────────────────────

    private fun createChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(CHANNEL_ID, "Floating Compass",
                NotificationManager.IMPORTANCE_LOW).apply {
                description = "Shows the floating compass over other apps"
                setSound(null, null)
            }
            getSystemService(NotificationManager::class.java)?.createNotificationChannel(ch)
        }
    }

    private fun notification(): Notification {
        val tap = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java)
                .apply { flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            Notification.Builder(this, CHANNEL_ID) else
            @Suppress("DEPRECATION") Notification.Builder(this)
        return b.setContentTitle("QTH floating compass")
            .setContentText("Tap to open the dashboard")
            .setSmallIcon(android.R.drawable.ic_menu_compass)
            .setContentIntent(tap)
            .setOngoing(true)
            .build()
    }
}
