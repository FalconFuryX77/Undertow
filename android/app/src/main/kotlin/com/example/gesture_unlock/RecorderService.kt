package com.example.gesture_unlock

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaRecorder
import android.media.VolumeProvider
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import java.io.File
import java.security.SecureRandom

/**
 * Records audio into encrypted files (see [RecordingFormat]), either on
 * request from the vault screen or, while *armed*, when the chosen volume
 * button is pressed the chosen number of times quickly with the screen off
 * (volume-down three times by default), or when the phone's assistant
 * button opens [AssistTriggerActivity].
 *
 * How the screen-off trigger works: while the screen is off, this service
 * holds a media session that reports "playing to a remote device". Android
 * then routes volume keys to it instead of the phone's own volume (as long
 * as nothing else is playing sound), and [onVolumePress] counts the presses.
 * When the screen turns on, the session goes inactive, so the volume keys
 * behave normally while you use the phone.
 *
 * In *capture keys* mode the two volume buttons do different things instead
 * of being counted ([CaptureKeys]): down takes a photo, up starts audio, up
 * twice quickly makes it a video, up again stops. Photos and video come
 * from [HiddenCamera], which shows nothing on the screen.
 *
 * It runs as a foreground service of type microphone (and camera, in capture
 * keys mode): Android only lets an app use either from the background if
 * that service was started while the app was on screen, which is why arming
 * happens inside the vault.
 * It is not restarted after it's killed or the phone reboots; it has to be
 * armed again.
 */
class RecorderService : Service() {
    companion object {
        const val ACTION_ARM = "arm"
        const val ACTION_DISARM = "disarm"
        const val ACTION_RECORD = "record"
        const val ACTION_STOP = "stop"

        /** From [AssistTriggerActivity]: start or stop, as the volume trigger does. */
        const val ACTION_TOGGLE = "toggle"
        const val EXTRA_KEY = "key"
        const val EXTRA_VIBRATE = "vibrate"
        const val EXTRA_ALWAYS_LISTEN = "alwaysListen"

        /** -1 for volume-down, +1 for volume-up, 0 for no volume trigger. */
        const val EXTRA_BUTTON = "button"
        const val EXTRA_PRESSES = "presses"
        const val EXTRA_ASSIST = "assist"

        /** Capture keys instead of counted presses (see [CaptureKeys]). */
        const val EXTRA_CAPTURE = "capture"

        /** Tests only: start a new file after this many frames. */
        const val EXTRA_ROTATE_FRAMES = "rotateFrames"

        /** Tests only (debug builds): write the v2.1.0 file format. */
        const val EXTRA_LEGACY_V1 = "legacyV1"

        private const val NOTIFICATION_ID = 7
        private const val CHANNEL_ID = "background"
        /** Time allowed per press: three presses within 1.5 s, five within 2.5 s. */
        private const val MS_PER_PRESS = 500L
        const val MIN_PRESSES = 2
        const val MAX_PRESSES = 6

        @Volatile var armed = false
        @Volatile var recording = false
        @Volatile var startedAtMs = 0L
        @Volatile var activeFile: File? = null
        @Volatile var lastError: String? = null
        @Volatile var triggers = 0

        /** Whether the assistant button may start and stop recordings. */
        @Volatile var assistEnabled = false

        /** Armed in capture keys mode. */
        @Volatile var captureMode = false

        /** A video (not audio) is what is recording. */
        @Volatile var video = false

        /** Photos staged by the capture keys since the service started. */
        @Volatile var photos = 0

        /** Whether a service instance exists (stop/disarm only make sense then). */
        @Volatile var running = false

        /** Short hashes of the keys in use, so each vault sees only its own state. */
        @Volatile var armedKeyId: String? = null
        @Volatile var recordingKeyId: String? = null

        fun keyId(key: ByteArray): String =
            java.security.MessageDigest.getInstance("SHA-256").digest(key).take(8)
                .joinToString("") { "%02x".format(it) }

        fun stagingDir(ctx: Context): File = File(ctx.noBackupFilesDir, "media_cache").apply { mkdirs() }
    }

