package com.elgassia.qthdashboard

import android.annotation.SuppressLint
import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.GeomagneticField
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.hardware.camera2.CameraManager
import android.location.GnssStatus
import android.location.LocationManager
import android.net.Uri
import android.provider.Settings
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.ToneGenerator
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity(), SensorEventListener {

    // ── GPX file handling ─────────────────────────────────────────────────────
    // Two paths:
    //   1. User picks a file inside the app  (ACTION_OPEN_DOCUMENT → onActivityResult)
    //   2. User opens a .gpx file from another app  (ACTION_VIEW → readViewIntent)
    // In both cases the file content is read via ContentResolver and returned to
    // Dart as a UTF-8 string.

    private var filePickerResult: MethodChannel.Result? = null
    // Content from an ACTION_VIEW intent; consumed once by getPendingGpx().
    private var pendingGpxContent: String? = null

    private fun readViewIntent(intent: Intent?) {
        if (intent?.action != Intent.ACTION_VIEW || intent.data == null) return
        try {
            pendingGpxContent = contentResolver.openInputStream(intent.data!!)
                ?.use { it.readBytes().toString(Charsets.UTF_8) }
        } catch (_: Exception) {}
    }

    // ── Anchor alarm notifications (Android 13+ runtime permission) ───────────
    private var notifPermResult: MethodChannel.Result? = null

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_POST_NOTIFICATIONS) {
            notifPermResult?.success(AnchorMonitorService.notificationStatus(this))
            notifPermResult = null
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        readViewIntent(intent)
        // Notify the Dart side so it can poll immediately.
        flutterEngine?.dartExecutor?.binaryMessenger?.let { messenger ->
            MethodChannel(messenger, "qth_helper/file_picker")
                .invokeMethod("pendingGpxAvailable", null)
        }
    }

    // ── Offline map import (pickFileToPath) ───────────────────────────────────
    // Any file type (MBTiles has no registered MIME type). The picked document
    // is streamed to `dest` on a background thread — never loaded into memory
    // (map files can be several GB). Result: {name, size} or null if cancelled.
    private var mapPickResult: MethodChannel.Result? = null
    private var mapPickDest: String? = null

    private fun copyPickedFile(uri: Uri, dest: String, result: MethodChannel.Result) {
        val main = Handler(Looper.getMainLooper())
        Thread {
            var name = "map.mbtiles"
            var size = -1L
            try {
                contentResolver.query(uri, null, null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        val ni = c.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
                        val si = c.getColumnIndex(android.provider.OpenableColumns.SIZE)
                        if (ni >= 0 && !c.isNull(ni)) name = c.getString(ni)
                        if (si >= 0 && !c.isNull(si)) size = c.getLong(si)
                    }
                }
                val out = java.io.File(dest)
                out.parentFile?.mkdirs()
                if (size > 0 && size > (out.parentFile?.usableSpace ?: Long.MAX_VALUE)) {
                    main.post { result.error("NO_SPACE", "Not enough free storage", null) }
                    return@Thread
                }
                var copied = 0L
                contentResolver.openInputStream(uri).use { input ->
                    if (input == null) throw java.io.IOException("Cannot open the file")
                    java.io.FileOutputStream(out).use { output ->
                        val buf = ByteArray(1 shl 20)
                        while (true) {
                            val n = input.read(buf)
                            if (n < 0) break
                            output.write(buf, 0, n)
                            copied += n
                        }
                    }
                }
                main.post { result.success(mapOf("name" to name, "size" to copied)) }
            } catch (e: Exception) {
                try { java.io.File(dest).delete() } catch (_: Exception) {}
                val code = if (e.message?.contains("ENOSPC") == true) "NO_SPACE" else "COPY_ERROR"
                main.post { result.error(code, e.message, null) }
            }
        }.start()
    }

    @Deprecated("Still required for FlutterActivity compatibility")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_PICK_MAP) {
            val pending = mapPickResult ?: return
            val dest = mapPickDest
            mapPickResult = null
            mapPickDest = null
            val uri = data?.data
            if (resultCode == Activity.RESULT_OK && uri != null && dest != null) {
                copyPickedFile(uri, dest, pending)
            } else {
                pending.success(null)
            }
            return
        }
        if (requestCode != REQUEST_PICK_FILE) return
        val pending = filePickerResult ?: return
        filePickerResult = null
        val uri = data?.data
        if (resultCode == Activity.RESULT_OK && uri != null) {
            readPickedText(uri, pending)
        } else {
            pending.success(null)
        }
    }

    // ── Text file import (pickTextFile: GPX, activation .adi / .json) ─────────
    // The picker shows any file for activation import, so the user may pick a
    // video or a map. The size is checked first (OpenableColumns.SIZE, then a
    // bounded read for providers that don't report it) and the file is read on
    // a background thread: a big file never blocks the UI thread (ANR) or runs
    // the process out of memory (which would also stop the anchor watch).
    // Result posted on the main thread. The error message is shown to the user
    // as is by the Dart callers ("Could not read file: <message>").
    private fun readPickedText(uri: Uri, result: MethodChannel.Result) {
        val main = Handler(Looper.getMainLooper())
        val tooLarge = "The file is too large (over ${MAX_TEXT_FILE_BYTES / (1024 * 1024)} MB)."
        Thread {
            try {
                var size = -1L
                try {
                    contentResolver.query(uri, null, null, null, null)?.use { c ->
                        if (c.moveToFirst()) {
                            val si = c.getColumnIndex(android.provider.OpenableColumns.SIZE)
                            if (si >= 0 && !c.isNull(si)) size = c.getLong(si)
                        }
                    }
                } catch (_: Exception) {} // size unknown: the bounded read still caps it
                if (size > MAX_TEXT_FILE_BYTES) {
                    main.post { result.error("TOO_LARGE", tooLarge, null) }
                    return@Thread
                }
                var overCap = false
                val bytes = contentResolver.openInputStream(uri)?.use { input ->
                    val out = java.io.ByteArrayOutputStream(
                        if (size in 1..MAX_TEXT_FILE_BYTES) size.toInt() else 64 * 1024)
                    val buf = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > MAX_TEXT_FILE_BYTES) { overCap = true; break }
                        out.write(buf, 0, n)
                    }
                    out.toByteArray()
                } ?: throw java.io.IOException("Cannot open the file")
                if (overCap) {
                    main.post { result.error("TOO_LARGE", tooLarge, null) }
                    return@Thread
                }
                val text = bytes.toString(Charsets.UTF_8)
                main.post { result.success(text) }
            } catch (e: Throwable) { // incl. OutOfMemoryError: never crash the process
                val msg = if (e is OutOfMemoryError) tooLarge else (e.message ?: "Cannot read the file")
                val code = if (e is OutOfMemoryError) "TOO_LARGE" else "READ_ERROR"
                main.post { result.error(code, msg, null) }
            }
        }.start()
    }

    // ── Pocket-lock / proximity detection ─────────────────────────────────────
    //
    // When pocketLockEnabled is true and the phone is detected near a surface
    // (pocket) for 5 consecutive seconds:
    //   • screenBrightness = 0.0f  → window appears black instantly
    //   • FLAG_NOT_TOUCHABLE       → digitiser blocked (no accidental button presses)
    //   • FLAG_KEEP_SCREEN_ON cleared → backlight eventually off via system timeout
    //
    // We deliberately do NOT use DevicePolicyManager.lockNow(). Calling lockNow()
    // from a Device Admin triggers Android's "strong authentication required" policy,
    // which prevents fingerprint unlock and forces PIN entry — dangerous while driving.
    // The screenBrightness approach achieves the same practical result safely: the
    // screen is visually off and touch-blocked, but the keyguard remains in its normal
    // state so biometrics work immediately when the phone is taken out of the pocket.
    //
    // The proximity sensor is registered ONLY when pocket-lock is enabled and the
    // phone is not charging — zero sensor overhead otherwise.

    private val sm by lazy { getSystemService(SENSOR_SERVICE) as SensorManager }

    private var proxSensor: Sensor? = null
    private var proxRegistered = false
    private var isNearby = false
    private var pocketLockEnabled = false
    private val pocketHandler = Handler(Looper.getMainLooper())

    // Fired after 5 s of sustained pocket contact.
    private val sleepRunnable = Runnable {
        if (!isNearby || !pocketLockEnabled || isCharging()) return@Runnable
        // Black out and block touch — no lockNow() to avoid forced-PIN behaviour.
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        window.addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE)
        setScreenBrightness(0.0f)
    }

    // Register proximity only when pocket-lock is on and useful (not charging).
    private fun syncProximity() {
        val needed = pocketLockEnabled && !isCharging() && proxSensor != null
        if (needed && !proxRegistered) {
            sm.registerListener(this, proxSensor!!, SensorManager.SENSOR_DELAY_NORMAL)
            proxRegistered = true
        } else if (!needed && proxRegistered) {
            sm.unregisterListener(this, proxSensor)
            proxRegistered = false
            pocketHandler.removeCallbacks(sleepRunnable)
            isNearby = false
            // Restore screen state when feature is turned off or charger connected.
            updateScreenKeepOn()
        }
    }

    private fun isCharging(): Boolean {
        val intent = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val status = intent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        return status == BatteryManager.BATTERY_STATUS_CHARGING ||
               status == BatteryManager.BATTERY_STATUS_FULL
    }

    private fun updateScreenKeepOn() {
        // Screen stays on unless: pocket-lock on + phone covered + not charging.
        val keepOn = !pocketLockEnabled || !isNearby || isCharging()
        if (keepOn) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            window.clearFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE)
            setScreenBrightness(WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE)
        }
        // clearFlags / addFlags for sleep are handled exclusively by sleepRunnable
        // after the 5-second delay to avoid abrupt mid-interaction changes.
    }

    private fun setScreenBrightness(value: Float) {
        val lp = window.attributes
        lp.screenBrightness = value
        window.attributes = lp
    }

    // SensorEventListener — TYPE_PROXIMITY only.
    override fun onSensorChanged(event: SensorEvent) {
        if (event.sensor.type != Sensor.TYPE_PROXIMITY) return
        val wasNearby = isNearby
        isNearby = event.values[0] < event.sensor.maximumRange
        pocketHandler.removeCallbacks(sleepRunnable)
        if (isNearby) {
            pocketHandler.postDelayed(sleepRunnable, 5_000L)
        } else if (wasNearby) {
            updateScreenKeepOn()
        }
    }

    override fun onAccuracyChanged(sensor: Sensor, accuracy: Int) {}

    // ── Charging broadcast ────────────────────────────────────────────────────
    private val chargingReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            syncProximity()
            updateScreenKeepOn()
        }
    }

    // ── Screen on / off ───────────────────────────────────────────────────────
    // Forwarded to Dart ("screen" on qth_helper/screen) so the dashboard can tell
    // "another app is in front" (overlay visible: keep feeding it) from "screen
    // off" (nothing visible: release the compass, the tick and overlay-only GPS).
    // SCREEN_ON/OFF can only be received by a receiver registered at runtime.
    private var screenChannel: MethodChannel? = null
    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            // "On" = the user can see other apps (and the overlay): unlocked.
            // A wake to the lock screen is not (no overlay is shown there).
            val on = when (intent.action) {
                Intent.ACTION_SCREEN_ON -> if (keyguardLocked()) return else true
                Intent.ACTION_USER_PRESENT -> true
                Intent.ACTION_SCREEN_OFF -> false
                else -> return
            }
            screenChannel?.invokeMethod("screen", mapOf("on" to on))
        }
    }

    private fun isInteractive(): Boolean =
        (getSystemService(POWER_SERVICE) as PowerManager).isInteractive && !keyguardLocked()

    private fun keyguardLocked(): Boolean =
        (getSystemService(KEYGUARD_SERVICE) as android.app.KeyguardManager).isKeyguardLocked

    // Heading for the dashboard (replaces the flutter_compass plugin, which kept
    // three sensors at 30 ms). Stopped with the activity.
    private var compassHandler: CompassStreamHandler? = null

    // ── Lifecycle ─────────────────────────────────────────────────────────────
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            )
        }

        readViewIntent(intent) // cold-start from ACTION_VIEW

        proxSensor = sm.getDefaultSensor(Sensor.TYPE_PROXIMITY)

        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_POWER_CONNECTED)
            addAction(Intent.ACTION_POWER_DISCONNECTED)
        }
        registerReceiver(chargingReceiver, filter)
        registerReceiver(screenReceiver, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_USER_PRESENT)
            addAction(Intent.ACTION_SCREEN_OFF)
        })
        updateScreenKeepOn()
    }

    override fun onDestroy() {
        unregisterReceiver(chargingReceiver)
        unregisterReceiver(screenReceiver)
        screenChannel = null
        compassHandler?.stop()
        if (proxRegistered) sm.unregisterListener(this, proxSensor)
        pocketHandler.removeCallbacks(sleepRunnable)
        super.onDestroy()
    }

    // ── Flutter channels ──────────────────────────────────────────────────────
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // ── Pocket-lock / screen control ─────────────────────────────────────
        // No Device Admin involved — see class-level comment.
        val screen = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "qth_helper/screen")
        screenChannel = screen
        screen.setMethodCallHandler { call, result ->
                when (call.method) {
                    "setPocketLock" -> {
                        val enable = call.argument<Boolean>("enabled") ?: false
                        pocketLockEnabled = enable
                        if (!enable) {
                            pocketHandler.removeCallbacks(sleepRunnable)
                            isNearby = false
                        }
                        syncProximity()
                        updateScreenKeepOn()
                        result.success(mapOf("enabled" to pocketLockEnabled))
                    }
                    "getPocketLockStatus" -> result.success(mapOf("enabled" to pocketLockEnabled))
                    "isInteractive" -> result.success(isInteractive())
                    else -> result.notImplemented()
                }
            }

        // ── Magnetic declination ─────────────────────────────────────────────
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "qth_helper/geomagnetic")
            .setMethodCallHandler { call, result ->
                if (call.method == "getDeclination") {
                    val lat = call.argument<Double>("lat") ?: 0.0
                    val lon = call.argument<Double>("lon") ?: 0.0
                    val alt = call.argument<Double>("alt") ?: 0.0
                    val field = GeomagneticField(
                        lat.toFloat(), lon.toFloat(), alt.toFloat(),
                        System.currentTimeMillis()
                    )
                    result.success(field.declination.toDouble())
                } else {
                    result.notImplemented()
                }
            }

        // ── Compass heading (dashboard + debug screen) ───────────────────────
        val compass = CompassStreamHandler(this)
        compassHandler = compass
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "qth_helper/compass")
            .setStreamHandler(compass)

        // ── GNSS satellite status (debug screen only) ────────────────────────
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "qth_helper/gnss")
            .setStreamHandler(GnssStreamHandler(this))

        // ── Environmental / motion sensors (debug screen only) ───────────────
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "qth_helper/environment")
            .setStreamHandler(SensorStreamHandler(this))

        // ── GPX file picker + intent receiver ────────────────────────────────
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "qth_helper/file_picker")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickTextFile" -> {
                        // Filter to GPX/XML MIME types — prevents .apk, images, etc.
                        // from cluttering the picker.  Content is still validated on
                        // the Dart side via XmlDocument.parse().
                        // anyType = true (activation import: .adi / .json have no
                        // reliable MIME type) shows every file; Dart validates it.
                        val anyType = call.argument<Boolean>("anyType") == true
                        filePickerResult?.success(null) // a stale request is cancelled
                        filePickerResult = result
                        @Suppress("DEPRECATION")
                        startActivityForResult(
                            Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                                addCategory(Intent.CATEGORY_OPENABLE)
                                type = "*/*"
                                if (!anyType) putExtra(Intent.EXTRA_MIME_TYPES, arrayOf(
                                    "application/gpx+xml",
                                    "application/xml",
                                    "text/xml",
                                    "text/plain",   // some managers assign this to .gpx
                                ))
                            },
                            REQUEST_PICK_FILE
                        )
                    }
                    "pickFileToPath" -> {
                        val dest = call.argument<String>("dest")
                        if (dest == null) {
                            result.error("BAD_ARGS", "dest missing", null)
                        } else {
                            mapPickResult?.success(null) // a stale request is cancelled
                            mapPickResult = result
                            mapPickDest = dest
                            @Suppress("DEPRECATION")
                            startActivityForResult(
                                Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                                    addCategory(Intent.CATEGORY_OPENABLE)
                                    type = "*/*"
                                },
                                REQUEST_PICK_MAP
                            )
                        }
                    }
                    "freeBytes" -> {
                        // Usable bytes on the volume holding `path` (offline-map downloads).
                        val p = call.argument<String>("path")
                        if (p == null) {
                            result.error("BAD_ARGS", "path missing", null)
                        } else {
                            var f: java.io.File? = java.io.File(p)
                            while (f != null && !f.exists()) f = f.parentFile
                            result.success(f?.usableSpace)
                        }
                    }
                    "getPendingGpx" -> {
                        // Return content from an ACTION_VIEW intent (or null).
                        // Consumed once so repeated calls return null.
                        result.success(pendingGpxContent)
                        pendingGpxContent = null
                    }
                    else -> result.notImplemented()
                }
            }

        // ── Network status (one-shot, no listener) ───────────────────────────
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "qth_helper/network")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isOnline" -> {
                        // Is there a network with VALIDATED internet access? A
                        // captive portal (hotel / marina Wi-Fi before login) has
                        // INTERNET but not VALIDATED. Enables "Find playgrounds online".
                        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager?
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            val caps = cm?.let { it.getNetworkCapabilities(it.activeNetwork) }
                            result.success(
                                caps != null &&
                                    caps.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                                    caps.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                            )
                        } else {
                            @Suppress("DEPRECATION")
                            result.success(cm?.activeNetworkInfo?.isConnected == true)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        // ── Anchor alarm ─────────────────────────────────────────────────────
        // Hardware + level logic live in AnchorController / AnchorMonitorService.
        // These channel methods are thin bridges only.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "qth_helper/anchor_alarm")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startTestAlarm" -> {
                        // Through the controller: refused (false) while a real
                        // WARNING / ALARM is active, so a test can never mask it.
                        if (AnchorController.hardware == null)
                            AnchorController.hardware = AnchorAlarmManager.getInstance(this)
                        result.success(AnchorController.startTest())
                    }
                    "stopTestAlarm" -> {
                        // Stops the TEST tone only — never a real alarm.
                        AnchorController.stopTest()
                        result.success(null)
                    }
                    "notificationStatus" ->
                        result.success(AnchorMonitorService.notificationStatus(this))
                    "requestNotificationPermission" -> {
                        // Android 13+: the runtime prompt; answers the new status.
                        if (Build.VERSION.SDK_INT >= 33 &&
                            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) !=
                                android.content.pm.PackageManager.PERMISSION_GRANTED) {
                            notifPermResult?.success(AnchorMonitorService.notificationStatus(this))
                            notifPermResult = result
                            requestPermissions(
                                arrayOf(android.Manifest.permission.POST_NOTIFICATIONS),
                                REQ_POST_NOTIFICATIONS)
                        } else {
                            result.success(AnchorMonitorService.notificationStatus(this))
                        }
                    }
                    "openNotificationSettings" -> {
                        try {
                            startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                            })
                        } catch (_: Exception) {
                            try {
                                startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                    Uri.parse("package:$packageName")))
                            } catch (_: Exception) {}
                        }
                        result.success(null)
                    }
                    "openFullScreenIntentSettings" -> {
                        // Android 14+: "Allow full screen intents" for this app.
                        try {
                            if (Build.VERSION.SDK_INT >= 34) {
                                startActivity(Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT,
                                    Uri.parse("package:$packageName")))
                            }
                        } catch (_: Exception) {}
                        result.success(null)
                    }
                    "startAnchorService" -> {
                        // A missing / corrupt position must never arm 0,0 (§5.4).
                        val lat  = call.argument<Double>("lat")
                        val lon  = call.argument<Double>("lon")
                        if (lat == null || lon == null || lat.isNaN() || lon.isNaN()) {
                            result.error("BAD_ANCHOR", "Anchor position missing", null)
                            return@setMethodCallHandler
                        }
                        val r    = call.argument<Double>("radius")   ?: 50.0
                        val wf   = call.argument<Double>("warnFrac") ?: 0.80
                        // Arm the controller IN-PROCESS right now, so the alarm logic
                        // (and the splash it drives) works immediately and does NOT
                        // depend on the foreground service winning its start race —
                        // a delayed/blocked FGS start on Android 12+ would otherwise
                        // leave the controller inactive and the alarm dead.  The
                        // service then attaches GPS/battery/wake-lock for survival.
                        val useNet = call.argument<Boolean>("useNetwork") ?: true
                        AnchorController.networkCountsAsAlive = useNet
                        AnchorController.start(this, lat, lon, r, wf)
                        val svc  = Intent(this, AnchorMonitorService::class.java).apply {
                            action = AnchorMonitorService.ACTION_START
                            putExtra("lat", lat); putExtra("lon", lon)
                            putExtra("useNetwork", useNet)
                            putExtra("radius", r); putExtra("warnFrac", wf)
                        }
                        // The controller is armed above, but without the service there
                        // is no GPS feed, no ticks and no survival: surface it (the
                        // card shows "Anchor watch NOT running"), never hide it.
                        val started = try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                                startForegroundService(svc) else startService(svc)
                            true
                        } catch (_: Exception) { false }
                        if (!started) AnchorController.watchFailed = true
                        result.success(started)
                    }
                    "stopAnchorService" -> {
                        // Silence + disarm in-process at once (does not depend on
                        // the service start succeeding), then stop the service.
                        AnchorController.stopAll()
                        try {
                            startService(Intent(this, AnchorMonitorService::class.java).apply {
                                action = AnchorMonitorService.ACTION_STOP
                            })
                        } catch (_: Exception) {
                            try {
                                (getSystemService(NOTIFICATION_SERVICE) as android.app.NotificationManager).apply {
                                    cancel(AnchorMonitorService.NOTIF_ID)
                                    cancel(AnchorMonitorService.ALARM_NOTIF_ID)
                                }
                            } catch (_: Exception) {}
                        }
                        result.success(null)
                    }
                    "getAnchorSnapshot"   -> result.success(AnchorController.snapshot())
                    "getGpsHealth"        -> result.success(AnchorMonitorService.healthReport(this))
                    "muteAnchor"          -> {
                        // Mute only what the UI showed (causes + levels) — a cause
                        // raised during the hold keeps ringing.
                        val shown = call.argument<List<Int>>("levels")
                        if (shown == null) AnchorController.mute()
                        else AnchorController.mute(shown.toIntArray(),
                            call.argument<Int>("state") ?: AnchorController.State.ALARM.ordinal)
                        result.success(null)
                    }
                    "isCharging"          -> result.success(isCharging())
                    "forwardPosition"     -> {
                        // Foreground (fused) fix: may be wifi / cell, so it updates
                        // the DISTANCE (gated, and only while fresh) and counts for
                        // the GPS-loss liveness only with the Wi-Fi / cell setting on
                        // (AnchorController.networkCountsAsAlive).
                        val lat = call.argument<Double>("lat")
                        val lon = call.argument<Double>("lon")
                        if (lat == null || lon == null) {
                            result.error("BAD_FIX", "Position missing", null)
                            return@setMethodCallHandler
                        }
                        AnchorController.onPosition(
                            lat, lon,
                            call.argument<Double>("acc") ?: -1.0,
                            fromGps = call.argument<String>("provider") == "gps",
                            // Fused: may be Wi-Fi / cell — counts only with the setting.
                            fromNetwork = true,
                            ageMs = (call.argument<Number>("ageMs") ?: Long.MAX_VALUE).toLong())
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        // ── Floating overlay ─────────────────────────────────────────────────
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "qth_helper/overlay")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasPermission" -> result.success(
                        Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
                            Settings.canDrawOverlays(this))
                    "requestPermission" -> {
                        try {
                            startActivity(Intent(
                                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                Uri.parse("package:$packageName")))
                        } catch (_: Exception) {}
                        result.success(null)
                    }
                    "isShown" -> result.success(OverlayService.isRunning)
                    "show" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
                            !Settings.canDrawOverlays(this)) {
                            result.success(false)
                        } else {
                            OverlayService.requestedAt = android.os.SystemClock.elapsedRealtime()
                            val i = Intent(this, OverlayService::class.java)
                                .apply { action = OverlayService.ACTION_SHOW }
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                                startForegroundService(i) else startService(i)
                            result.success(true)
                        }
                    }
                    "ping" -> {
                        // Unchanged frame: only tells the watchdog the app is alive.
                        OverlayService.instance?.ping()
                        // false: no window (closed / never shown) — stop feeding it.
                        result.success(OverlayService.isUpOrStarting)
                    }
                    "hide" -> {
                        // Only a running overlay (no service start just to stop it).
                        if (OverlayService.isRunning) startService(Intent(this, OverlayService::class.java)
                            .apply { action = OverlayService.ACTION_HIDE })
                        result.success(null)
                    }
                    "update" -> {
                        val mb = (call.argument<List<Number>>("markerBearings") ?: emptyList())
                            .map { it.toDouble() }.toDoubleArray()
                        val mc = (call.argument<List<Number>>("markerColors") ?: emptyList())
                            .map { it.toLong().toInt() }.toIntArray()
                        val ms = (call.argument<List<Number>>("markerScales") ?: emptyList())
                            .map { it.toDouble() }.toDoubleArray()
                        val ll = (call.argument<List<String>>("lineLabels") ?: emptyList())
                            .toTypedArray()
                        val lv = (call.argument<List<String>>("lineValues") ?: emptyList())
                            .toTypedArray()
                        val lc = (call.argument<List<Number>>("lineColors") ?: emptyList())
                            .map { it.toLong().toInt() }.toIntArray()
                        val ls = (call.argument<List<Number>>("lineShapes") ?: emptyList())
                            .map { it.toInt() }.toIntArray()
                        val msh = (call.argument<List<Number>>("markerShapes") ?: emptyList())
                            .map { it.toInt() }.toIntArray()
                        OverlayService.instance?.update(
                            heading          = call.argument<Double>("heading") ?: 0.0,
                            headingValid     = call.argument<Boolean>("headingValid") ?: true,
                            windRose         = call.argument<Boolean>("windRose") ?: false,
                            gpsStale         = call.argument<Boolean>("gpsStale") ?: false,
                            secondaryBearing = call.argument<Double>("secondaryBearing"),
                            primaryColor     = (call.argument<Number>("primaryColor")   ?: 0).toLong(),
                            secondaryColor   = (call.argument<Number>("secondaryColor") ?: 0).toLong(),
                            northColor       = (call.argument<Number>("northColor")     ?: 0).toLong(),
                            ringColor        = (call.argument<Number>("ringColor")      ?: 0).toLong(),
                            bgColor          = (call.argument<Number>("bgColor")   ?: 0).toLong(),
                            textColor        = (call.argument<Number>("textColor") ?: 0).toLong(),
                            lineLabels       = ll,
                            lineValues       = lv,
                            lineColors       = lc,
                            lineShapes       = ls,
                            markerBearings   = mb,
                            markerColors     = mc,
                            markerScales     = ms,
                            markerShapes     = msh,
                        )
                        result.success(OverlayService.isUpOrStarting) // false: no window
                    }
                    else -> result.notImplemented()
                }
            }
    }

    companion object {
        private const val REQUEST_PICK_FILE = 1001
        private const val REQUEST_PICK_MAP = 1002
        // Anchor drop: Android 13+ POST_NOTIFICATIONS runtime prompt.
        private const val REQ_POST_NOTIFICATIONS = 1003
        // Largest text file pickTextFile reads (GPX / ADIF / JSON); bigger → TOO_LARGE.
        private const val MAX_TEXT_FILE_BYTES = 50L * 1024 * 1024
    }
}

