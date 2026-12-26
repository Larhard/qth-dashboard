package com.elgassia.qthdashboard

/**
 * Why the anchor watch's GPS receiver is silent, and a short event log, so a
 * "GPS lost" in the field can be explained (alarm text, anchor sheet) instead of
 * guessed at.
 *
 * DIAGNOSIS ONLY: the GPS-loss liveness stays purely fix-based in
 * [AnchorController] (see the anchor-gps-liveness rule) — nothing here can keep
 * a silent receiver "alive" or raise an alarm.
 *
 * The classifier is pure (JVM-tested); [AnchorMonitorService] samples the
 * Android state into [Inputs] and records events with [log].
 */
object GpsHealth {

    enum class Cause {
        /** Fixes are arriving. */
        OK,
        /** requestLocationUpdates threw (message in [Inputs.registrationError]). */
        REGISTRATION_FAILED,
        /** Only approximate location granted: GPS fixes are withheld/slowed. */
        NO_PRECISE,
        /** Location (GPS provider) is switched off in the phone's settings. */
        PROVIDER_OFF,
        /** Battery Saver's location mode cuts GPS while the screen is off. */
        POWER_SAVER,
        /** The system stopped the GNSS engine for us (background restriction, OEM). */
        ENGINE_STOPPED,
        /** The receiver runs but has no satellite fix (sky blocked, indoors). */
        NO_SATELLITES,
        /** Satellites are used in a fix, yet no position reaches the app. */
        NOT_DELIVERING,
        /** No satellite status from the phone either — cause unknown. */
        UNKNOWN,
    }

    data class Inputs(
        val gpsEnabled: Boolean,
        val fineGranted: Boolean,
        /** Battery Saver on AND its location mode restricts GPS with the screen off. */
        val powerSaveCutsGps: Boolean,
        val interactive: Boolean,
        /** GnssStatus onStarted/onStopped; null = never reported. */
        val engineRunning: Boolean?,
        val satsUsed: Int,
        val satsInView: Int,
        /** Age of the last GnssStatus satellite report; null = none since start. */
        val statusAgeMs: Long?,
        val registrationError: String?,
    )

    /** A satellite report older than this says nothing about now. */
    const val STATUS_FRESH_MS = 10_000L
    /** Fewer satellites than this cannot give a 3-D fix. */
    const val MIN_SATS_FOR_FIX = 4

    /** Battery Saver location modes (PowerManager.LOCATION_MODE_*) that stop a
     *  GPS listener while the screen is off: GPS_DISABLED (1), ALL_DISABLED (2),
     *  THROTTLE_REQUESTS (4). FOREGROUND_ONLY (3) spares a foreground service. */
    fun powerSaveModeCutsGps(powerSave: Boolean, locationMode: Int): Boolean =
        powerSave && (locationMode == 1 || locationMode == 2 || locationMode == 4)

    /** Most specific explanation first: settings the user can fix, then what the
     *  receiver itself reports. */
    fun classify(i: Inputs): Cause {
        val fresh = i.statusAgeMs != null && i.statusAgeMs <= STATUS_FRESH_MS
        return when {
            i.registrationError != null -> Cause.REGISTRATION_FAILED
            !i.fineGranted -> Cause.NO_PRECISE
            !i.gpsEnabled -> Cause.PROVIDER_OFF
            i.powerSaveCutsGps && !i.interactive -> Cause.POWER_SAVER
            i.engineRunning == false -> Cause.ENGINE_STOPPED
            fresh && i.satsUsed < MIN_SATS_FOR_FIX -> Cause.NO_SATELLITES
            fresh -> Cause.NOT_DELIVERING
            else -> Cause.UNKNOWN
        }
    }

    /** One line for the alarm / notification ("GPS lost 75 s — <hint>"). */
    fun hint(c: Cause, i: Inputs): String = when (c) {
        Cause.OK -> ""
        Cause.REGISTRATION_FAILED -> "could not start GPS (${i.registrationError})"
        Cause.NO_PRECISE -> "app has only approximate location — allow Precise"
        Cause.PROVIDER_OFF -> "location is turned off in the phone settings"
        Cause.POWER_SAVER -> "Battery Saver turns GPS off with the screen off"
        Cause.ENGINE_STOPPED -> "Android stopped GPS for the app"
        Cause.NO_SATELLITES ->
            if (i.satsInView == 0) "no satellites in view — open sky needed"
            else "no satellite fix (${i.satsUsed} of ${i.satsInView} used) — sky blocked?"
        Cause.NOT_DELIVERING -> "satellites fixed (${i.satsUsed}) but no positions — restarting GPS"
        Cause.UNKNOWN -> "no satellite status from the phone"
    }

    /** Settings that would make the anchor watch lose GPS, worded for the
     *  anchor sheet (checked before the drop and while anchored). */
    fun warnings(gpsEnabled: Boolean, fineGranted: Boolean, backgroundGranted: Boolean,
                 powerSaveCutsGps: Boolean, ignoringBatteryOpt: Boolean): List<String> = buildList {
        if (!gpsEnabled) add("Location is off — turn it on, the anchor watch needs GPS.")
        if (!fineGranted) add("The app has only approximate location — allow \"Precise\" location, " +
            "or the anchor watch gets no GPS fixes.")
        if (powerSaveCutsGps) add("Battery Saver is on and turns GPS off when the screen is off — " +
            "the anchor watch would report GPS lost. Turn Battery Saver off while anchored.")
        if (!backgroundGranted) add("Location is not \"Allow all the time\" — if Android restarts " +
            "the anchor watch in the background it gets no GPS.")
        if (!ignoringBatteryOpt) add("Battery optimisation is on for the app — set it to " +
            "\"Unrestricted\" so Android does not pause the anchor watch.")
    }

    // ── Event log ───────────────────────────────────────────────────────────────

    const val LOG_MAX = 80
    private val events = ArrayDeque<String>()
    /** Called after every [log] (the service persists the log there). */
    @Volatile var onLogged: ((List<String>) -> Unit)? = null
    var wallClock: () -> Long = { System.currentTimeMillis() }

    @Synchronized fun log(msg: String) {
        val t = java.text.SimpleDateFormat("MM-dd HH:mm:ss", java.util.Locale.US)
            .format(java.util.Date(wallClock()))
        events.addLast("$t  $msg")
        while (events.size > LOG_MAX) events.removeFirst()
        onLogged?.invoke(events.toList())
    }

    @Synchronized fun entries(): List<String> = events.toList()

    /** Restores a persisted log (service start after a kill). */
    @Synchronized fun restore(saved: List<String>) {
        events.clear()
        saved.takeLast(LOG_MAX).forEach { events.addLast(it) }
    }

    @Synchronized fun clearLog() { events.clear() }
}
