package com.elgassia.qthdashboard

import android.content.Context
import android.hardware.camera2.CameraManager
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import kotlin.math.PI
import kotlin.math.sin
import kotlin.math.roundToInt

/**
 * Process-wide singleton hardware driver for the anchor alarm.
 *
 * CRITICAL: there must be exactly ONE instance per process.  Both MainActivity
 * and AnchorMonitorService obtain it via [getInstance].  Two instances would each
 * request AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE and kick each other out, producing
 * the start/stop "breakup" that field testing reported.
 *
 * Audio engine: Android AudioTrack (not ToneGenerator — it has focus-conflict
 * bugs when the screen is on or another stream holds focus).
 *
 * Guaranteed loud in all conditions:
 *   1. Exclusive audio focus is held until stop(); transient focus changes are
 *      ignored (the listener is a no-op) so the alarm never self-silences.
 *   2. STREAM_ALARM is forced to max volume before play — overrides silent/mute.
 *   3. USAGE_ALARM bypasses DND "Priority Only".
 *   4. ONE track, always forced to the BUILT-IN SPEAKER — never headphones/BT/USB.
 *      The alarm must sound in the physical space; routing it (or a copy of it) to
 *      headphones is both pointless and a source of conflicts, so we never do it.
 *
 * Sound design:
 *   Warning — a single soft 880 Hz ping ONCE every 8 s (gentle nudge, one-shot).
 *   Alarm   — continuous looping siren: two tones a tritone (√2) apart sweeping
 *             400→1200 Hz, hard-clipped.  Maximally dissonant and harsh.
 */
class AnchorAlarmManager private constructor(private val appCtx: Context) : AnchorController.Hardware {

    companion object {
        @Volatile private var instance: AnchorAlarmManager? = null
        private const val HW_PREFS = "anchor_alarm_hw"
        private const val KEY_SAVED_VOL = "saved_alarm_volume"
        fun getInstance(ctx: Context): AnchorAlarmManager =
            instance ?: synchronized(this) {
                instance ?: AnchorAlarmManager(ctx.applicationContext).also { instance = it }
            }
    }

    private enum class Mode { NONE, WARNING, ALARM, TEST }

    private var cur = Mode.NONE
    private val handler = Handler(Looper.getMainLooper())
    private val A = Tuning.Audio
    private val sampleRate = A.SAMPLE_RATE

    val isTesting: Boolean get() = cur == Mode.TEST

    override val mode: AnchorController.HwMode
        get() = when (cur) {
            Mode.NONE -> AnchorController.HwMode.NONE
            Mode.WARNING -> AnchorController.HwMode.WARNING
            Mode.ALARM -> AnchorController.HwMode.ALARM
            Mode.TEST -> AnchorController.HwMode.TEST
        }

    // STREAM_ALARM volume before the alarm forced it to max (null = not forced).
    // PERSISTED (own prefs file, so the anchor's ACTION_STOP clear() keeps it): a
    // process killed while ringing must still give the user their volume back —
    // otherwise the next alarm would "save" the forced max and restore to it.
    private val hwPrefs by lazy { appCtx.getSharedPreferences(HW_PREFS, Context.MODE_PRIVATE) }
    private var savedAlarmVolume: Int? =
        try { hwPrefs.getInt(KEY_SAVED_VOL, -1).takeIf { it >= 0 } } catch (_: Exception) { null }

    private fun setSavedAlarmVolume(v: Int?) {
        savedAlarmVolume = v
        try {
            val e = hwPrefs.edit()
            if (v == null) e.remove(KEY_SAVED_VOL) else e.putInt(KEY_SAVED_VOL, v)
            e.commit()
        } catch (_: Exception) {}
    }

    // ── Audio ─────────────────────────────────────────────────────────────────
    private val audioManager by lazy { appCtx.getSystemService(Context.AUDIO_SERVICE) as AudioManager }
    private var loopTrack: AudioTrack? = null      // the ONE continuous siren track (speaker)
    private var audioFocusRequest: android.media.AudioFocusRequest? = null
    // Keep one-shot warning tracks alive until they finish, then release.
    private val oneShotTracks = mutableListOf<AudioTrack>()
    // Continuous playback = a pre-rendered, click-free buffer looped in hardware
    // (MODE_STATIC + setLoopPoints).  No feeder thread → no underruns/glitches, and
    // the buffer is already in memory → play() is effectively instant (no lag).
    private var alarmLoopBuf: ShortArray? = null