// ── GNSS stream ───────────────────────────────────────────────────────────────

private class GnssStreamHandler(private val activity: FlutterActivity) :
    EventChannel.StreamHandler {

    private var gnssCallback: Any? = null

    @SuppressLint("MissingPermission")
    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        if (events == null) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
            events.success(mapOf("total" to 0, "used" to 0, "constellations" to emptyMap<String, Int>()))
            return
        }

        val lm = activity.getSystemService(Context.LOCATION_SERVICE) as LocationManager
        val cb = object : GnssStatus.Callback() {
            override fun onSatelliteStatusChanged(status: GnssStatus) {
                val total = status.satelliteCount
                val used  = (0 until total).count { status.usedInFix(it) }
                val cons  = mutableMapOf<String, Int>()
                for (i in 0 until total) {
                    val name = when (status.getConstellationType(i)) {
                        GnssStatus.CONSTELLATION_GPS     -> "GPS"
                        GnssStatus.CONSTELLATION_GLONASS -> "GLO"
                        GnssStatus.CONSTELLATION_GALILEO -> "GAL"
                        GnssStatus.CONSTELLATION_BEIDOU  -> "BDS"
                        GnssStatus.CONSTELLATION_QZSS    -> "QZSS"
                        GnssStatus.CONSTELLATION_SBAS    -> "SBAS"
                        else                             -> "OTHER"
                    }
                    cons[name] = (cons[name] ?: 0) + 1
                }
                events.success(mapOf(
                    "total"          to total,
                    "used"           to used,
                    "constellations" to cons
                ))
            }
        }
        lm.registerGnssStatusCallback(cb, Handler(Looper.getMainLooper()))
        gnssCallback = cb
    }

    override fun onCancel(arguments: Any?) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val cb = gnssCallback as? GnssStatus.Callback
            if (cb != null) {
                (activity.getSystemService(Context.LOCATION_SERVICE) as LocationManager)
                    .unregisterGnssStatusCallback(cb)
            }
        }
        gnssCallback = null
    }
}