    private var armedKey: ByteArray? = null
    private var vibrate = true
    private var alwaysListen = false
    private var button = -1
    private var pressesNeeded = 3
    private var session: MediaSession? = null
    private var screenReceiver: BroadcastReceiver? = null
    private var worker: RecorderThread? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private val presses = ArrayDeque<Long>()
    private val main = android.os.Handler(android.os.Looper.getMainLooper())
    private var destroyed = false
    private var rotateFrames = RecorderThread.FRAMES_PER_FILE
    private var legacyV1 = false

    // Capture keys.
    private var keys: CaptureKeys? = null
    private var camera: HiddenCamera? = null

    /** The audio just started is being replaced by a video. */
    private var upgrading = false

    /** Up was pressed again before the video had started: stop it as soon as it has. */
    private var stopWhenStarted = false
    private var audioFiles = ArrayList<File>()

    override fun onCreate() {
        super.onCreate()
        running = true
    }

    /** Debug builds only: release builds log nothing about the recorder. */
    private fun debug(msg: String) {
        if (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0) {
            android.util.Log.d("rec", msg)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_ARM -> {
                val capture = intent.getBooleanExtra(EXTRA_CAPTURE, false)
                if (!goForeground(withCamera = capture)) return START_NOT_STICKY
                armedKey = intent.getByteArrayExtra(EXTRA_KEY)
                vibrate = intent.getBooleanExtra(EXTRA_VIBRATE, true)
                alwaysListen = intent.getBooleanExtra(EXTRA_ALWAYS_LISTEN, false)
                button = intent.getIntExtra(EXTRA_BUTTON, -1).coerceIn(-1, 1)
                pressesNeeded = intent.getIntExtra(EXTRA_PRESSES, 3).coerceIn(MIN_PRESSES, MAX_PRESSES)
                assistEnabled = intent.getBooleanExtra(EXTRA_ASSIST, false)
                presses.clear()
                armed = armedKey != null
                armedKeyId = armedKey?.let { keyId(it) }
                captureMode = armed && capture
                if (captureMode) {
                    if (keys == null) keys = CaptureKeys(captureActions)
                    if (camera == null) camera = HiddenCamera(this, stagingDir(this))
                } else if (!recording) {
                    keys = null
                }
                // No volume trigger, no media session: nothing for other
                // apps to see while only the assistant button is in use.
                if (armed && (button != 0 || captureMode)) listenForTrigger() else stopListening()
                if (!armed) stopIfIdle()
            }
            ACTION_DISARM -> {
                armed = false
                captureMode = false
                if (!recording) keys = null
                assistEnabled = false
                armedKey = null
                armedKeyId = null
                stopListening()
                stopIfIdle()
            }
            ACTION_RECORD -> {
                if (!goForeground()) return START_NOT_STICKY
                rotateFrames = intent.getIntExtra(EXTRA_ROTATE_FRAMES, RecorderThread.FRAMES_PER_FILE)
                legacyV1 = intent.getBooleanExtra(EXTRA_LEGACY_V1, false) &&
                    applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0
                val key = intent.getByteArrayExtra(EXTRA_KEY)
                if (key == null || !startRecording(key)) stopIfIdle()
            }
            ACTION_STOP -> {
                if (video || upgrading) stopCapture() else stopRecording()
                stopIfIdle()
            }
            ACTION_TOGGLE -> {
                val k = keys
                if (armed && assistEnabled && captureMode && k != null) {
                    // The assistant button stands in for one press of up.
                    val now = SystemClock.elapsedRealtime()
                    k.onAdjust(1, now)
                    k.onAdjust(0, now)
                } else if (armed && assistEnabled) {
                    trigger()
                } else {
                    stopIfIdle()
                }
            }
            else -> stopIfIdle()
        }
        // Not sticky: a microphone service may not be restarted from the background.
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        destroyed = true
        // The recorder thread finishes its file on its own and then clears
        // the recording state (recorderEnded).
        worker?.requestStop()
        camera?.shutdown()
        camera = null
        keys = null
        captureMode = false
        video = false
        stopListening()
        armed = false
        assistEnabled = false
        armedKey = null
        armedKeyId = null
        running = false
        super.onDestroy()
    }

