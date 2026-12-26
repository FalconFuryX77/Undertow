package com.videotrimmer.local

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.TotalCaptureResult
import android.hardware.camera2.params.DynamicRangeProfiles
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.view.OrientationEventListener
import android.view.Surface
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * The camera with no screen: photos and video taken with the hidden
 * recorder's capture keys while the phone is locked and dark. Nothing is
 * previewed anywhere. Each photo and video is sealed to the vault's public
 * key as it is captured ([RecordingFormat]) and waits in the staging area
 * until its vault is next opened; the phone can't read them back.
 *
 * How large and how good is [quality]'s business. Never flash or light, and
 * no raw photos: they take too long, and too much memory, for a press that
 * has to count.
 *
 * The camera stays open for a few seconds after a photo, so the next press
 * is instant, then closes. Always the back camera. No place is recorded:
 * taking the phone's position while locked would need a further permission
 * and a further always-on indicator.
 */
class HiddenCamera(private val ctx: Context, private val stagingDir: File) {
    companion object {
        /** How long the camera stays open after the last photo. */
        const val IDLE_CLOSE_MS = 8000L

        /** The staged photo being written; never offered for import. */
        @Volatile var activeFile: File? = null

        /**
         * The staged files of the video being written; never offered for
         * import. A field of its own, not the in-vault camera's: this
         * camera runs in the recorder's process, the in-vault one in the
         * main process.
         */
        val videosInUse = FilesInUse()
    }

    private val thread = HandlerThread("hidden-camera").apply { start() }
    private val cb = Handler(thread.looper)
    private val cbExecutor = Executor { cb.post(it) }
    private val ops = Executors.newSingleThreadExecutor()
    private val manager = ctx.getSystemService(CameraManager::class.java)

    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var chars: CameraCharacteristics? = null
    private var still: PhotoReader<ByteArray>? = null
    @Volatile private var snapshot: PhotoReader<ByteArray>? = null
    private var texture: SurfaceTexture? = null
    private var sink: Surface? = null
    private var plans: List<VideoPlan> = emptyList()

    /** What the vault's owner chose, handed over when the recorder was armed. */
    @Volatile var quality = Quality()
        set(value) {
            if (field == value) return
            field = value
            stillSize = null
            // Opened for the old one: the next press opens it anew.
            ops.execute { if (recorder == null) closeCamera() }
        }
    @Volatile private var recorder: VideoRecorder? = null

    /** How large a photo is when no video is recording; null: not worked out yet. */
    @Volatile private var stillSize: Pair<Int, Int>? = null

    @Volatile private var deviceOrientation = 0
    private var orientation: OrientationEventListener? = null

    /** Photos staged since the service started (tests, and the status). */
    @Volatile var photos = 0
        private set

    @Volatile var recordingVideo = false
        private set

    @Volatile var lastError: String? = null
        private set

    private val closeWhenIdle = Runnable { ops.execute { if (recorder == null) closeCamera() } }

    // ─── What the service asks for ─────────────────────────────────

    /**
     * Why no photo can be taken now; null: it is tried. Known without opening
     * the camera, so that a press is answered at once.
     */
    fun photoRefusal(): String? {
        val video = recorder != null
        return CaptureKeys.PhotoAtPress.refusal(
            mayUseCamera = ctx.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED,
            duringVideo = video,
            size = if (video) snapshot?.let { it.width to it.height } else sizeOfStills(),
            free = stagingDir.usableSpace,
        )
    }

    private fun sizeOfStills(): Pair<Int, Int>? = stillSize ?: try {
        quality.photo.pick(PhoneOffer.usualJpegs(manager.getCameraCharacteristics(backCamera()))).also { stillSize = it }
    } catch (_: Exception) {
        null // the camera itself will say what is wrong
    }

    /** Takes one photo and stages it for [recKey]. Returns at once; [onDone] says whether it was staged. */
    fun photo(recKey: ByteArray, onDone: (Boolean) -> Unit = {}) {
        ops.execute {
            var ok = false
            try {
                openIfNeeded()
                val jpeg = capture()
                stage(recKey, jpeg)
                jpeg.fill(0)
                photos++
                lastError = null
                ok = true
            } catch (e: Throwable) {
                lastError = "photo: ${e.message}"
                // A camera that failed is opened afresh for the next press.
                if (recorder == null) closeCamera()
            }
            if (recorder == null && ok) idleSoon()
            onDone(ok)
        }
    }