// ── Environmental / motion sensor stream ──────────────────────────────────────

private class SensorStreamHandler(private val activity: FlutterActivity) :
    EventChannel.StreamHandler, SensorEventListener {

    private val sm = activity.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    private var sink: EventChannel.EventSink? = null
    private val handler = Handler(Looper.getMainLooper())

    private val latest = mutableMapOf<String, Double>()
    private var magX:  Double? = null; private var magY:  Double? = null; private var magZ:  Double? = null
    private var gravX: Double? = null; private var gravY: Double? = null; private var gravZ: Double? = null
    private var linX:  Double? = null; private var linY:  Double? = null; private var linZ:  Double? = null
    private var initialSteps: Double? = null

    private val available = mutableSetOf<String>()

    private val scalarSensors = mapOf(
        Sensor.TYPE_AMBIENT_TEMPERATURE to "temperature",
        Sensor.TYPE_PRESSURE            to "pressure",
        Sensor.TYPE_LIGHT               to "light",
        Sensor.TYPE_RELATIVE_HUMIDITY   to "humidity",
        Sensor.TYPE_STEP_COUNTER        to "steps",
        Sensor.TYPE_PROXIMITY           to "proximity",
    )

    private val emitRunnable = object : Runnable {
        override fun run() {
            emit()
            handler.postDelayed(this, 500L)
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
        available.clear(); latest.clear()
        magX = null;  magY = null;  magZ = null
        gravX = null; gravY = null; gravZ = null
        linX = null;  linY = null;  linZ = null
        initialSteps = null

        for ((type, key) in scalarSensors) {
            sm.getDefaultSensor(type)?.also {
                sm.registerListener(this, it, SensorManager.SENSOR_DELAY_UI)
                available.add(key)
            }
        }
        listOf(
            Sensor.TYPE_MAGNETIC_FIELD     to "magnetic",
            Sensor.TYPE_GRAVITY            to "gravity",
            Sensor.TYPE_LINEAR_ACCELERATION to "linear_accel",
        ).forEach { (type, key) ->
            sm.getDefaultSensor(type)?.also {
                sm.registerListener(this, it, SensorManager.SENSOR_DELAY_UI)
                available.add(key)
            }
        }

        handler.post(emitRunnable)
    }

    override fun onCancel(arguments: Any?) {
        handler.removeCallbacks(emitRunnable)
        sm.unregisterListener(this)
        sink = null
    }

    override fun onSensorChanged(event: SensorEvent) {
        when (event.sensor.type) {
            Sensor.TYPE_STEP_COUNTER -> {
                val raw = event.values[0].toDouble()
                if (initialSteps == null) initialSteps = raw
                latest["steps"] = raw - (initialSteps ?: raw)
            }
            Sensor.TYPE_MAGNETIC_FIELD -> {
                magX = event.values[0].toDouble()
                magY = event.values[1].toDouble()
                magZ = event.values[2].toDouble()
            }
            Sensor.TYPE_GRAVITY -> {
                gravX = event.values[0].toDouble()
                gravY = event.values[1].toDouble()
                gravZ = event.values[2].toDouble()
            }
            Sensor.TYPE_LINEAR_ACCELERATION -> {
                linX = event.values[0].toDouble()
                linY = event.values[1].toDouble()
                linZ = event.values[2].toDouble()
            }
            else -> {
                val key = scalarSensors[event.sensor.type] ?: return
                latest[key] = event.values[0].toDouble()
            }
        }
    }

    override fun onAccuracyChanged(sensor: Sensor, accuracy: Int) {}

    private fun emit() {
        val s = sink ?: return

        val battIntent = try {
            activity.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        } catch (_: Exception) { null }
        val battLevel  = battIntent?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val battScale  = battIntent?.getIntExtra(BatteryManager.EXTRA_SCALE,  -1) ?: -1
        val battPct    = if (battLevel >= 0 && battScale > 0) battLevel * 100.0 / battScale else null
        val battTempRaw = battIntent?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE) ?: Int.MIN_VALUE
        val battTempC  = if (battTempRaw != Int.MIN_VALUE) battTempRaw / 10.0 else null

        // Proximity max range needed to determine NEAR/FAR on the Dart side.
        val proxMaxRange = sm.getDefaultSensor(Sensor.TYPE_PROXIMITY)?.maximumRange?.toDouble()

        val data = HashMap<String, Any?>()
        data["available"]        = available.toList()
        data.putAll(latest)
        data["mag_x"]            = magX;   data["mag_y"]  = magY;   data["mag_z"]  = magZ
        data["grav_x"]           = gravX;  data["grav_y"] = gravY;  data["grav_z"] = gravZ
        data["lin_x"]            = linX;   data["lin_y"]  = linY;   data["lin_z"]  = linZ
        data["battery_pct"]      = battPct
        data["battery_temp"]     = battTempC
        data["proximity_max"]    = proxMaxRange

        s.success(data)
    }
}

