package com.videotrimmer.local

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.DngCreator
import android.hardware.camera2.TotalCaptureResult
import android.hardware.camera2.params.DynamicRangeProfiles
import android.hardware.camera2.params.MeteringRectangle
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.Image
import android.media.ImageReader
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.PowerManager
import android.util.Range
import android.util.Size
import android.view.OrientationEventListener
import android.view.Surface
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.roundToInt

/**
 * The in-vault camera (channel `app.media/camera`). Photos are captured into
 * memory and handed to the vault with all their metadata (time, camera,
 * settings, and where they were taken: [PlaceTracker]); they never touch
 * storage. Videos are encrypted as they're recorded, exactly like hidden
 * audio recordings ([VideoRecorder] writes [RecordingFormat] v2 to the
 * vault's public key), and move into the vault through [Mp4Exporter], which
 * writes their time, place and phone into the MP4. So are raw photos, as
 * they are made ([RawWriter]).
 *
 * How large and how good is [Quality]'s business. Flash and light are off
 * whenever the camera opens: they give away who holds the phone.
 *
 * The preview is a Flutter texture inside the app's own window, which is
 * screenshot-protected while the vault is open.
 */
class VaultCamera(
    private val activity: Activity,
    private val textures: TextureRegistry,
    /** The cover's gallery: where the cover camera's plain videos go. */
    private val gallery: Gallery? = null,
) {
    companion object {
        /** The staged files being written; never offered for import. */
        val inUse = FilesInUse()

        /** After a tap, how long the picture stays focused there. */
        private const val TAP_MS = 5000L

        /** The longest a photo waits for a tap's focus, or the flash's test light. */
        private const val WAIT_MS = 1500L
    }

    /** Tapped, or held: measured there, until another tap or [TAP_MS] later. */
    private class Focus(val area: MeteringRectangle) {
        var held = false
    }

    private val main = Handler(Looper.getMainLooper())
    private val ops = Executors.newSingleThreadExecutor()
    private val cbThread = HandlerThread("camera-cb").apply { start() }
    private val cb = Handler(cbThread.looper)
    private val cbExecutor = Executor { cb.post(it) }
    private val manager = activity.getSystemService(CameraManager::class.java)

    private var producer: TextureRegistry.SurfaceProducer? = null
    private var previewSurface: Surface? = null
    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var chars: CameraCharacteristics? = null
    private var front = false
    private var videoMode = false
    private var quality = Quality()
    private var plans: List<VideoPlan> = emptyList()
    private var jpeg: ImageReader? = null
    private var raw: ImageReader? = null

    /** The preview's width by its height, on the sensor. */
    private var aspect = 4.0 / 3
    private var torch = false

    /** The light's strength, from 0 to 1. */
    private var torchStrength = 1.0

    /** For photos: "off", "auto" or "on". */
    private var flash = "off"
    private var zoom = 1.0
    private var zoomRange = 1.0..1.0

    /** Asked for and not applied yet: only the latest counts, as fingers move faster than a camera. */
    private val zoomWanted = AtomicReference<Double?>()
    private var brightness = 0
    private var focus: Focus? = null
    private var recorder: VideoRecorder? = null

    /** What [stopVideo] would have said of a video that ended by itself. */
    private var finished: Map<String, Any?>? = null

    /** The cover camera's video, straight to the phone's gallery (not the vault). */
    private var plain: android.media.MediaRecorder? = null
    private var plainUri: android.net.Uri? = null
    private var plainSurface: Surface? = null

    /** Whether photos say where they were taken (never from the cover's camera). */
    private var located = true
    private val place = PlaceTracker(activity)

    @Volatile private var deviceOrientation = 0
    private val orientationListener = object : OrientationEventListener(activity) {
        override fun onOrientationChanged(o: Int) {
            if (o != ORIENTATION_UNKNOWN) deviceOrientation = o
        }
    }

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "open" -> op(result) {
                located = call.argument<Boolean>("located") != false
                quality = Quality.from(call)
                open(call.argument<Boolean>("front") == true, call.argument<Boolean>("video") == true, call.argument<String>("lens"))
            }
            "startPlainVideo" -> op(result) { startPlainVideo(call.argument<Boolean>("audio") == true) }
            "stopPlainVideo" -> op(result) { stopPlainVideo() }
            "settle" -> op(result) { settle() }
            "photo" -> op(result) { photo(call.argument<ByteArray>("key")) }
            "startVideo" -> op(result) {
                // Smaller parts: tests, and debug builds only.
                val part = call.argument<Number>("partBytes")?.toLong()?.takeIf { debug } ?: RecordingRoom.PART_BYTES
                startVideo(call.argument<ByteArray>("key")!!, call.argument<Boolean>("audio") == true, part)
            }
            // Debug builds: what the camera says it did with what was asked.
            "applied" -> if (debug) op(result) { applied() } else result.notImplemented()
            "stopVideo" -> op(result) { stopVideo() }
            "videoStatus" -> op(result) { videoStatus() }
            "torch" -> op(result) { setTorch(call.argument<Boolean>("on") == true, call.argument<Double>("strength") ?: 1.0) }
            "flash" -> op(result) { setFlash(call.argument<String>("mode") ?: "off") }
            "zoom" -> {
                if (zoomWanted.getAndSet(call.argument<Double>("ratio") ?: 1.0) == null) ops.execute { applyZoom() }
                result.success(true)
            }
            "focus" -> op(result) {
                val x = call.argument<Double>("x")
                val y = call.argument<Double>("y")
                if (x == null || y == null) resetFocus() else focusAt(x, y, call.argument<Boolean>("hold") == true)
            }
            "brightness" -> op(result) { setBrightness(call.argument<Int>("steps") ?: 0) }
            "close" -> op(result) {
                closeAll()
                true
            }
            else -> result.notImplemented()
        }
    }

    /** Runs [block] on the camera's own thread, one operation at a time. */
    private fun op(result: MethodChannel.Result, block: () -> Any?) {
        ops.execute {
            try {
                val v = block()
                main.post { result.success(v) }
            } catch (e: Throwable) {
                main.post { result.error("camera", e.message ?: e.toString(), null) }
            }
        }
    }

    private fun <T> onMain(block: () -> T): T {
        if (Looper.myLooper() == Looper.getMainLooper()) return block()
        val latch = CountDownLatch(1)
        var value: T? = null
        var err: Throwable? = null
        main.post {
            try {
                value = block()
            } catch (e: Throwable) {
                err = e
            } finally {
                latch.countDown()
            }
        }
        check(latch.await(5, TimeUnit.SECONDS)) { "the app is busy" }
        err?.let { throw it }
        @Suppress("UNCHECKED_CAST")
        return value as T
    }

    // ─── Opening ───────────────────────────────────────────────────

    private fun open(wantFront: Boolean, video: Boolean, lens: String?): Map<String, Any?> {
        if (activity.checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            throw IllegalStateException("camera permission missing")
        }
        stopRecordingIfAny()
        finished = null
        closeCamera()
        val ids = manager.cameraIdList
        val facing = if (wantFront) CameraCharacteristics.LENS_FACING_FRONT else CameraCharacteristics.LENS_FACING_BACK
        fun faces(id: String) = manager.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING)
        val id = ids.firstOrNull { it == lens && faces(it) == facing }
            ?: ids.firstOrNull { faces(it) == facing }
            ?: ids.firstOrNull() ?: throw IllegalStateException("no camera")
        val c = manager.getCameraCharacteristics(id)
        chars = c
        front = c.get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_FRONT
        videoMode = video
        val map = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            ?: throw IllegalStateException("camera has no stream configuration")
        val previews = map.getOutputSizes(SurfaceTexture::class.java).map { it.width to it.height }
        val offer = PhoneOffer.camera(c)
        val jpegs = PhoneOffer.jpegs(c)
        val rawSize = PhoneOffer.raw(c)
        plans = quality.video.plans(offer, PhoneOffer.encoders, quality.tenBit)

        device = openDevice(id)
        val preview: Pair<Int, Int>
        if (video) {
            val plan = plans.firstOrNull() ?: throw IllegalStateException("no video size this phone can encode")
            preview = Sizes.pick(previews, plan.width.toDouble() / plan.height, 1920 * 1080)
            startSession(listOf(previewOn(preview)))
        } else {
            preview = openStills(previews, map.getOutputSizes(ImageFormat.JPEG).map { it.width to it.height }, jpegs, rawSize)
        }
        aspect = preview.first.toDouble() / preview.second
        repeatPreview()
        onMain { orientationListener.enable() }
        if (located) place.start(cbThread.looper)
        val p = producer!!
        val facings = ids.mapNotNull { faces(it) }.toSet()
        return mapOf(
            "textureId" to p.id(),
            "width" to preview.first,
            "height" to preview.second,
            "sensorOrientation" to (c.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90),
            "handlesRotation" to onMain { p.handlesCropAndRotation() },
            "front" to front,
            "canSwitch" to (CameraCharacteristics.LENS_FACING_FRONT in facings && CameraCharacteristics.LENS_FACING_BACK in facings),
            "hasFlash" to hasFlash(),
            "video" to video,
            "photo" to jpeg?.let { listOf(it.width, it.height) },
            "rawOn" to (raw != null),
        ) + offers(id, c, offer, jpegs, rawSize)
    }

    /** Makes the texture's surface that large. */
    private fun previewOn(size: Pair<Int, Int>): Surface {
        val p = onMain { producer ?: textures.createSurfaceProducer().also { producer = it } }
        return onMain {
            p.setSize(size.first, size.second)
            p.surface
        }.also { previewSurface = it }
    }

    /**
     * The session for photos, and the preview's size. A camera may refuse
     * the largest photo, or a raw one beside it; then without raw, then a
     * smaller one: there is a photo in any case.
     */
    private fun openStills(
        previews: List<Pair<Int, Int>>,
        usual: List<Pair<Int, Int>>,
        jpegs: List<Pair<Int, Int>>,
        rawSize: Pair<Int, Int>?,
    ): Pair<Int, Int> {
        val large = quality.photo.pick(jpegs)
        val less = quality.photo.pick(usual)
        val r = rawSize?.takeIf { quality.raw }
        val tries = listOf(large to r, less to r, large to null, less to null, PhotoLevel.STANDARD.pick(usual) to null).distinct()
        var failed: Throwable? = null
        for ((still, rawToo) in tries) {
            val preview = Sizes.pick(previews, still.first.toDouble() / still.second, 1440 * 1080)
            try {
                jpeg = ImageReader.newInstance(still.first, still.second, ImageFormat.JPEG, 2)
                raw = rawToo?.let { ImageReader.newInstance(it.first, it.second, ImageFormat.RAW_SENSOR, 2) }
                startSession(listOfNotNull(previewOn(preview), jpeg?.surface, raw?.surface))
                return preview
            } catch (e: Exception) {
                failed = e
                closeReaders()
            }
        }
        throw failed!!
    }

    private fun closeReaders() {
        jpeg?.close()
        jpeg = null
        raw?.close()
        raw = null
    }

    private fun hasFlash() = chars?.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true

    /** What the screen can offer with this camera; what isn't there isn't shown. */
    private fun offers(
        id: String,
        c: CameraCharacteristics,
        offer: CameraOffer,
        jpegs: List<Pair<Int, Int>>,
        rawSize: Pair<Int, Int>?,
    ): Map<String, Any?> {
        val main = PhoneOffer.lens(c)
        val range = if (zoomsByRatio()) c.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)!! else
            Range(1f, c.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1f)
        val min = range.lower.toDouble()
        val max = range.upper.toDouble()
        val stops = if (main == null) listOf(1.0) else Zoom.stops(main, PhoneOffer.lensesBehind(manager, c), min, max)
        zoomRange = min..Zoom.furthest(stops, max)
        // Lenses this phone doesn't change by itself: cameras of their own.
        val others = if (main == null) emptyList() else manager.cameraIdList.filter { it != id }.mapNotNull {
            val o = manager.getCameraCharacteristics(it)
            val l = PhoneOffer.lens(o)
            if (l == null || o.get(CameraCharacteristics.LENS_FACING) != c.get(CameraCharacteristics.LENS_FACING) ||
                !PhoneOffer.takesPictures(o)
            ) null else it to Zoom.stops(main, listOf(l), 0.0, 1000.0).firstOrNull { z -> z != 1.0 }
        }.filter { it.second != null }
        val bias = c.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE)
        val dir = RecorderService.stagingDir(activity)
        return mapOf(
            "lens" to id,
            "lenses" to others.map { mapOf("id" to it.first, "zoom" to it.second) },
            "zoomMin" to zoomRange.start,
            "zoomMax" to zoomRange.endInclusive,
            "zoomStops" to stops,
            "lightLevels" to lightLevels(),
            "canFocus" to (regions(CameraCharacteristics.CONTROL_MAX_REGIONS_AF) > 0 || regions(CameraCharacteristics.CONTROL_MAX_REGIONS_AE) > 0),
            "brightnessMin" to (bias?.lower ?: 0),
            "brightnessMax" to (bias?.upper ?: 0),
            "brightnessStep" to (c.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_STEP)?.toDouble() ?: 0.0),
            "tenBit" to VideoLevel.entries.any { l -> l.plans(offer, PhoneOffer.encoders, tenBit = true).firstOrNull()?.tenBit == true },
            "lessProcessed" to Look.canLeaveAlone(c),
            "raw" to rawSize?.toList(),
            "photoLevels" to PhotoLevel.entries.associate { it.id to it.pick(jpegs).toList() },
            "videoLevels" to VideoLevel.entries.mapNotNull { l ->
                val v = l.plans(offer, PhoneOffer.encoders, quality.tenBit).firstOrNull() ?: return@mapNotNull null
                val sound = l.sounds(false).first()
                l.id to mapOf(
                    "width" to v.width, "height" to v.height, "fps" to v.fps, "hevc" to v.hevc, "tenBit" to v.tenBit,
                    "bitRate" to v.bitRate, "stereo" to (sound.channels == 2), "rate" to (v.bitRate + sound.bitRate) / 8L,
                    "secondsLeft" to RecordingRoom.secondsLeft(dir.usableSpace, 0, 0, (v.bitRate + sound.bitRate) / 8L),
                )
            }.toMap(),
        )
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
                } else {
                    ops.execute { lost(d) }
                }
            }

            override fun onError(d: CameraDevice, error: Int) {
                d.close()
                if (dev == null) {
                    err = "the camera failed to open ($error)"
                    latch.countDown()
                } else {
                    ops.execute { lost(d) }
                }
            }
        }, cb)
        check(latch.await(10, TimeUnit.SECONDS)) { "the camera didn't open" }
        return dev ?: throw IllegalStateException(err ?: "the camera didn't open")
    }

    /**
     * Android took the camera away (another app, too hot, a fault). What was
     * being recorded is finished and kept; [stopVideo] tells of it.
     */
    private fun lost(d: CameraDevice) {
        if (device !== d) return // closed, or opened anew, since
        device = null
        session = null
        if (plain != null) stopPlainVideo()
        val rec = recorder ?: return
        recorder = null
        finished = result(rec, rec.stop() ?: "the camera was taken away")
    }

    /** [tenBit]: the one of [outputs] that gets 10 bits a colour. */
    private fun startSession(outputs: List<Surface>, tenBit: Surface? = null) {
        val d = device ?: throw IllegalStateException("camera closed")
        session?.close()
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

    private fun regions(key: CameraCharacteristics.Key<Int>): Int = chars?.get(key) ?: 0

    private fun fpsRange(fps: Int): Range<Int>? =
        chars?.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
            ?.filter { it.upper == fps }
            ?.maxByOrNull { it.lower }

    /** A running picture, onto the screen and into the video if one is recording. */
    private fun running(d: CameraDevice): CaptureRequest.Builder {
        val into = recorder?.inputSurface ?: plainSurface
        val b = d.createCaptureRequest(if (into != null) CameraDevice.TEMPLATE_RECORD else CameraDevice.TEMPLATE_PREVIEW)
        previewSurface?.let { b.addTarget(it) }
        into?.let { b.addTarget(it) }
        controls(b)
        if (videoMode) fpsRange(recorder?.plan?.fps ?: 30)?.let { b.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, it) }
        return b
    }

    /** What the user has set, for every picture taken. */
    private fun controls(b: CaptureRequest.Builder) {
        val c = chars ?: return
        b.set(CaptureRequest.CONTROL_MODE, CaptureRequest.CONTROL_MODE_AUTO)
        val f = focus
        if (f == null) {
            afMode(videoMode)?.let { b.set(CaptureRequest.CONTROL_AF_MODE, it) }
        } else {
            if (regions(CameraCharacteristics.CONTROL_MAX_REGIONS_AF) > 0) {
                b.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_AUTO)
                b.set(CaptureRequest.CONTROL_AF_REGIONS, arrayOf(f.area))
            }
            if (regions(CameraCharacteristics.CONTROL_MAX_REGIONS_AE) > 0) b.set(CaptureRequest.CONTROL_AE_REGIONS, arrayOf(f.area))
            if (f.held && c.get(CameraCharacteristics.CONTROL_AE_LOCK_AVAILABLE) == true) b.set(CaptureRequest.CONTROL_AE_LOCK, true)
        }
        if (zoom != 1.0) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && zoomsByRatio()) {
                b.set(CaptureRequest.CONTROL_ZOOM_RATIO, zoom.toFloat())
            } else {
                b.set(CaptureRequest.SCALER_CROP_REGION, shown().let { Rect(it.left, it.top, it.right, it.bottom) })
            }
        }
        if (brightness != 0) b.set(CaptureRequest.CONTROL_AE_EXPOSURE_COMPENSATION, brightness)
        if (torch) {
            b.set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_TORCH)
            if (Build.VERSION.SDK_INT >= 35 && lightLevels() > 1) {
                b.set(CaptureRequest.FLASH_STRENGTH_LEVEL, (torchStrength * lightLevels()).roundToInt().coerceIn(1, lightLevels()))
            }
        } else if (!videoMode) {
            val ae = when (flash) {
                "on" -> CaptureRequest.CONTROL_AE_MODE_ON_ALWAYS_FLASH
                "auto" -> CaptureRequest.CONTROL_AE_MODE_ON_AUTO_FLASH
                else -> CaptureRequest.CONTROL_AE_MODE_ON
            }
            b.set(CaptureRequest.CONTROL_AE_MODE, ae)
        }
        if (quality.lessProcessed) Look.leaveAlone(b, c)
    }

    private fun repeatPreview(onResult: ((CaptureResult) -> Unit)? = null) {
        val d = device ?: return
        val s = session ?: return
        s.setRepeatingRequest(running(d).build(), onResult?.let(::listener), cb)
    }

    private fun listener(f: (CaptureResult) -> Unit) = object : CameraCaptureSession.CaptureCallback() {
        override fun onCaptureCompleted(cs: CameraCaptureSession, r: CaptureRequest, result: TotalCaptureResult) = f(result)
    }

    /**
     * Runs the preview until [ready], or [longestMs] at most; whether it
     * was. Then the preview goes on without the listener.
     */
    private fun previewUntil(longestMs: Long, first: (() -> Unit)? = null, ready: (CaptureResult) -> Boolean): Boolean {
        val latch = CountDownLatch(1)
        repeatPreview { if (ready(it)) latch.countDown() }
        first?.invoke()
        val inTime = latch.await(longestMs, TimeUnit.MILLISECONDS)
        try {
            repeatPreview()
        } catch (_: Exception) {
        }
        return inTime
    }

    /** One picture of the running ones, with [what] set: a trigger. Its number. */
    private fun once(what: (CaptureRequest.Builder) -> Unit, done: (Long) -> Unit = {}) {
        val b = running(device ?: return)
        what(b)
        session?.capture(b.build(), object : CameraCaptureSession.CaptureCallback() {
            override fun onCaptureCompleted(cs: CameraCaptureSession, r: CaptureRequest, result: TotalCaptureResult) = done(result.frameNumber)
        }, cb)
    }

    /**
     * Runs the preview until the exposure has settled, or
     * [Exposure.SETTLE_MS] at most; whether it did. For a photo asked for
     * while the camera was still opening.
     */
    private fun settle(): Boolean {
        check(device != null && session != null) { "camera closed" }
        return previewUntil(Exposure.SETTLE_MS) { Exposure.settled(it.get(CaptureResult.CONTROL_AE_STATE)) }
    }

    private val debug = activity.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0

    /** From the camera's own account of a picture taken now, not from what was asked. */
    private fun applied(): Map<String, Any?> {
        var r: CaptureResult? = null
        var seen = 0
        previewUntil(3000) { // the first ones may have been under way before
            r = it
            ++seen > 8
        }
        val c = r ?: throw IllegalStateException("no picture came")
        return mapOf(
            "zoom" to (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) c.get(CaptureResult.CONTROL_ZOOM_RATIO)?.toDouble() else null),
            "crop" to c.get(CaptureResult.SCALER_CROP_REGION)?.let { listOf(it.left, it.top, it.right, it.bottom) },
            "brightness" to c.get(CaptureResult.CONTROL_AE_EXPOSURE_COMPENSATION),
            "flashMode" to c.get(CaptureResult.FLASH_MODE),
            "aeMode" to c.get(CaptureResult.CONTROL_AE_MODE),
            "aeLock" to c.get(CaptureResult.CONTROL_AE_LOCK),
            "aeRegions" to c.get(CaptureResult.CONTROL_AE_REGIONS)?.map { listOf(it.rect.left, it.rect.top, it.rect.right, it.rect.bottom) },
            "afMode" to c.get(CaptureResult.CONTROL_AF_MODE),
            "afState" to c.get(CaptureResult.CONTROL_AF_STATE),
            "noiseReduction" to c.get(CaptureResult.NOISE_REDUCTION_MODE),
            "edge" to c.get(CaptureResult.EDGE_MODE),
            "fps" to c.get(CaptureResult.CONTROL_AE_TARGET_FPS_RANGE)?.let { listOf(it.lower, it.upper) },
        )
    }

    // ─── Controls ──────────────────────────────────────────────────

    /** How many strengths the light has; 1: on and off, 0: there is none. */
    private fun lightLevels(): Int = when {
        !hasFlash() -> 0
        Build.VERSION.SDK_INT >= 35 -> chars?.get(CameraCharacteristics.FLASH_TORCH_STRENGTH_MAX_LEVEL) ?: 1
        else -> 1
    }

    private fun setTorch(on: Boolean, strength: Double): Boolean {
        torch = on && hasFlash()
        torchStrength = strength.coerceIn(0.0, 1.0)
        repeatPreview()
        return torch
    }

    /** Returns the mode that is set: "off" where there is no flash. */
    private fun setFlash(mode: String): String {
        val want = when (mode) {
            "on" -> CaptureRequest.CONTROL_AE_MODE_ON_ALWAYS_FLASH
            "auto" -> CaptureRequest.CONTROL_AE_MODE_ON_AUTO_FLASH
            else -> null
        }
        val has = hasFlash() && chars?.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_MODES)?.contains(want ?: -1) == true
        flash = if (has) mode else "off"
        repeatPreview()
        return flash
    }

    private fun zoomsByRatio() =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && chars?.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE) != null

    private fun applyZoom() {
        val z = zoomWanted.getAndSet(null) ?: return
        zoom = z.coerceIn(zoomRange.start, zoomRange.endInclusive)
        try {
            repeatPreview()
        } catch (_: Exception) { // the camera was just closed
        }
    }

    /** The part of the sensor that is seen, in the terms focus areas are given in. */
    private fun shown(): Area {
        val a = chars?.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE) ?: Rect(0, 0, 1, 1)
        // With a zoom ratio, the areas count in what is left after zooming.
        if (zoom == 1.0 || zoomsByRatio()) return Area(0, 0, a.width(), a.height())
        val w = (a.width() / zoom).roundToInt()
        val h = (a.height() / zoom).roundToInt()
        val left = (a.width() - w) / 2
        val top = (a.height() - h) / 2
        return Area(left, top, left + w, top + h)
    }

    /**
     * Focuses, and measures the light, where the picture was tapped ([x],
     * [y] from its top left, 0..1). Held, it stays so until the next tap;
     * else for [TAP_MS]. Whether the camera found focus.
     */
    private fun focusAt(x: Double, y: Double, hold: Boolean): Boolean {
        val af = regions(CameraCharacteristics.CONTROL_MAX_REGIONS_AF) > 0
        if (!af && regions(CameraCharacteristics.CONTROL_MAX_REGIONS_AE) == 0) return false
        val sensor = chars?.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
        val a = FocusArea.of(x, y, shown(), aspect, sensor, front)
        val f = Focus(MeteringRectangle(a.left, a.top, a.width, a.height, MeteringRectangle.METERING_WEIGHT_MAX - 1))
        focus = f
        if (af) once({ it.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_CANCEL) })
        var from = if (af) Long.MAX_VALUE else 0L
        var found = false
        previewUntil(WAIT_MS, first = {
            if (af) once({ it.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_START) }) { from = it }
        }) { r ->
            val state = r.get(CaptureResult.CONTROL_AF_STATE)
            val done = !af || state == CaptureResult.CONTROL_AF_STATE_FOCUSED_LOCKED || state == CaptureResult.CONTROL_AF_STATE_NOT_FOCUSED_LOCKED
            if (done) found = !af || state == CaptureResult.CONTROL_AF_STATE_FOCUSED_LOCKED
            r.frameNumber > from && done && Exposure.settled(r.get(CaptureResult.CONTROL_AE_STATE))
        }
        if (hold) {
            f.held = true
            repeatPreview()
        } else {
            cb.postDelayed({ ops.execute { if (focus === f) resetFocus() } }, TAP_MS)
        }
        return found
    }

    /** Back to following the scene. */
    private fun resetFocus(): Boolean {
        if (focus == null) return false
        if (regions(CameraCharacteristics.CONTROL_MAX_REGIONS_AF) > 0) {
            once({ it.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_CANCEL) })
        }
        focus = null
        repeatPreview()
        return false
    }

    /** In the camera's own steps; returns what is set. */
    private fun setBrightness(steps: Int): Int {
        val range = chars?.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE)
        brightness = if (range == null) 0 else range.clamp(steps)
        repeatPreview()
        return brightness
    }

    /** The flash's test light, from which the camera works out the real one. */
    private fun measureFlash() {
        var from = Long.MAX_VALUE
        previewUntil(WAIT_MS, first = {
            once({ it.set(CaptureRequest.CONTROL_AE_PRECAPTURE_TRIGGER, CaptureRequest.CONTROL_AE_PRECAPTURE_TRIGGER_START) }) { from = it }
        }) { r -> r.frameNumber > from && Exposure.settled(r.get(CaptureResult.CONTROL_AE_STATE)) }
    }

    /** How far to turn a capture so it's upright for the phone as it's held. */
    private fun captureRotation(): Int {
        val sensor = chars?.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
        var device = (deviceOrientation + 45) / 90 * 90 % 360
        if (front) device = -device
        return (sensor + device + 360) % 360
    }

    // ─── Photos ────────────────────────────────────────────────────

    /** [key]: the vault's public key, for a raw photo beside the JPEG if [quality] wants one. */
    private fun photo(key: ByteArray?): Map<String, Any?> {
        val r = jpeg ?: throw IllegalStateException("not in photo mode")
        val d = device ?: throw IllegalStateException("camera closed")
        val s = session ?: throw IllegalStateException("camera closed")
        if (flash != "off" && !torch && focus?.held != true) measureFlash()
        val rawReader = raw?.takeIf { key != null }
        val latch = CountDownLatch(if (rawReader == null) 1 else 3)
        var bytes: ByteArray? = null
        var rawImage: Image? = null
        var taken: TotalCaptureResult? = null
        r.setOnImageAvailableListener({ reader ->
            val img = reader.acquireNextImage()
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
        rawReader?.setOnImageAvailableListener({ reader ->
            rawImage = reader.acquireNextImage()
            latch.countDown()
        }, cb)
        val b = d.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE)
        b.addTarget(r.surface)
        rawReader?.let { b.addTarget(it.surface) }
        previewSurface?.let { b.addTarget(it) }
        controls(b)
        val rotation = captureRotation()
        b.set(CaptureRequest.JPEG_ORIENTATION, rotation)
        b.set(CaptureRequest.JPEG_QUALITY, quality.photo.quality.toByte())
        // Where it was taken goes into the EXIF with the camera's own tags.
        val where = if (located) place.now() else null
        where?.let { b.set(CaptureRequest.JPEG_GPS_LOCATION, it) }
        val at = System.currentTimeMillis()
        s.capture(b.build(), object : CameraCaptureSession.CaptureCallback() {
            override fun onCaptureCompleted(cs: CameraCaptureSession, q: CaptureRequest, result: TotalCaptureResult) {
                taken = result
                if (rawReader != null) latch.countDown()
            }
        }, cb)
        val inTime = latch.await(10, TimeUnit.SECONDS)
        r.setOnImageAvailableListener(null, null)
        rawReader?.setOnImageAvailableListener(null, null)
        var rawId: String? = null
        var rawError: String? = null
        if (rawReader != null) {
            try {
                rawId = stageRaw(key!!, rawImage, taken, rotation, where, at)
            } catch (e: Exception) {
                rawError = e.message ?: e.toString() // the JPEG is there all the same
            } finally {
                rawImage?.close()
            }
        }
        val data = bytes ?: throw IllegalStateException(if (inTime) "the photo was empty" else "the photo didn't arrive")
        return mapOf(
            "data" to data, "width" to r.width, "height" to r.height, "located" to (where != null),
            "raw" to rawId, "rawError" to rawError,
        )
    }

    /** Writes the sensor's own picture as a DNG, encrypted as it is made. Its staged file's name. */
    private fun stageRaw(
        key: ByteArray,
        image: Image?,
        taken: TotalCaptureResult?,
        rotation: Int,
        where: android.location.Location?,
        atMs: Long,
    ): String {
        checkNotNull(image) { "the raw photo didn't arrive" }
        checkNotNull(taken) { "the raw photo came without its settings" }
        val dir = RecorderService.stagingDir(activity)
        check(dir.usableSpace > 2L * image.width * image.height * 2 + RecordingRoom.SPARE_BYTES) { "storage almost full" }
        val file = RecordingFormat.newFile(dir)
        val writing = inUse.writer()
        writing(listOf(file))
        try {
            val out = RawWriter(file, key, atMs)
            try {
                DngCreator(chars!!, taken).use { dng ->
                    dng.setOrientation(
                        when (rotation) { // as EXIF counts them
                            90 -> 6
                            180 -> 3
                            270 -> 8
                            else -> 1
                        },
                    )
                    where?.let { dng.setLocation(it) }
                    dng.writeImage(out, image)
                }
                out.finish()
            } catch (e: Throwable) {
                out.abandon()
                RecordingFormat.shred(file)
                throw e
            }
        } finally {
            writing(emptyList())
        }
        return file.name
    }

    // ─── Video ─────────────────────────────────────────────────────

    private fun startVideo(key: ByteArray, audio: Boolean, partBytes: Long): Map<String, Any?> {
        check(videoMode) { "not in video mode" }
        check(recorder == null) { "already recording" }
        finished = null
        val surface = previewSurface ?: throw IllegalStateException("camera closed")
        val bootClock = chars?.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE) ==
            CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME
        // Never take the microphone from a hidden recording in progress.
        // (The recorder runs in a process of its own: ask it.)
        val hiddenRecording = try {
            RecorderState.query(activity).getBoolean("recording")
        } catch (_: Exception) {
            false
        }
        val mic = audio && !hiddenRecording &&
            activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        val sounds = if (mic) quality.video.sounds(PhoneOffer.unprocessedSound(activity)) else emptyList()
        var failed: Throwable? = null
        // A camera can refuse what it lists: then the next lower one.
        for (plan in plans) {
            val rec = VideoRecorder(
                RecorderService.stagingDir(activity), key, plan, sounds, captureRotation(), bootClock, place.now(),
                onWriting = inUse.writer(),
                partBytes = partBytes,
            )
            try {
                rec.prepare()
                startSession(listOf(surface, rec.inputSurface), tenBit = rec.inputSurface.takeIf { plan.tenBit })
                recorder = rec
                repeatPreview()
                rec.start()
                return mapOf(
                    "id" to rec.files.first().name, "audio" to rec.hasAudio, "stereo" to (rec.sound?.channels == 2),
                    "width" to plan.width, "height" to plan.height, "fps" to plan.fps, "hevc" to plan.hevc, "tenBit" to plan.tenBit,
                )
            } catch (e: Throwable) {
                recorder = null
                rec.abort()
                failed = e
                if (device == null) break // taken away meanwhile
            }
        }
        try {
            startSession(listOf(surface))
            repeatPreview()
        } catch (_: Throwable) {
        }
        throw failed ?: IllegalStateException("no video size this phone can encode")
    }

    /** What is said of [rec] once it has ended. */
    private fun result(rec: VideoRecorder, error: String?): Map<String, Any?> = mapOf(
        "id" to rec.files.first().name,
        "ids" to rec.files.map { it.name },
        "durationMs" to rec.durationMs,
        "stalledMs" to rec.stalledMs,
        "error" to error,
    )

    private fun videoStatus(): Map<String, Any?> {
        val rec = recorder
        val ended = finished?.get("error") ?: rec?.ended
        val hot = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
            activity.getSystemService(PowerManager::class.java).currentThermalStatus >= PowerManager.THERMAL_STATUS_SEVERE
        return mapOf(
            "recording" to (rec != null && ended == null),
            "durationMs" to (rec?.durationMs ?: finished?.get("durationMs") ?: 0L),
            "secondsLeft" to (rec?.secondsLeft() ?: 0L),
            "bytes" to (rec?.bytes ?: 0L),
            "rate" to (rec?.rate ?: 0L),
            "part" to (rec?.part ?: 0),
            "stalledMs" to (rec?.stalledMs ?: 0L),
            "ended" to ended,
            "hot" to hot,
        )
    }

    private fun stopVideo(): Map<String, Any?>? {
        finished?.let {
            finished = null
            return it
        }
        val rec = recorder ?: return null
        recorder = null
        try {
            session?.stopRepeating()
            session?.abortCaptures()
        } catch (_: Exception) {
        }
        session?.close()
        session = null
        val error = rec.stop()
        try {
            previewSurface?.let { startSession(listOf(it)) }
            repeatPreview()
        } catch (_: Exception) {
            // The camera went away meanwhile; the video is saved regardless.
        }
        return result(rec, error)
    }

    // ─── The cover camera's video ──────────────────────────────────

    @Suppress("DEPRECATION")
    private fun startPlainVideo(audio: Boolean): Map<String, Any> {
        check(videoMode) { "not in video mode" }
        check(recorder == null && plain == null) { "already recording" }
        val g = gallery ?: throw IllegalStateException("no gallery")
        val surface = previewSurface ?: throw IllegalStateException("camera closed")
        val mic = audio && activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        val (uri, _) = g.newCameraItem(video = true)
        val pfd = activity.contentResolver.openFileDescriptor(uri, "rw") ?: throw IllegalStateException("can't save")
        val plan = VideoLevel.STANDARD.plans(PhoneOffer.camera(chars!!), PhoneOffer.encoders).first()
        val r = if (Build.VERSION.SDK_INT >= 31) android.media.MediaRecorder(activity) else android.media.MediaRecorder()
        try {
            if (mic) r.setAudioSource(android.media.MediaRecorder.AudioSource.CAMCORDER)
            r.setVideoSource(android.media.MediaRecorder.VideoSource.SURFACE)
            r.setOutputFormat(android.media.MediaRecorder.OutputFormat.MPEG_4)
            r.setOutputFile(pfd.fileDescriptor)
            r.setVideoEncoder(android.media.MediaRecorder.VideoEncoder.H264)
            r.setVideoSize(plan.width, plan.height)
            r.setVideoFrameRate(plan.fps)
            r.setVideoEncodingBitRate(plan.bitRate)
            if (mic) {
                r.setAudioEncoder(android.media.MediaRecorder.AudioEncoder.AAC)
                r.setAudioSamplingRate(44100)
                r.setAudioEncodingBitRate(96000)
            }
            r.setOrientationHint(captureRotation())
            r.prepare()
            val input = r.surface
            startSession(listOf(surface, input))
            plainSurface = input
            repeatPreview()
            r.start()
            plain = r
            plainUri = uri
        } catch (e: Throwable) {
            plainSurface = null
            r.release()
            activity.contentResolver.delete(uri, null, null)
            try {
                startSession(listOf(surface))
                repeatPreview()
            } catch (_: Throwable) {
            }
            throw e
        } finally {
            pfd.close()
        }
        return mapOf("audio" to mic)
    }

    private fun stopPlainVideo(): Boolean {
        val r = plain ?: return false
        val uri = plainUri
        plain = null
        plainUri = null
        plainSurface = null
        try {
            session?.stopRepeating()
            session?.abortCaptures()
        } catch (_: Exception) {
        }
        session?.close()
        session = null
        var ok = true
        try {
            r.stop()
        } catch (_: Exception) {
            ok = false // too short to hold a frame
        }
        r.release()
        if (uri != null) {
            if (ok) gallery?.publish(uri) else activity.contentResolver.delete(uri, null, null)
        }
        try {
            previewSurface?.let { startSession(listOf(it)) }
            repeatPreview()
        } catch (_: Exception) {
        }
        return ok
    }

    private fun stopRecordingIfAny() {
        if (plain != null) stopPlainVideo()
        val rec = recorder ?: return
        recorder = null
        try {
            session?.stopRepeating()
        } catch (_: Exception) {
        }
        session?.close()
        session = null
        rec.stop()
    }

    // ─── Closing ───────────────────────────────────────────────────

    private fun closeCamera() {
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
        closeReaders()
        torch = false
        torchStrength = 1.0
        flash = "off"
        zoom = 1.0
        brightness = 0
        focus = null
        place.stop()
    }

    /** Stops any video (it's kept, encrypted), closes the camera and the texture. */
    fun closeAll() {
        stopRecordingIfAny()
        closeCamera()
        previewSurface = null
        onMain {
            orientationListener.disable()
            producer?.release()
            producer = null
        }
    }

    /** From MainActivity.onDestroy: off the main thread, don't wait for it. */
    fun shutdown() {
        ops.execute {
            try {
                closeAll()
            } catch (_: Throwable) {
            }
        }
    }
}