    // ─── Foreground notification ────────────────────────────────────

    /**
     * False if Android refused (no microphone permission, not on screen).
     * [withCamera] adds the camera to what the service may use, when the
     * permission has been given: without it, capture keys still record audio.
     */
    private fun goForeground(withCamera: Boolean = false): Boolean {
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Background tasks", NotificationManager.IMPORTANCE_MIN).apply {
                    setShowBadge(false)
                },
            )
        }
        @Suppress("DEPRECATION")
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            Notification.Builder(this).setPriority(Notification.PRIORITY_MIN)
        }
        // Deliberately plain. On Android 13+ it only appears in the system's
        // list of running apps unless notifications are allowed for the app.
        val n = builder
            .setSmallIcon(android.R.drawable.stat_notify_sync_noanim)
            .setContentTitle("Video Trimmer")
            .setContentText("Running in the background")
            .setOngoing(true)
            .build()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val cam = withCamera && checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
                val types = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                    (if (cam) ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA else 0)
                startForeground(NOTIFICATION_ID, n, types)
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(NOTIFICATION_ID, n)
            }
            return true
        } catch (e: Exception) {
            // No microphone permission, or not started from the screen.
            lastError = "could not start: ${e.message}"
            armed = false
            stopSelf()
            return false
        }
    }

    private fun stopIfIdle() {
        if (armed || recording || destroyed) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()
    }

    // ─── Screen-off trigger ─────────────────────────────────────────

    private fun listenForTrigger() {
        if (session == null) {
            val s = MediaSession(this, "files")
            // Volume presses are delivered through the session's callback
            // handler; without one attached, Android drops them silently.
            s.setCallback(object : MediaSession.Callback() {}, android.os.Handler(mainLooper))
            s.setPlaybackToRemote(object : VolumeProvider(VOLUME_CONTROL_RELATIVE, 100, 50) {
                override fun onAdjustVolume(direction: Int) {
                    debug("volume $direction")
                    val k = keys
                    if (captureMode && k != null) {
                        // Releases (0) matter here: they tell a held button
                        // from a second press.
                        k.onAdjust(direction, SystemClock.elapsedRealtime())
                    } else if (direction != 0) {
                        onVolumePress(direction)
                    }
                }
            })
            s.setPlaybackState(
                PlaybackState.Builder().setState(PlaybackState.STATE_PLAYING, 0, 1f).build(),
            )
            session = s
        }
        if (screenReceiver == null) {
            val r = object : BroadcastReceiver() {
                override fun onReceive(context: Context, intent: Intent) = updateSessionActive()
            }
            registerReceiver(r, IntentFilter().apply {
                addAction(Intent.ACTION_SCREEN_OFF)
                addAction(Intent.ACTION_SCREEN_ON)
            })
            screenReceiver = r
        }
        updateSessionActive()
    }

    private fun updateSessionActive() {
        val screenOn = getSystemService(PowerManager::class.java).isInteractive
        session?.isActive = armed && (alwaysListen || !screenOn)
        debug("screenOn=$screenOn active=${session?.isActive}")
    }

    private fun stopListening() {
        screenReceiver?.let {
            try {
                unregisterReceiver(it)
            } catch (_: Exception) {
            }
        }
        screenReceiver = null
        session?.isActive = false
        session?.release()
        session = null
    }

    /**
     * Counts presses of the chosen button. A press of the other button starts
     * the count again, so ordinary volume changes (which mix both) rarely
     * trigger it.
     */
    private fun onVolumePress(direction: Int) {
        if ((direction > 0) != (button > 0)) {
            presses.clear()
            return
        }
        val now = SystemClock.elapsedRealtime()
        presses.addLast(now)
        val window = MS_PER_PRESS * pressesNeeded
        while (presses.isNotEmpty() && now - presses.first() > window) presses.removeFirst()
        if (presses.size < pressesNeeded) return
        presses.clear()
        trigger()
    }

    /** Starts a recording, or stops the one in progress. */
    private fun trigger() {
        triggers++
        if (stopping) return // the last stop is still being written
        if (recording) {
            stopRecording()
            buzz(longArrayOf(0, 60, 120, 60))
        } else {
            val key = armedKey ?: return
            if (startRecording(key)) buzz(longArrayOf(0, 90))
        }
    }

    private fun buzz(pattern: LongArray) {
        if (!vibrate) return
        try {
            @Suppress("DEPRECATION")
            val v = getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                v.vibrate(VibrationEffect.createWaveform(pattern, -1))
            } else {
                @Suppress("DEPRECATION")
                v.vibrate(pattern, -1)
            }
        } catch (_: Exception) {
        }
    }

    // ─── Capture keys ───────────────────────────────────────────────

    private val captureActions = object : CaptureKeys.Actions {
        override fun photo() {
            triggers++
            val key = armedKey ?: return
            val c = camera ?: return
            c.photo(key) { ok -> if (ok) photos++ else lastError = c.lastError }
        }

        override fun startAudio(): Boolean {
            triggers++
            val key = armedKey ?: return false
            return !stopping && !recording && startRecording(key)
        }

        override fun upgradeToVideo(): Boolean {
            if (armedKey == null || camera == null || worker == null) return false
            if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                lastError = "camera permission missing"
                return false
            }
            // The audio recording gives up the microphone first; the video
            // starts (with sound) as soon as it has: see [recorderEnded].
            upgrading = true
            stopWhenStarted = false
            stopRecording()
            return true
        }

        override fun stop() {
            triggers++
            stopCapture()
        }

        override fun buzz(kind: CaptureKeys.Buzz) = buzz(
            when (kind) {
                CaptureKeys.Buzz.PHOTO -> longArrayOf(0, 25)
                CaptureKeys.Buzz.AUDIO -> longArrayOf(0, 90)
                CaptureKeys.Buzz.VIDEO -> longArrayOf(0, 280)
                CaptureKeys.Buzz.STOP -> longArrayOf(0, 60, 120, 60)
            },
        )
    }

    /** Stops whatever the capture keys have recording: the video, or the audio. */
    private fun stopCapture() {
        when {
            upgrading -> stopWhenStarted = true
            video -> camera?.stopVideo { main.post { videoEnded() } }
            else -> stopRecording()
        }
    }

    /** On the main thread, once the audio that a video replaces has let go of the microphone. */
    private fun startVideoAfterAudio() {
        val key = armedKey
        val c = camera
        // What was recorded before the second press is a fraction of a
        // second of sound that the video now covers.
        audioFiles.forEach { RecordingFormat.shred(it) }
        audioFiles.clear()
        if (key == null || c == null || destroyed) {
            upgrading = false
            captureEnded()
            return
        }
        c.startVideo(key, withMic = true) { ok ->
            main.post {
                upgrading = false
                if (ok) {
                    video = true
                    if (stopWhenStarted) {
                        stopWhenStarted = false
                        c.stopVideo { main.post { videoEnded() } }
                    }
                } else {
                    // No video: better the sound alone than nothing.
                    val why = c.lastError
                    recording = false
                    recordingKeyId = null
                    if (!stopWhenStarted && startRecording(key)) {
                        lastError = why
                        keys?.onVideoFailed(audioGoesOn = true)
                    } else {
                        lastError = why
                        captureEnded()
                    }
                }
            }
        }
    }

    private fun videoEnded() {
        video = false
        camera?.lastError?.let { lastError = it }
        captureEnded()
    }

    /** Nothing is recording any more: the keys are ready for the next press. */
    private fun captureEnded() {
        recording = false
        recordingKeyId = null
        stopWhenStarted = false
        releaseWakeLock()
        keys?.onStopped()
        if (!captureMode) keys = null
        stopIfIdle()
    }

    // ─── Recording ──────────────────────────────────────────────────

    private fun startRecording(vaultKey: ByteArray): Boolean {
        if (recording) {
            // Still finishing the last recording: refuse visibly rather than
            // pretend to start (it ends within a few seconds).
            if (stopping) {
                lastError = "microphone busy"
                return false
            }
            if (recordingKeyId == keyId(vaultKey)) return true
            // Another vault's recording holds the microphone. Say so the way
            // any busy microphone would, without naming who has it.
            lastError = "microphone busy"
            return false
        }
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            lastError = "microphone permission missing"
            return false
        }
        val t = RecorderThread(
            stagingDir(this),
            vaultKey,
            framesPerFile = rotateFrames,
            legacyV1 = legacyV1,
            onFile = { file ->
                activeFile = file
                synchronized(audioFiles) { audioFiles.add(file) }
            },
            onEnded = { thread, error -> main.post { recorderEnded(thread, error) } },
        )
        lastError = null
        synchronized(audioFiles) { audioFiles.clear() }
        worker = t
        recordingKeyId = keyId(vaultKey)
        startedAtMs = System.currentTimeMillis()
        recording = true
        acquireWakeLock()
        t.start()
        return true
    }

    /** True between asking the recorder to stop and it having stopped. */
    private var stopping = false

    /** Asks the recorder to finish; [recorderEnded] runs once it has. */
    private fun stopRecording() {
        val w = worker ?: return
        stopping = true
        w.requestStop()
    }

    /** On the main thread, after the recorder thread has closed its file. */
    private fun recorderEnded(t: RecorderThread, error: String?) {
        if (worker !== t) return
        worker = null
        stopping = false
        if (error != null) lastError = error
        activeFile = null
        if (upgrading) {
            // Still "recording": the video takes over from here.
            startVideoAfterAudio()
            return
        }
        recording = false
        recordingKeyId = null
        releaseWakeLock()
        keys?.onStopped()
        if (!captureMode) keys = null
        stopIfIdle()
    }

    private fun acquireWakeLock() {
        val pm = getSystemService(PowerManager::class.java)
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "files:sync").apply {
            setReferenceCounted(false)
            acquire(8 * 60 * 60 * 1000L)
        }
    }

    private fun releaseWakeLock() {
        try {
            wakeLock?.release()
        } catch (_: Exception) {
        }
        wakeLock = null
    }
}