// ── Compass stream ────────────────────────────────────────────────────────────
//
// Heading of the top of the device (degrees 0..360 from magnetic north), with
// the same axis remapping as the flutter_compass plugin it replaces (display
// rotation; screen held upright or face-down). Battery: ONE rotation-vector
// sensor at ~10 Hz — accelerometer + magnetometer only where the rotation
// vector is missing — and events go to Dart at most every
// Tuning.Compass.MIN_INTERVAL_MS and only when the heading moved by at least
// Tuning.Compass.MIN_DELTA_DEG (or the accuracy changed), so a phone lying
// still sends nothing. Event: [heading, accuracy° (-1 unknown), source
// (0 rotation vector, 1 accel+mag)].

class CompassStreamHandler(activity: Activity) : EventChannel.StreamHandler, SensorEventListener {

    private val sm = activity.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    private val display = (activity.getSystemService(Context.DISPLAY_SERVICE)
        as android.hardware.display.DisplayManager).getDisplay(android.view.Display.DEFAULT_DISPLAY)
    private val rotationSensor: Sensor? = sm.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)
    private var sink: EventChannel.EventSink? = null

    private val rv = FloatArray(4)
    private var haveRv = false
    private var gravity: FloatArray? = null
    private var magnetic: FloatArray? = null
    private val rot = FloatArray(9)
    private val adjusted = FloatArray(9)
    private val orientation = FloatArray(3)
    private var accuracyStatus = -1
    private var lastSentMs = 0L
    private var lastSentHeading = Double.NaN
    private var lastSentAccuracy = Double.NaN

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
        lastSentMs = 0L; lastSentHeading = Double.NaN; lastSentAccuracy = Double.NaN
        haveRv = false; gravity = null; magnetic = null
        sm.unregisterListener(this)
        val rs = rotationSensor
        if (rs != null) {
            sm.registerListener(this, rs, Tuning.Compass.SAMPLING_US)
        } else {
            sm.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)?.let {
                sm.registerListener(this, it, Tuning.Compass.SAMPLING_US)
            }
            sm.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD)?.let {
                sm.registerListener(this, it, Tuning.Compass.SAMPLING_US)
            }
        }
    }

    override fun onCancel(arguments: Any?) = stop()

    fun stop() {
        sm.unregisterListener(this)
        sink = null
    }

    override fun onAccuracyChanged(sensor: Sensor, accuracy: Int) {
        accuracyStatus = accuracy
    }

    override fun onSensorChanged(event: SensorEvent) {
        if (sink == null) return
        when (event.sensor.type) {
            Sensor.TYPE_ROTATION_VECTOR -> {
                // Some devices throw for vectors longer than 4 (crbug 335298).
                System.arraycopy(event.values, 0, rv, 0, minOf(4, event.values.size))
                haveRv = true
            }
            Sensor.TYPE_ACCELEROMETER -> gravity = lowPass(event.values, gravity)
            Sensor.TYPE_MAGNETIC_FIELD -> magnetic = lowPass(event.values, magnetic)
            else -> return
        }
        val now = android.os.SystemClock.elapsedRealtime()
        if (now - lastSentMs < Tuning.Compass.MIN_INTERVAL_MS) return
        val heading = heading() ?: return
        val acc = accuracyDeg()
        if (!lastSentHeading.isNaN()) {
            val d = Math.abs(heading - lastSentHeading) % 360.0
            val delta = if (d > 180.0) 360.0 - d else d
            if (delta < Tuning.Compass.MIN_DELTA_DEG && acc == lastSentAccuracy) return
        }
        lastSentMs = now
        lastSentHeading = heading
        lastSentAccuracy = acc
        sink?.success(doubleArrayOf(heading, acc, if (rotationSensor != null) 0.0 else 1.0))
    }

    private fun lowPass(v: FloatArray, prev: FloatArray?): FloatArray {
        if (prev == null) return v.copyOf(3)
        val a = Tuning.Compass.LOW_PASS_ALPHA
        for (i in 0 until 3) prev[i] = prev[i] + a * (v[i] - prev[i])
        return prev
    }

    private fun accuracyDeg(): Double = when (accuracyStatus) {
        SensorManager.SENSOR_STATUS_ACCURACY_HIGH -> 15.0
        SensorManager.SENSOR_STATUS_ACCURACY_MEDIUM -> 30.0
        SensorManager.SENSOR_STATUS_ACCURACY_LOW -> 45.0
        else -> -1.0
    }

    /** Azimuth of the device's top edge, 0..360°, or null before data. */
    private fun heading(): Double? {
        if (haveRv) {
            SensorManager.getRotationMatrixFromVector(rot, rv)
        } else {
            val g = gravity ?: return null
            val m = magnetic ?: return null
            if (!SensorManager.getRotationMatrix(rot, null, g, m)) return null
        }
        val rotation = display?.rotation ?: android.view.Surface.ROTATION_0
        var (x, y) = when (rotation) {
            android.view.Surface.ROTATION_90 -> SensorManager.AXIS_Y to SensorManager.AXIS_MINUS_X
            android.view.Surface.ROTATION_180 -> SensorManager.AXIS_MINUS_X to SensorManager.AXIS_MINUS_Y
            android.view.Surface.ROTATION_270 -> SensorManager.AXIS_MINUS_Y to SensorManager.AXIS_X
            else -> SensorManager.AXIS_X to SensorManager.AXIS_Y
        }
        SensorManager.remapCoordinateSystem(rot, x, y, adjusted)
        SensorManager.getOrientation(adjusted, orientation)
        val pitch = orientation[1]; val roll = orientation[2]
        val remap = when {
            // Screen upright (instrument panel).
            pitch < -Math.PI / 4 -> when (rotation) {
                android.view.Surface.ROTATION_90 -> SensorManager.AXIS_Z to SensorManager.AXIS_MINUS_X
                android.view.Surface.ROTATION_180 -> SensorManager.AXIS_MINUS_X to SensorManager.AXIS_MINUS_Z
                android.view.Surface.ROTATION_270 -> SensorManager.AXIS_MINUS_Z to SensorManager.AXIS_X
                else -> SensorManager.AXIS_X to SensorManager.AXIS_Z
            }
            // Upside down, facing back.
            pitch > Math.PI / 4 -> when (rotation) {
                android.view.Surface.ROTATION_90 -> SensorManager.AXIS_MINUS_Z to SensorManager.AXIS_MINUS_X
                android.view.Surface.ROTATION_180 -> SensorManager.AXIS_MINUS_X to SensorManager.AXIS_Z
                android.view.Surface.ROTATION_270 -> SensorManager.AXIS_Z to SensorManager.AXIS_X
                else -> SensorManager.AXIS_X to SensorManager.AXIS_MINUS_Z
            }
            // Face down.
            Math.abs(roll) > Math.PI / 2 -> when (rotation) {
                android.view.Surface.ROTATION_90 -> SensorManager.AXIS_MINUS_Y to SensorManager.AXIS_MINUS_X
                android.view.Surface.ROTATION_180 -> SensorManager.AXIS_MINUS_X to SensorManager.AXIS_Y
                android.view.Surface.ROTATION_270 -> SensorManager.AXIS_Y to SensorManager.AXIS_X
                else -> SensorManager.AXIS_X to SensorManager.AXIS_MINUS_Y
            }
            else -> null
        }
        if (remap != null) {
            x = remap.first; y = remap.second
            SensorManager.remapCoordinateSystem(rot, x, y, adjusted)
            SensorManager.getOrientation(adjusted, orientation)
        }
        return (Math.toDegrees(orientation[0].toDouble()) + 360.0) % 360.0
    }
}