    // Alarm focus changes are ignored — an alarm must keep sounding regardless.
    private val focusListener = AudioManager.OnAudioFocusChangeListener { /* no-op */ }

    // ── Vibrator ──────────────────────────────────────────────────────────────
    private val vibrator: Vibrator by lazy {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            (appCtx.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager).defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            appCtx.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
        }
    }

    // ── Flashlight ────────────────────────────────────────────────────────────
    private var torchCameraId: String? = null
    private val cameraManager by lazy { appCtx.getSystemService(Context.CAMERA_SERVICE) as CameraManager }
    private var torchOn = false
    private val flashRunnable = object : Runnable {
        override fun run() {
            if (cur != Mode.ALARM) return
            torchOn = !torchOn
            setTorch(torchOn)
            handler.postDelayed(this, if (torchOn) 300L else 500L)
        }
    }

    // ── Wake lock ─────────────────────────────────────────────────────────────
    private var wakeLock: PowerManager.WakeLock? = null

    // ── Warning periodics ─────────────────────────────────────────────────────
    private val warningRunnable = object : Runnable {
        override fun run() {
            if (cur != Mode.WARNING) return
            vibrateShort()
            playOnce(warningBuffer())
            handler.postDelayed(this, A.WARNING_PING_INTERVAL_MS) // one gentle ping every 8 s
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Public API
    // ─────────────────────────────────────────────────────────────────────────

    /** ALARM: the siren track really exists and is playing. */
    override val soundOk: Boolean
        get() = cur != Mode.ALARM ||
            (try { loopTrack?.playState == AudioTrack.PLAYSTATE_PLAYING } catch (_: Exception) { false })

    /** Rebuild the siren track (the controller retries with backoff). */
    override fun retrySound() {
        if (cur != Mode.ALARM) return
        startAlarmSynth(maxVolume = true, volumeScale = 1.0f)
    }

    override fun startWarning() {
        if (cur == Mode.WARNING) return
        stop()
        cur = Mode.WARNING
        acquireWakeLock()
        handler.post(warningRunnable) // fires immediately, then every 8 s
    }

    override fun startAlarm() {
        if (cur == Mode.ALARM) return
        stop()
        cur = Mode.ALARM
        acquireWakeLock()
        vibrateContinuous()
        startAlarmSynth(maxVolume = true, volumeScale = 1.0f)
        handler.postDelayed(flashRunnable, 100L)
    }

    private val testAutoStop = Runnable { if (cur == Mode.TEST) stop() }

    /**
     * Quiet (10 %) looping test tone from the speaker.  Called ONLY through
     * [AnchorController.startTest], which refuses it while a real WARNING / ALARM
     * is active; a real alarm raised during the test replaces it (the controller
     * re-asserts the hardware on every evaluation).
     */
    override fun startTest() {
        if (cur == Mode.WARNING || cur == Mode.ALARM) return   // never over a real alarm
        if (cur == Mode.TEST) return
        stop()
        cur = Mode.TEST
        startAlarmSynth(maxVolume = false, volumeScale = A.TEST_VOLUME_SCALE)
        vibrateShort()
        // Safety auto-stop in case the user forgets.
        handler.removeCallbacks(testAutoStop)
        handler.postDelayed(testAutoStop, A.TEST_AUTOSTOP_MS)
    }

    /** Stops the TEST tone only — a real WARNING / ALARM is never touched. */
    override fun stopTest() {
        if (cur == Mode.TEST) stop()
    }

    override fun stop() {
        if (cur == Mode.NONE && loopTrack == null && oneShotTracks.isEmpty() &&
            wakeLock == null && savedAlarmVolume == null && !torchOn) return  // already quiet
        cur = Mode.NONE
        handler.removeCallbacks(warningRunnable)
        handler.removeCallbacks(flashRunnable)
        handler.removeCallbacks(vibrateRunnable)
        handler.removeCallbacks(testAutoStop)
        stopAudio()
        try { vibrator.cancel() } catch (_: Exception) {}
        setTorch(false)
        torchOn = false
        releaseWakeLock()
        restoreAlarmVolume()
    }

    // ─────────────────────────────────────────────────────────────────────────
    // PCM synthesis
    // ─────────────────────────────────────────────────────────────────────────

    private fun synthesise(durationMs: Int, amplitude: Double, block: (t: Double) -> Double): ShortArray {
        val numSamples = sampleRate * durationMs / 1000
        val buf = ShortArray(numSamples)
        for (i in 0 until numSamples) {
            val t = i.toDouble() / sampleRate
            val s = (block(t) * amplitude).coerceIn(-1.0, 1.0)
            buf[i] = (s * Short.MAX_VALUE).roundToInt().toShort()
        }
        return buf
    }

    /** Single soft ping with a smooth fade-out — gentle, one-shot. Cached. */
    private var warningBuf: ShortArray? = null
    private fun warningBuffer(): ShortArray = warningBuf ?: synthesise(A.WARNING_PING_MS, A.WARNING_AMPLITUDE) { t ->
        val durSec = A.WARNING_PING_MS / 1000.0
        val env = 1.0 - (t / durSec)          // linear fade across the ping
        sin(2 * PI * A.WARNING_FREQ_HZ * t) * env
    }.also { warningBuf = it }

    /**
     * The continuous alarm tone, rendered ONCE into a 2 s buffer that loops
     * seamlessly in hardware.
     *
     * Timbre (kept from the previous design — the crew liked it): two oscillators a
     * tritone (×√2) apart, the fundamental wailing 400 Hz → 1200 Hz → 400 Hz across
     * the 2 s loop, summed and hard-clipped — deliberately harsh and dissonant.
     *
     * Seam: the buffer is amplitude-enveloped to zero over the first/last 6 ms, so
     * when hardware jumps from the end back to the start there is no discontinuity
     * (no click).  The result reads as a steady ~0.5 Hz "throb", which is fine — even
     * desirable — for an alarm.  Cached after the first build.
     */
    private fun alarmLoop(): ShortArray {
        alarmLoopBuf?.let { return it }
        val loopSec = A.SIREN_LOOP_SEC
        val n = (sampleRate * loopSec).toInt()
        val buf = ShortArray(n)
        val twoPi = 2 * PI
        val fade = sampleRate * A.SIREN_FADE_MS / 1000   // raised edges for a click-free seam
        var phase1 = 0.0
        var phase2 = 0.0
        for (i in 0 until n) {
            val t = i.toDouble() / sampleRate
            val sweep = 0.5 - 0.5 * Math.cos(twoPi * t / loopSec) // 0→1→0 over the loop
            val f1 = A.SIREN_FREQ_LOW_HZ + A.SIREN_FREQ_SWEEP_HZ * sweep
            phase1 += twoPi * f1 / sampleRate
            phase2 += twoPi * (f1 * A.SIREN_TRITONE) / sampleRate
            if (phase1 > twoPi) phase1 -= twoPi
            if (phase2 > twoPi) phase2 -= twoPi
            var s = Math.sin(phase1) + Math.sin(phase2)
            if (s > A.SIREN_CLIP) s = A.SIREN_CLIP else if (s < -A.SIREN_CLIP) s = -A.SIREN_CLIP
            val env = when {
                i < fade      -> i.toDouble() / fade
                i >= n - fade -> (n - i).toDouble() / fade
                else          -> 1.0
            }
            buf[i] = (s * env * A.SIREN_AMPLITUDE * Short.MAX_VALUE).roundToInt().toShort()
        }
        alarmLoopBuf = buf
        return buf
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Audio playback
    // ─────────────────────────────────────────────────────────────────────────

    private fun buildAudioAttributes(): AudioAttributes =
        AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()

    private fun requestFocus(exclusive: Boolean) {
        try { requestFocusUnsafe(exclusive) } catch (_: Exception) {}
    }

    private fun requestFocusUnsafe(exclusive: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (audioFocusRequest != null) return // already held
            val req = android.media.AudioFocusRequest.Builder(
                if (exclusive) AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE
                else AudioManager.AUDIOFOCUS_GAIN_TRANSIENT
            )
                .setAudioAttributes(buildAudioAttributes())
                .setAcceptsDelayedFocusGain(false)
                .setWillPauseWhenDucked(false)
                .setOnAudioFocusChangeListener(focusListener)
                .build()
            audioManager.requestAudioFocus(req)
            audioFocusRequest = req
        } else {
            @Suppress("DEPRECATION")
            audioManager.requestAudioFocus(focusListener, AudioManager.STREAM_ALARM,
                AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
        }
    }

    private fun forceMaxAlarmVolume() {
        // Remember the user's volume once per ringing period; stop() restores it.
        if (savedAlarmVolume == null) {
            setSavedAlarmVolume(try { audioManager.getStreamVolume(AudioManager.STREAM_ALARM) }
                                catch (_: Exception) { null })
        }
        // May throw (e.g. a DND policy SecurityException): never let that abort
        // the siren start — the track still plays at the current volume.
        try {
            audioManager.setStreamVolume(
                AudioManager.STREAM_ALARM,
                audioManager.getStreamMaxVolume(AudioManager.STREAM_ALARM),
                0,
            )
        } catch (_: Exception) {}
    }

    private fun restoreAlarmVolume() {
        val v = savedAlarmVolume ?: return
        setSavedAlarmVolume(null)
        try { audioManager.setStreamVolume(AudioManager.STREAM_ALARM, v, 0) } catch (_: Exception) {}
    }

    private fun forceMaxAlarmVolumeIf(maxVolume: Boolean) { if (maxVolume) forceMaxAlarmVolume() }

    /**
     * Force a track to the BUILT-IN SPEAKER regardless of headphone/BT/USB routing.
     * The alarm must ALWAYS sound from the device speaker — never only into
     * headphones (the dangerous case is the crew not hearing it in the space).
     */
    private fun pinToSpeaker(track: AudioTrack) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                val spk = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                    .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
                if (spk != null) track.setPreferredDevice(spk)
            } catch (_: Exception) {}
        }
    }

    /**
     * Create a MODE_STATIC track holding [buf].  The PCM is pre-loaded BEFORE play(),
     * so playback starts immediately and reliably — there is no MODE_STREAM warm-up
     * race (the cause of the dropped first warning ping) and nothing to underrun.
     * [loop] = true loops forever in hardware (siren); false plays [buf] once (ping).
     */
    private fun newStaticTrack(buf: ShortArray, volumeScale: Float, loop: Boolean): AudioTrack {
        val bytes = buf.size * 2
        val track = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            AudioTrack.Builder()
                .setAudioAttributes(buildAudioAttributes())
                .setAudioFormat(AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(sampleRate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build())
                .setBufferSizeInBytes(bytes)
                .setTransferMode(AudioTrack.MODE_STATIC)
                .build()
        } else {
            @Suppress("DEPRECATION")
            AudioTrack(AudioManager.STREAM_ALARM, sampleRate,
                AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT,
                bytes, AudioTrack.MODE_STATIC)
        }
        track.write(buf, 0, buf.size)                          // load the whole buffer up front
        if (loop) track.setLoopPoints(0, buf.size, -1)         // -1 = loop indefinitely
        if (volumeScale < 1.0f) track.setVolume(volumeScale)
        return track
    }

    /**
     * Continuous alarm siren — a pre-rendered seamless loop ([alarmLoop]) played in
     * MODE_STATIC and looped in hardware by ONE track forced to the BUILT-IN SPEAKER.
     *
     * Reliable by construction:
     *   • Exactly one track, always on the device speaker — never headphones/BT/USB.
     *     No second source, so nothing to conflict, comb-filter or "duplicate".
     *   • No feeder thread → nothing can underrun → no glitches/break-up.
     *   • Buffer already resident → play() is effectively instant → no startup lag.
     */
    private fun startAlarmSynth(maxVolume: Boolean, volumeScale: Float) {
        stopAudio()
        forceMaxAlarmVolumeIf(maxVolume)
        requestFocus(exclusive = maxVolume)
        try {
            val speaker = newStaticTrack(alarmLoop(), volumeScale, loop = true)
            pinToSpeaker(speaker)
            speaker.play()
            loopTrack = speaker
        } catch (_: Exception) {}
    }

    /** One-shot playback (warning ping) — single speaker-pinned track, auto-released.
     *  MODE_STATIC: the buffer is loaded before play(), so the ping is never dropped
     *  to a cold-track warm-up race the way a MODE_STREAM play-then-write would be. */
    private fun playOnce(pcm: ShortArray) {
        forceMaxAlarmVolume()
        requestFocus(exclusive = false)
        val durationMs = (pcm.size.toLong() * 1000L / sampleRate) + 250L
        try {
            val track = newStaticTrack(pcm, 1.0f, loop = false)
            pinToSpeaker(track)
            track.play()
            oneShotTracks.add(track)
            handler.postDelayed({ releaseOneShot(track) }, durationMs)
        } catch (_: Exception) {}
    }

    private fun releaseOneShot(track: AudioTrack) {
        try { track.stop(); track.release() } catch (_: Exception) {}
        oneShotTracks.remove(track)
    }

    private fun stopAudio() {
        try { loopTrack?.stop() } catch (_: Exception) {}
        try { loopTrack?.release() } catch (_: Exception) {}
        loopTrack = null
        for (t in oneShotTracks.toList()) { try { t.stop(); t.release() } catch (_: Exception) {} }
        oneShotTracks.clear()
        abandonFocus()
    }

    private fun abandonFocus() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            audioFocusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
        } else {
            @Suppress("DEPRECATION")
            audioManager.abandonAudioFocus(focusListener)
        }
        audioFocusRequest = null
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Vibration / flashlight / wake lock
    // ─────────────────────────────────────────────────────────────────────────

    /**
     * Vibrates [pattern] once, as an ALARM.  Without the alarm usage Android 10+
     * silently drops vibrations from a background process ("Ignoring incoming
     * vibration as process is background") — and the anchor alarm normally
     * rings from the background service: no vibration at all (field report
     * 2026-12-26).  The alarm usage also passes DND and "touch vibration off".
     */
    private fun vibrateAlarm(pattern: LongArray) {
        try {
            when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU -> vibrator.vibrate(
                    VibrationEffect.createWaveform(pattern, -1),
                    android.os.VibrationAttributes.createForUsage(android.os.VibrationAttributes.USAGE_ALARM))
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O -> @Suppress("DEPRECATION") vibrator.vibrate(
                    VibrationEffect.createWaveform(pattern, -1),
                    AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build())
                else -> @Suppress("DEPRECATION") vibrator.vibrate(pattern, -1)
            }
        } catch (_: Exception) {}
    }

    private fun vibrateShort() = vibrateAlarm(longArrayOf(0L, 80L, 60L, 80L))

    private val alarmVibration = longArrayOf(0L, 600L, 200L, 600L, 200L)
    private val alarmVibrationMs = alarmVibration.sum()

    /** The alarm pattern, re-issued every cycle while ringing (not one
     *  repeating vibration): any other vibration — a touch haptic, a
     *  notification — replaces a running one, and a repeat would never come
     *  back after that. */
    private val vibrateRunnable = object : Runnable {
        override fun run() {
            if (cur != Mode.ALARM) return
            vibrateAlarm(alarmVibration)
            handler.postDelayed(this, alarmVibrationMs)
        }
    }

    private fun vibrateContinuous() {
        handler.removeCallbacks(vibrateRunnable)
        handler.post(vibrateRunnable)
    }

    private fun setTorch(on: Boolean) {
        try {
            val id = torchCameraId ?: run {
                val found = cameraManager.cameraIdList.firstOrNull() ?: return
                torchCameraId = found
                found
            }
            cameraManager.setTorchMode(id, on)
        } catch (_: Exception) {}
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        try {
            val pm = appCtx.getSystemService(Context.POWER_SERVICE) as PowerManager
            @Suppress("DEPRECATION")
            wakeLock = pm.newWakeLock(
                PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
                "QTHDashboard:AnchorAlarm")
            wakeLock?.acquire(10 * 60 * 1000L)
        } catch (_: Exception) {}
    }

    private fun releaseWakeLock() {
        try { if (wakeLock?.isHeld == true) wakeLock?.release() } catch (_: Exception) {}
        wakeLock = null
    }
}