/**
 * Microphone → AAC encoder → encrypted segments. Starts a new file every
 * [FRAMES_PER_FILE] frames (30 minutes), so no single recording is too big
 * to decrypt in memory when it moves into the vault, and a finished part
 * can move in while recording goes on. [requestStop] asks it to finish.
 */
class RecorderThread(
    private val dir: File,
    private val vaultKey: ByteArray,
    private val framesPerFile: Int = FRAMES_PER_FILE,
    private val legacyV1: Boolean = false,
    private val onFile: (File) -> Unit,
    private val onEnded: (RecorderThread, String?) -> Unit,
) : Thread("recorder") {
    @Volatile private var running = true

    companion object {
        const val SAMPLE_RATE = 44100
        const val BIT_RATE = 64000
        const val FRAMES_PER_FILE = 30 * 60 * SAMPLE_RATE / 1024

        /** Stop before the phone runs out of space. */
        const val MIN_FREE_BYTES = 200L * 1024 * 1024
    }

    fun requestStop() {
        running = false
    }

    private fun newWriter(): RecordingWriter {
        val name = ByteArray(12).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
        val file = File(dir, "$name.bin")
        // Marked active before it exists, so it's never offered for import
        // while it's being written.
        onFile(file)
        return RecordingWriter(file, vaultKey, legacyV1)
    }

    override fun run() {
        var writer: RecordingWriter? = null
        var record: AudioRecord? = null
        var codec: MediaCodec? = null
        var failed: String? = null
        try {
            writer = newWriter()
            var fileStartedAt = System.currentTimeMillis()
            var csd: ByteArray? = null
            var framesInFile = 0
            val minBuf = AudioRecord.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
            @Suppress("MissingPermission")
            val rec = AudioRecord(
                MediaRecorder.AudioSource.MIC,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                maxOf(minBuf * 4, 16384),
            )
            record = rec
            if (rec.state != AudioRecord.STATE_INITIALIZED) throw IllegalStateException("microphone unavailable")
            val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, 1).apply {
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setInteger(MediaFormat.KEY_BIT_RATE, BIT_RATE)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16384)
            }
            val enc = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            codec = enc
            enc.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            enc.start()
            rec.startRecording()

            val pcm = ByteArray(4096)
            val info = MediaCodec.BufferInfo()
            var samples = 0L
            var eosSent = false
            var eosDeadline = 0L
            var done = false
            var frameBuf = ByteArray(2048)
            var lastSpaceCheck = 0L
            while (!done) {
                if (!eosSent) {
                    if (running) {
                        val n = rec.read(pcm, 0, pcm.size)
                        if (n < 0) throw IllegalStateException("microphone read failed ($n)")
                        if (n > 0) {
                            val idx = enc.dequeueInputBuffer(100_000)
                            if (idx >= 0) {
                                val buf = enc.getInputBuffer(idx)!!
                                buf.clear()
                                val take = minOf(n, buf.remaining())
                                buf.put(pcm, 0, take)
                                enc.queueInputBuffer(idx, 0, take, samples * 1_000_000L / SAMPLE_RATE, 0)
                                samples += take / 2
                            }
                        }
                    } else {
                        val idx = enc.dequeueInputBuffer(100_000)
                        if (idx >= 0) {
                            enc.queueInputBuffer(idx, 0, 0, samples * 1_000_000L / SAMPLE_RATE, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            eosSent = true
                            eosDeadline = SystemClock.elapsedRealtime() + 3000
                        }
                    }
                } else if (SystemClock.elapsedRealtime() > eosDeadline) {
                    // An encoder that never reports end-of-stream mustn't
                    // hold the file open forever.
                    break
                }
                var out = enc.dequeueOutputBuffer(info, if (eosSent) 10_000 else 0)
                while (out != MediaCodec.INFO_TRY_AGAIN_LATER) {
                    if (out == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        val csdBuf = enc.outputFormat.getByteBuffer("csd-0")
                        val c = ByteArray(csdBuf?.remaining() ?: 0).also { csdBuf?.get(it) }
                        csd = c
                        writer!!.config(fileStartedAt, SAMPLE_RATE, 1, c)
                    } else if (out >= 0) {
                        val buf = enc.getOutputBuffer(out)!!
                        if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0 && info.size > 0) {
                            if (frameBuf.size < info.size) frameBuf = ByteArray(info.size)
                            buf.position(info.offset)
                            buf.get(frameBuf, 0, info.size)
                            writer!!.frame(frameBuf, 0, info.size)
                            framesInFile++
                        }
                        enc.releaseOutputBuffer(out, false)
                        if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                            done = true
                            break
                        }
                        val c = csd
                        if (framesInFile >= framesPerFile && c != null && running) {
                            writer!!.finish()
                            fileStartedAt = System.currentTimeMillis()
                            writer = newWriter()
                            writer.config(fileStartedAt, SAMPLE_RATE, 1, c)
                            framesInFile = 0
                        }
                    }
                    out = enc.dequeueOutputBuffer(info, 0)
                }
                writer!!.flushIfDue()
                val now = SystemClock.elapsedRealtime()
                if (running && now - lastSpaceCheck > 10_000) {
                    lastSpaceCheck = now
                    if (dir.usableSpace < MIN_FREE_BYTES) {
                        failed = "storage almost full"
                        running = false
                    }
                }
            }
        } catch (e: Throwable) {
            failed = e.message ?: e.toString()
        } finally {
            try {
                record?.stop()
            } catch (_: Throwable) {
            }
            record?.release()
            try {
                codec?.stop()
            } catch (_: Throwable) {
            }
            codec?.release()
            try {
                writer?.finish()
            } catch (_: Throwable) {
            }
        }
        onEnded(this, failed)
    }
}
