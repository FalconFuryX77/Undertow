package com.example.gesture_unlock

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
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.ImageReader
import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.util.Size
import android.view.OrientationEventListener
import android.view.Surface
import java.io.File
import java.nio.ByteBuffer
import java.security.SecureRandom
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.math.abs

/**
 * The camera with no screen: photos and video taken with the hidden
 * recorder's capture keys while the phone is locked and dark. Nothing is
 * previewed anywhere. Each photo and video is sealed to the vault's public
 * key as it is captured ([RecordingFormat]) and waits in the staging area
 * until its vault is next opened; the phone can't read them back.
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

        /** The longest the first photo waits for the exposure to settle. */
        const val SETTLE_MS = 700L

        /** The staged photo being written; never offered for import. */
        @Volatile var activeFile: File? = null

        /**
         * The staged video being written; never offered for import. Its
         * own field, not the in-vault camera's: this camera runs in the
         * recorder's process, the in-vault one in the main process.
         */
        @Volatile var activeVideo: File? = null
    }

    private val thread = HandlerThread("hidden-camera").apply { start() }
    private val cb = Handler(thread.looper)
    private val cbExecutor = Executor { cb.post(it) }
    private val ops = Executors.newSingleThreadExecutor()
    private val manager = ctx.getSystemService(CameraManager::class.java)

    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var chars: CameraCharacteristics? = null
    private var still: ImageReader? = null
    private var snapshot: ImageReader? = null
    private var texture: SurfaceTexture? = null
    private var sink: Surface? = null
    private var videoSize = Size(1280, 720)
    private var recorder: VideoRecorder? = null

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

    /** Takes one photo and stages it for [vaultKey]. Returns at once; [onDone] says whether it was staged. */
    fun photo(vaultKey: ByteArray, onDone: (Boolean) -> Unit = {}) {
        ops.execute {
            var ok = false
            try {
                openIfNeeded()
                val jpeg = capture()
                stage(vaultKey, jpeg)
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
     * Starts a video for [vaultKey], with sound if [withMic]. [onResult]
     * gets whether it started; [onEnded] runs if it later ends on its own.
     */
    fun startVideo(vaultKey: ByteArray, withMic: Boolean, onResult: (Boolean) -> Unit) {
        ops.execute {
            var rec: VideoRecorder? = null
            try {
                check(recorder == null) { "already recording" }
                cb.removeCallbacks(closeWhenIdle)
                openIfNeeded()
                val bootClock = chars?.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE) ==
                    CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME
                val mic = withMic &&
                    ctx.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
                rec = VideoRecorder(stagingDir, vaultKey, videoSize, captureRotation(), mic, bootClock, null)
                activeVideo = rec.file
                rec.prepare()
                val snap = ImageReader.newInstance(videoSize.width, videoSize.height, ImageFormat.JPEG, 2)
                snapshot = snap
                startSession(listOf(sink!!, rec.inputSurface, snap.surface))
                repeat(record = true, extra = rec.inputSurface)
                rec.start()
                recorder = rec
                recordingVideo = true
                lastError = null
                onResult(true)
            } catch (e: Throwable) {
                lastError = "video: ${e.message}"
                try {
                    rec?.abort()
                } catch (_: Throwable) {
                }
                activeVideo = null
                snapshot?.close()
                snapshot = null
                closeCamera()
                onResult(false)
            }
        }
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
                activeVideo = null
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

    @SuppressLint("MissingPermission")
    private fun openIfNeeded() {
        cb.removeCallbacks(closeWhenIdle)
        if (device != null && session != null) return
        closeCamera()
        check(ctx.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            "camera permission missing"
        }
        val ids = manager.cameraIdList
        val id = ids.firstOrNull {
            manager.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK
        } ?: ids.firstOrNull() ?: throw IllegalStateException("no camera")
        val c = manager.getCameraCharacteristics(id)
        chars = c
        val map = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            ?: throw IllegalStateException("camera has no stream configuration")
        val stillSize = pick(map.getOutputSizes(ImageFormat.JPEG), 4.0 / 3, 12_600_000)
        val previews = map.getOutputSizes(SurfaceTexture::class.java)
        videoSize = pickVideoSize(map.getOutputSizes(MediaCodec::class.java) ?: previews)
        // Camera2 wants somewhere to send a running picture while it settles
        // exposure and focus. This one is never shown.
        val small = pick(previews, stillSize.width.toDouble() / stillSize.height, 640 * 480)
        val t = SurfaceTexture(false).apply { setDefaultBufferSize(small.width, small.height) }
        texture = t
        sink = Surface(t)
        still = ImageReader.newInstance(stillSize.width, stillSize.height, ImageFormat.JPEG, 2)
        if (orientation == null) {
            orientation = object : OrientationEventListener(ctx) {
                override fun onOrientationChanged(o: Int) {
                    if (o != ORIENTATION_UNKNOWN) deviceOrientation = o
                }
            }.also { l -> cb.post { l.enable() } }
        }
        device = openDevice(id)
        startSession(listOf(sink!!, still!!.surface))
        settle()
    }

    private fun pick(sizes: Array<Size>?, aspect: Double, maxPixels: Int): Size {
        val all = sizes?.toList().orEmpty()
        require(all.isNotEmpty()) { "camera offers no sizes" }
        val fits = all.filter { it.width.toLong() * it.height <= maxPixels }
        val near = fits.filter { abs(it.width.toDouble() / it.height - aspect) < 0.02 }
        return (near.ifEmpty { fits }.ifEmpty { listOf(all.minBy { it.width.toLong() * it.height }) })
            .maxBy { it.width.toLong() * it.height }
    }

    private fun pickVideoSize(sizes: Array<Size>): Size {
        val caps = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
            .filter { it.isEncoder && it.supportedTypes.any { t -> t.equals(MediaFormat.MIMETYPE_VIDEO_AVC, true) } }
            .map { it.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC).videoCapabilities }
        fun encodable(s: Size) = caps.any { it.isSizeSupported(s.width, s.height) }
        val ok = sizes.filter { encodable(it) && it.width.toLong() * it.height <= 1920L * 1080 }
        for (want in listOf(Size(1920, 1080), Size(1280, 720))) if (want in ok) return want
        val wide = ok.filter { abs(it.width.toDouble() / it.height - 16.0 / 9) < 0.02 }
        return wide.ifEmpty { ok }.maxByOrNull { it.width.toLong() * it.height }
            ?: throw IllegalStateException("no video size this phone can encode")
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

    private fun startSession(outputs: List<Surface>) {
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
                SessionConfiguration(SessionConfiguration.SESSION_REGULAR, outputs.map { OutputConfiguration(it) }, cbExecutor, callback),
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

    private fun repeat(record: Boolean, extra: Surface? = null, onResult: ((TotalCaptureResult) -> Unit)? = null) {
        val d = device ?: throw IllegalStateException("camera closed")
        val s = session ?: throw IllegalStateException("camera closed")
        val b = d.createCaptureRequest(if (record) CameraDevice.TEMPLATE_RECORD else CameraDevice.TEMPLATE_PREVIEW)
        b.addTarget(sink!!)
        extra?.let { b.addTarget(it) }
        b.set(CaptureRequest.CONTROL_MODE, CaptureRequest.CONTROL_MODE_AUTO)
        afMode(record)?.let { b.set(CaptureRequest.CONTROL_AF_MODE, it) }
        if (record) {
            chars?.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
                ?.filter { it.upper == 30 }
                ?.maxByOrNull { it.lower }
                ?.let { b.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, it) }
        }
        val listener = onResult?.let { f ->
            object : CameraCaptureSession.CaptureCallback() {
                override fun onCaptureCompleted(cs: CameraCaptureSession, r: CaptureRequest, result: TotalCaptureResult) = f(result)
            }
        }
        s.setRepeatingRequest(b.build(), listener, cb)
    }

    /**
     * Runs the unseen picture until the exposure has settled, or [SETTLE_MS]
     * at most: a photo taken the instant a camera opens is black.
     */
    private fun settle() {
        val settled = CountDownLatch(1)
        repeat(record = false) { r ->
            val ae = r.get(CaptureResult.CONTROL_AE_STATE)
            if (ae == null || ae == CaptureResult.CONTROL_AE_STATE_CONVERGED ||
                ae == CaptureResult.CONTROL_AE_STATE_FLASH_REQUIRED || ae == CaptureResult.CONTROL_AE_STATE_LOCKED
            ) {
                settled.countDown()
            }
        }
        settled.await(SETTLE_MS, TimeUnit.MILLISECONDS)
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
        val reader = (if (video != null) snapshot else still) ?: throw IllegalStateException("camera closed")
        val latch = CountDownLatch(1)
        var bytes: ByteArray? = null
        reader.setOnImageAvailableListener({ r ->
            val img = r.acquireNextImage()
            if (img != null) {
                try {
                    val buf = img.planes[0].buffer
                    bytes = ByteArray(buf.remaining()).also { buf.get(it) }
                } finally {
                    img.close()
                    latch.countDown()
                }
            }
        }, cb)
        val b = d.createCaptureRequest(if (video != null) CameraDevice.TEMPLATE_VIDEO_SNAPSHOT else CameraDevice.TEMPLATE_STILL_CAPTURE)
        b.addTarget(reader.surface)
        b.addTarget(sink!!)
        // The video must not lose frames to the photo.
        video?.let { b.addTarget(it.inputSurface) }
        b.set(CaptureRequest.JPEG_ORIENTATION, captureRotation())
        b.set(CaptureRequest.JPEG_QUALITY, 92.toByte())
        afMode(video != null)?.let { b.set(CaptureRequest.CONTROL_AF_MODE, it) }
        s.capture(b.build(), null, cb)
        check(latch.await(10, TimeUnit.SECONDS)) { "the photo didn't arrive" }
        reader.setOnImageAvailableListener(null, null)
        return bytes ?: throw IllegalStateException("the photo was empty")
    }

    /** Seals one JPEG to the vault's key as a staged file of its own. */
    private fun stage(vaultKey: ByteArray, jpeg: ByteArray) {
        val name = ByteArray(12).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) } + ".bin"
        val file = File(stagingDir, name)
        activeFile = file
        try {
            val w = SegmentWriter(file, vaultKey)
            try {
                w.pending.write(
                    ByteBuffer.allocate(13).put(RecordingFormat.REC_PHOTO.toByte())
                        .putLong(System.currentTimeMillis()).putInt(jpeg.size).array(),
                )
                w.flush()
                var off = 0
                while (off < jpeg.size) {
                    val n = minOf(RecordingFormat.PHOTO_PART, jpeg.size - off)
                    w.pending.write(ByteBuffer.allocate(5).put(RecordingFormat.REC_PHOTO_PART.toByte()).putInt(n).array())
                    w.pending.write(jpeg, off, n)
                    w.flush()
                    off += n
                }
                w.finish()
            } catch (e: Throwable) {
                try {
                    w.finish()
                } catch (_: Throwable) {
                }
                RecordingFormat.shred(file)
                throw e
            }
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