    /**
     * Starts a video for [recKey], with sound if [withMic]. [onResult]
     * gets whether it started; [onEnded] runs if it later ends on its own.
     */
    fun startVideo(recKey: ByteArray, withMic: Boolean, onResult: (Boolean) -> Unit) {
        ops.execute {
            try {
                check(recorder == null) { "already recording" }
                cb.removeCallbacks(closeWhenIdle)
                val mic = withMic &&
                    ctx.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
                startBest(recKey, if (mic) quality.video.sounds(PhoneOffer.unprocessedSound(ctx)) else emptyList())
                recordingVideo = true
                lastError = null
                onResult(true)
            } catch (e: Throwable) {
                lastError = "video: ${e.message}"
                closeCamera()
                onResult(false)
            }
        }
    }

    /**
     * Starts the best video the camera takes: the level the vault's owner
     * chose, or the next lower one it doesn't refuse, down to 720p. A worse
     * recording beats none. Photos can be taken during it, unless the camera
     * refuses that at every level.
     */
    private fun startBest(recKey: ByteArray, sounds: List<SoundPlan>) {
        openIfNeeded()
        var failed: Throwable? = null
        for (withPhotos in listOf(true, false)) {
            for (plan in plans) {
                var rec: VideoRecorder? = null
                try {
                    openIfNeeded() // a refusal can cost the camera
                    val bootClock = chars?.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE) ==
                        CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME
                    rec = VideoRecorder(stagingDir, recKey, plan, sounds, captureRotation(), bootClock, null, onWriting = videosInUse.writer())
                    rec.prepare()
                    val snap = if (withPhotos) PhotoReader.jpeg(plan.width, plan.height, cb) else null
                    snapshot = snap
                    startSession(listOfNotNull(sink!!, rec.inputSurface, snap?.surface), tenBit = rec.inputSurface.takeIf { plan.tenBit })
                    repeat(record = true, extra = rec.inputSurface, fps = plan.fps)
                    rec.start()
                    recorder = rec
                    return
                } catch (e: Throwable) {
                    failed = e
                    try {
                        rec?.abort()
                    } catch (_: Throwable) {
                    }
                    snapshot?.close()
                    snapshot = null
                }
            }
        }
        throw failed ?: IllegalStateException("no video size this phone can encode")
    }

    /** Finishes the video, if one is recording; [onDone] runs when its file is complete. */
    fun stopVideo(onDone: () -> Unit) {
        ops.execute {
            val rec = recorder
            recorder = null
            if (rec != null) {
                try {
                    session?.stopRepeating()
                    session?.abortCaptures()
                } catch (_: Exception) {
                }
                try {
                    session?.close()
                } catch (_: Exception) {
                }
                session = null
                val error = rec.stop()
                if (error != null) lastError = "video: $error"
                snapshot?.close()
                snapshot = null
                recordingVideo = false
                closeCamera()
            }
            onDone()
        }
    }

    /** From the service's onDestroy: finish what is being written, let go of the camera. */
    fun shutdown() {
        stopVideo {
            closeCamera()
            thread.quitSafely()
        }
        ops.shutdown()
    }

    // ─── Camera ────────────────────────────────────────────────────

    private fun idleSoon() {
        cb.removeCallbacks(closeWhenIdle)
        cb.postDelayed(closeWhenIdle, IDLE_CLOSE_MS)
    }

    private fun backCamera(): String {
        val ids = manager.cameraIdList
        return ids.firstOrNull {
            manager.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK
        } ?: ids.firstOrNull() ?: throw IllegalStateException("no camera")
    }

    @SuppressLint("MissingPermission")
    private fun openIfNeeded() {
        cb.removeCallbacks(closeWhenIdle)
        if (device != null && session != null) return
        closeCamera()
        check(ctx.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            "camera permission missing"
        }
        val id = backCamera()
        val c = manager.getCameraCharacteristics(id)
        chars = c
        val map = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            ?: throw IllegalStateException("camera has no stream configuration")
        val q = quality
        val jpegs = map.getOutputSizes(ImageFormat.JPEG).map { it.width to it.height }
        val previews = map.getOutputSizes(SurfaceTexture::class.java).map { it.width to it.height }
        plans = q.video.plans(PhoneOffer.camera(c), PhoneOffer.encoders, q.tenBit)
        // Camera2 wants somewhere to send a running picture while it settles
        // exposure and focus. This one is never shown.
        val small = Sizes.pick(previews, 4.0 / 3, 640 * 480)
        val t = SurfaceTexture(false).apply { setDefaultBufferSize(small.first, small.second) }
        texture = t
        sink = Surface(t)
        if (orientation == null) {
            orientation = object : OrientationEventListener(ctx) {
                override fun onOrientationChanged(o: Int) {
                    if (o != ORIENTATION_UNKNOWN) deviceOrientation = o
                }
            }.also { l -> cb.post { l.enable() } }
        }
        device = openDevice(id)
        // The chosen size, or, if the camera refuses it, the usual one.
        val sizes = listOf(q.photo.pick(jpegs), PhotoLevel.STANDARD.pick(jpegs)).distinct()
        for ((i, s) in sizes.withIndex()) {
            try {
                still = PhotoReader.jpeg(s.first, s.second, cb)
                startSession(listOf(sink!!, still!!.surface))
                break
            } catch (e: Exception) {
                still?.close()
                still = null
                if (i == sizes.lastIndex) throw e
            }
        }
        settle()
    }

    @SuppressLint("MissingPermission")
    private fun openDevice(id: String): CameraDevice {
        val latch = CountDownLatch(1)
        var dev: CameraDevice? = null
        var err: String? = null
        manager.openCamera(id, object : CameraDevice.StateCallback() {
            override fun onOpened(d: CameraDevice) {
                dev = d
                latch.countDown()
            }

            override fun onDisconnected(d: CameraDevice) {
                d.close()
                if (dev == null) {
                    err = "the camera is in use by another app"
                    latch.countDown()
                } else if (device === d) {
                    // Taken away (another app, or the system): forget it, so
                    // the next press opens it again.
                    device = null
                    session = null
                }
            }

            override fun onError(d: CameraDevice, error: Int) {
                d.close()
                if (dev == null) {
                    err = "the camera failed to open ($error)"
                    latch.countDown()
                } else if (device === d) {
                    device = null
                    session = null
                }
            }
        }, cb)
        check(latch.await(10, TimeUnit.SECONDS)) { "the camera didn't open" }
        return dev ?: throw IllegalStateException(err ?: "the camera didn't open")
    }

    /** [tenBit]: the one of [outputs] that gets 10 bits a colour. */
    private fun startSession(outputs: List<Surface>, tenBit: Surface? = null) {
        val d = device ?: throw IllegalStateException("camera closed")
        try {
            session?.close()
        } catch (_: Exception) {
        }
        session = null
        val latch = CountDownLatch(1)
        var s: CameraCaptureSession? = null
        val callback = object : CameraCaptureSession.StateCallback() {
            override fun onConfigured(cs: CameraCaptureSession) {
                s = cs
                latch.countDown()
            }

            override fun onConfigureFailed(cs: CameraCaptureSession) {
                latch.countDown()
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            d.createCaptureSession(
                SessionConfiguration(
                    SessionConfiguration.SESSION_REGULAR,
                    outputs.map { o ->
                        OutputConfiguration(o).also {
                            if (o === tenBit && Build.VERSION.SDK_INT >= 33) it.dynamicRangeProfile = DynamicRangeProfiles.HLG10
                        }
                    },
                    cbExecutor,
                    callback,
                ),
            )
        } else {
            @Suppress("DEPRECATION")
            d.createCaptureSession(outputs, callback, cb)
        }
        check(latch.await(10, TimeUnit.SECONDS)) { "the camera session didn't start" }
        session = s ?: throw IllegalStateException("the camera session failed")
    }

    private fun afMode(video: Boolean): Int? {
        val modes = chars?.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES) ?: return null
        val want = if (video) CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO else CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE
        return want.takeIf { it in modes }
    }

    private fun repeat(record: Boolean, extra: Surface? = null, fps: Int = 30, onResult: ((TotalCaptureResult) -> Unit)? = null) {
        val d = device ?: throw IllegalStateException("camera closed")
        val s = session ?: throw IllegalStateException("camera closed")
        val b = d.createCaptureRequest(if (record) CameraDevice.TEMPLATE_RECORD else CameraDevice.TEMPLATE_PREVIEW)
        b.addTarget(sink!!)
        extra?.let { b.addTarget(it) }
        b.set(CaptureRequest.CONTROL_MODE, CaptureRequest.CONTROL_MODE_AUTO)
        afMode(record)?.let { b.set(CaptureRequest.CONTROL_AF_MODE, it) }
        if (record) {
            chars?.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
                ?.filter { it.upper == fps }
                ?.maxByOrNull { it.lower }
                ?.let { b.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, it) }
        }
        if (quality.lessProcessed) Look.leaveAlone(b, chars!!)
        val listener = onResult?.let { f ->
            object : CameraCaptureSession.CaptureCallback() {
                override fun onCaptureCompleted(cs: CameraCaptureSession, r: CaptureRequest, result: TotalCaptureResult) = f(result)
            }
        }
        s.setRepeatingRequest(b.build(), listener, cb)
    }

    /**
     * Runs the unseen picture until the exposure has settled, or
     * [Exposure.SETTLE_MS] at most: a photo taken the instant a camera
     * opens is black.
     */
    private fun settle() {
        val settled = CountDownLatch(1)
        repeat(record = false) { r ->
            if (Exposure.settled(r.get(CaptureResult.CONTROL_AE_STATE))) settled.countDown()
        }
        settled.await(Exposure.SETTLE_MS, TimeUnit.MILLISECONDS)
        // Keep it running (for the next photo), without the listener.
        try {
            repeat(record = false)
        } catch (_: Exception) {
        }
    }

    private fun captureRotation(): Int {
        val sensor = chars?.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
        val dev = (deviceOrientation + 45) / 90 * 90 % 360
        return (sensor + dev + 360) % 360
    }

    private fun capture(): ByteArray {
        val d = device ?: throw IllegalStateException("camera closed")
        val s = session ?: throw IllegalStateException("camera closed")
        val video = recorder
        val reader = (if (video != null) snapshot else still)
            ?: throw IllegalStateException(if (video != null) "this camera takes no photos during such a video" else "camera closed")
        // Asked first: a photo that nothing can hold would be lost.
        check(RecordingRoom.holdsPhoto(stagingDir.usableSpace, reader.width, reader.height)) { "storage full, no photo taken" }
        val latch = CountDownLatch(1)
        var bytes: ByteArray? = null
        val b = d.createCaptureRequest(if (video != null) CameraDevice.TEMPLATE_VIDEO_SNAPSHOT else CameraDevice.TEMPLATE_STILL_CAPTURE)
        b.addTarget(reader.surface)
        b.addTarget(sink!!)
        // The video must not lose frames to the photo.
        video?.let { b.addTarget(it.inputSurface) }
        b.set(CaptureRequest.JPEG_ORIENTATION, captureRotation())
        b.set(CaptureRequest.JPEG_QUALITY, quality.photo.quality.toByte())
        afMode(video != null)?.let { b.set(CaptureRequest.CONTROL_AF_MODE, it) }
        if (quality.lessProcessed) Look.leaveAlone(b, chars!!)
        val mine = reader.match.ask {
            bytes = it
            latch.countDown()
        }
        try {
            s.capture(b.build(), object : CameraCaptureSession.CaptureCallback() {
                override fun onCaptureStarted(cs: CameraCaptureSession, q: CaptureRequest, timestamp: Long, frame: Long) =
                    reader.match.exposed(mine, timestamp)
            }, cb)
            latch.await(10, TimeUnit.SECONDS)
        } finally {
            reader.match.giveUp(mine, mayStillCome = true)
        }
        return bytes ?: throw IllegalStateException("the photo didn't arrive")
    }

    /** Seals one JPEG to the vault's key as a staged file of its own. */
    private fun stage(recKey: ByteArray, jpeg: ByteArray) {
        val file = RecordingFormat.newFile(stagingDir)
        activeFile = file
        try {
            StagedPhoto.write(file, recKey, jpeg, System.currentTimeMillis())
        } finally {
            activeFile = null
        }
    }

    private fun closeCamera() {
        cb.removeCallbacks(closeWhenIdle)
        try {
            session?.close()
        } catch (_: Exception) {
        }
        session = null
        try {
            device?.close()
        } catch (_: Exception) {
        }
        device = null
        still?.close()
        still = null
        sink?.release()
        sink = null
        texture?.release()
        texture = null
        orientation?.let { l -> cb.post { l.disable() } }
        orientation = null
    }
}
