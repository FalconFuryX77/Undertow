package com.videotrimmer.local

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.ActivityManager
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.SurfaceTexture
import android.hardware.HardwareBuffer
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraAccessException
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureFailure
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
import java.util.concurrent.atomic.AtomicInteger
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
 * The vault's screen opens it for both at once: photos until a video
 * begins, and during the video as large as the camera can beside it
 * ([Snapshots]). The cover's opens it for one or the other.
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

        /** The longest a photo waits for the flash's test light, and a hold for focus. */
        private const val WAIT_MS = 1500L

        /** The longest a photo may take during a video, and the longest the video's end waits for it. */
        private const val SHOT_MS = 5000L
        private const val LAST_SHOT_MS = 1500L

        /** The longest a camera may take to its first picture. */
        private const val FIRST_MS = 5000L
    }

    /** Tapped, or held: measured there, until another tap or [TAP_MS] later. */
    private class Focus(val area: MeteringRectangle) {
        var held = false
    }

    /** One of a session's streams: to [surface], and the same pictures to [also]. */
    private class Stream(val surface: Surface, val tenBit: Boolean = false, val also: Surface? = null)

    /**
     * A photo asked for while a video runs. Nothing waits for it but the
     * video's end, and that not long. Whatever becomes of it, the video
     * goes on. It ends once: with its bytes, or with why there are none.
     */
    private inner class Shot(val from: PhotoReader<ByteArray>, val located: Boolean, val result: MethodChannel.Result) {
        val over = CountDownLatch(1)
        val number = from.match.ask { end(it) }

        /** [mayStillCome]: a picture that is given up here, and must not be taken for the next photo's. */
        fun end(bytes: ByteArray?, why: String? = null, mayStillCome: Boolean = true) {
            if (!shot.compareAndSet(this, null)) return
            if (bytes == null) from.match.giveUp(number, mayStillCome)
            over.countDown()
            main.post {
                if (bytes == null) {
                    result.error("camera", why, null)
                } else {
                    result.success(mapOf("data" to bytes, "width" to from.width, "height" to from.height, "located" to located))
                }
            }
        }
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

    /** Open for videos only (the cover's camera). */
    private var videoOnly = false

    /** Open for photos and videos (the vault's). */
    private var both = false
    private var quality = Quality()
    private var plans: List<VideoPlan> = emptyList()
    private var offer = CameraOffer(emptyList(), emptySet())
    private var jpeg: PhotoReader<ByteArray>? = null
    private var raw: PhotoReader<Image>? = null

    /** What photos may be during a video of each plan, once asked. */
    private val snapshots = HashMap<VideoPlan, Snapshot?>()

    /** Where the photos of the video now recording arrive. */
    private var snap: PhotoReader<ByteArray>? = null
    private val shot = AtomicReference<Shot?>()

    /** The preview's size now, and when no video is recording. */
    private var previewSize = 0 to 0
    private var idleSize = 0 to 0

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

    /** Photos and videos asked for and not begun: they don't wait for focus. */
    private val asked = AtomicInteger()
    private val waiting = AtomicReference<CountDownLatch?>()
    private var brightness = 0
    private var focus: Focus? = null
    private var recorder: VideoRecorder? = null

    /** Asked for each video anew ([VideoRecorder.goesOn]). */
    private var goesOn = false

    /**
     * The seconds before a video: wanted, and what keeps them (in memory,
     * [EarlySeconds]) with the plan and photos of the video it would become.
     */
    private var wantsEarly = false
    private var early: VideoRecorder? = null
    private var earlySeconds: EarlySeconds? = null
    private var earlyPhotos: Snapshot? = null

    /** Why they are off although they are wanted; null: they aren't. */
    private var earlyOff: String? = null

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
                both = call.argument<Boolean>("both") == true
                open(call.argument<Boolean>("front") == true, call.argument<Boolean>("video") == true, call.argument<String>("lens"))
            }
            "firstPicture" -> op(result) { firstPicture() }
            "locate" -> op(result) {
                if (located && device != null) place.start(cbThread.looper)
                place.allowed
            }
            "early" -> op(result) {
                wantsEarly = call.argument<Boolean>("on") == true && both
                earlyOff = null
                if (recorder == null && device != null) {
                    if (wantsEarly != (early != null)) rest()
                }
                earlyStatus()
            }
            "earlyStatus" -> op(result) {
                checkEarly()
                earlyStatus()
            }
            "videoPhoto" -> op(result) { videoPhoto(VideoLevel.of(call.argument<String>("level"))) }
            "startPlainVideo" -> op(result) { startPlainVideo(call.argument<Boolean>("audio") == true) }
            "stopPlainVideo" -> op(result) { stopPlainVideo() }
            "settle" -> op(result) { settle() }
            "photo" -> shoot {
                try {
                    if (recorder == null && !(early != null && snap != null && flash == "off" && raw == null)) {
                        // The seconds before are given up for a photo that
                        // can't be taken beside them, and begin anew after it.
                        if (early != null) {
                            endEarly()
                            idle()
                        }
                        val p = photo(call.argument<ByteArray>("key"))
                        main.post { result.success(p) }
                        if (wantsEarly && earlyOff == null) rest()
                    } else {
                        photoDuringVideo(result, if (debug) call.argument<String>("spoil") else null)
                    }
                } catch (e: Throwable) {
                    main.post { result.error("camera", e.message ?: e.toString(), null) }
                }
            }
            "startVideo" -> op(result, ::shoot) {
                // Smaller parts: tests, and debug builds only.
                val part = call.argument<Number>("partBytes")?.toLong()?.takeIf { debug } ?: RecordingRoom.PART_BYTES
                goesOn = call.argument<Boolean>("goOnWhenFull") == true
                startVideo(call.argument<ByteArray>("key")!!, call.argument<Boolean>("audio") == true, part)
            }
            // Debug builds: what the camera says it did with what was asked.
            "applied" -> if (debug) op(result) { applied() } else result.notImplemented()
            // Nothing is left that may give way to the video now running.
            "goOnNoMore" -> op(result) {
                goesOn = false
                recorder?.goesOn = false
                true
            }
            // Device tests, debug builds only: see PhoneStorage.
            "pretendStorage" -> if (debug) op(result) {
                PhoneStorage.pretend(call.argument<Number>("free")?.toLong(), call.argument<Number>("leastPart")?.toLong())
                true
            } else result.notImplemented()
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

    /** On the camera's own thread, as all that is done with it. What is being focused doesn't hold it up. */
    private fun shoot(block: () -> Unit) {
        asked.incrementAndGet()
        waiting.get()?.countDown()
        ops.execute {
            asked.decrementAndGet()
            block()
        }
    }

    /** Runs [block] on the camera's own thread, one operation at a time. */
    private fun op(result: MethodChannel.Result, on: (() -> Unit) -> Unit = { ops.execute(it) }, block: () -> Any?) {
        on {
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
        wantsEarly = false
        earlyOff = null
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
        videoOnly = video
        snapshots.clear()
        val map = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            ?: throw IllegalStateException("camera has no stream configuration")
        val previews = map.getOutputSizes(SurfaceTexture::class.java).map { it.width to it.height }
        offer = PhoneOffer.camera(c)
        val jpegs = PhoneOffer.jpegs(c)
        val rawSize = PhoneOffer.raw(c)
        plans = quality.video.plans(offer, PhoneOffer.encoders, quality.tenBit)

        device = openDevice(id)
        val preview: Pair<Int, Int>
        if (video) {
            val plan = plans.firstOrNull() ?: throw IllegalStateException("no video size this phone can encode")
            preview = Sizes.pick(previews, plan.width.toDouble() / plan.height, 1920 * 1080)
            startSession(listOf(Stream(previewOn(preview))))
        } else {
            // Open for both, the screen shows what a video will: a photo then
            // has more above and below, never less than was seen.
            val wide = plans.firstOrNull()?.takeIf { both }?.let { Sizes.pick(previews, it.width.toDouble() / it.height, 1920 * 1080) }
            preview = openStills(previews, PhoneOffer.usualJpegs(c), jpegs, rawSize, wide)
        }
        idleSize = preview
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
        ) + offers(id, c, jpegs, rawSize)
    }

    /** Makes the texture's surface that large. */
    private fun previewOn(size: Pair<Int, Int>): Surface {
        val p = onMain { producer ?: textures.createSurfaceProducer().also { producer = it } }
        return onMain {
            p.setSize(size.first, size.second)
            p.surface
        }.also {
            previewSurface = it
            previewSize = size
        }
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
        wide: Pair<Int, Int>?,
    ): Pair<Int, Int> {
        val large = quality.photo.pick(jpegs)
        val less = quality.photo.pick(usual)
        val r = rawSize?.takeIf { quality.raw }
        val tries = listOf(large to r, less to r, large to null, less to null, PhotoLevel.STANDARD.pick(usual) to null).distinct()
        var failed: Throwable? = null
        for ((still, rawToo) in tries) {
            val preview = wide ?: Sizes.pick(previews, still.first.toDouble() / still.second, 1440 * 1080)
            try {
                jpeg = PhotoReader.jpeg(still.first, still.second, cb)
                raw = rawToo?.let { PhotoReader.raw(it.first, it.second, cb) }
                previewOn(preview)
                startSession(idleStreams())
                return preview
            } catch (e: Exception) {
                failed = e
                closeReaders()
            }
        }
        throw failed!!
    }

    /** The screen, and what is open for photos. */
    private fun idleStreams() = listOfNotNull(previewSurface, jpeg?.surface, raw?.surface).map { Stream(it) }

    /** After a video, or one that couldn't begin: as before it. */
    private fun idle() {
        endOfSnaps()
        resizePreview(idleSize)
        startSession(idleStreams())
        repeatPreview()
    }

    /** When no video is recording: with the seconds before one, or without. */
    private fun rest() {
        endEarly()
        if (!(wantsEarly && earlyOff == null && startEarly())) idle()
    }

    private fun resizePreview(size: Pair<Int, Int>) {
        if (size == previewSize) return
        session?.close()
        session = null
        previewOn(size)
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
        jpegs: List<Pair<Int, Int>>,
        rawSize: Pair<Int, Int>?,
    ): Map<String, Any?> {
        val main = PhoneOffer.lens(c)
        val range = if (zoomsByRatio()) c.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)!! else
            Range(1f, c.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1f)
        val min = range.lower.toDouble()
        val max = range.upper.toDouble()
        val stops = if (main == null) listOf(1.0) else Zoom.stops(main, PhoneOffer.lensesBehind(manager, c), min, max)
        zoomRange = min..max
        // Lenses this phone doesn't change by itself: cameras of their own.
        // Each is counted from the first one that looks the same way.
        val same = manager.cameraIdList.map { it to manager.getCameraCharacteristics(it) }
            .filter { it.second.get(CameraCharacteristics.LENS_FACING) == c.get(CameraCharacteristics.LENS_FACING) }
        val usual = same.firstOrNull()?.let { PhoneOffer.lens(it.second) }
        val base = if (usual == null || main == null) 1.0 else Zoom.times(usual, main)
        val others = if (usual == null) emptyList() else Zoom.others(
            same.filter { it.first != id && PhoneOffer.takesPictures(it.second) }
                .mapNotNull { (i, o) -> PhoneOffer.lens(o)?.let { i to Zoom.times(usual, it) } },
            base, stops,
        )
        val bias = c.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE)
        val dir = RecorderService.stagingDir(activity)
        return mapOf(
            "lens" to id,
            "lenses" to others.map { mapOf("id" to it.first, "zoom" to it.second) },
            "zoomMin" to zoomRange.start,
            "zoomMax" to zoomRange.endInclusive,
            "zoomStops" to stops,
            "zoomBase" to base,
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
                    "secondsLeft" to RecordingRoom.secondsLeft(PhoneStorage.free(dir), 0, 0, (v.bitRate + sound.bitRate) / 8L),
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
        shot.get()?.end(null, "the camera was taken away")
        endEarly()
        if (plain != null) stopPlainVideo()
        val rec = recorder ?: return
        recorder = null
        finished = result(rec, rec.stop() ?: "the camera was taken away")
    }

    private fun outputs(streams: List<Stream>): List<OutputConfiguration> = streams.map { s ->
        OutputConfiguration(s.surface).also {
            if (s.tenBit && Build.VERSION.SDK_INT >= 33) it.dynamicRangeProfile = DynamicRangeProfiles.HLG10
            if (s.also != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                it.enableSurfaceSharing()
                it.addSurface(s.also)
            }
        }
    }

    /** [fps]: of a video; null: for photos only. */
    private fun startSession(streams: List<Stream>, fps: Int? = null) {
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
                    outputs(streams),
                    cbExecutor,
                    callback,
                ).also { if (fps != null) atRate(it, d, fps) },
            )
        } else {
            @Suppress("DEPRECATION")
            d.createCaptureSession(streams.map { it.surface }, callback, cb)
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

    /** Pictures are for a video, or for one that may begin. */
    private val forVideo get() = videoOnly || encoding != null

    /** What pictures go to beside the screen: a video, or the seconds before one. */
    private val encoding get() = recorder ?: early

    /** A running picture, onto the screen and into the video if one is recording. */
    private fun running(
        d: CameraDevice,
        template: Int = if (encoding != null || plainSurface != null) CameraDevice.TEMPLATE_RECORD else CameraDevice.TEMPLATE_PREVIEW,
    ): CaptureRequest.Builder {
        val into = encoding?.inputSurface ?: plainSurface
        val b = d.createCaptureRequest(template)
        previewSurface?.let { b.addTarget(it) }
        into?.let { b.addTarget(it) }
        controls(b)
        if (forVideo) fpsRange(encoding?.plan?.fps ?: 30)?.let { b.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, it) }
        return b
    }

    /** What the user has set, for every picture taken. */
    private fun controls(b: CaptureRequest.Builder) {
        val c = chars ?: return
        b.set(CaptureRequest.CONTROL_MODE, CaptureRequest.CONTROL_MODE_AUTO)
        val f = focus
        if (f == null) {
            afMode(forVideo)?.let { b.set(CaptureRequest.CONTROL_AF_MODE, it) }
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
        } else if (!forVideo) {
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
     * was. Then the preview goes on without the listener. [yields]: a
     * photo or video asked for meanwhile ends the wait.
     */
    private fun previewUntil(
        longestMs: Long,
        first: (() -> Unit)? = null,
        yields: Boolean = false,
        ready: (CaptureResult) -> Boolean,
    ): Boolean {
        val latch = CountDownLatch(1)
        repeatPreview { if (ready(it)) latch.countDown() }
        first?.invoke()
        if (yields) {
            waiting.set(latch)
            if (asked.get() > 0) latch.countDown()
        }
        val inTime = latch.await(longestMs, TimeUnit.MILLISECONDS)
        waiting.set(null)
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

    /** Waits for the first picture; whether it came. A video that begins by itself waits for it. */
    private fun firstPicture(): Boolean {
        check(device != null && session != null) { "camera closed" }
        return previewUntil(FIRST_MS) { true }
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
        previewUntil(WAIT_MS, yields = true, first = {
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
        val mine = r.match.ask {
            bytes = it
            latch.countDown()
        }
        val rawMine = rawReader?.match?.ask {
            rawImage = it
            latch.countDown()
        }
        val inTime = try {
            s.capture(b.build(), object : CameraCaptureSession.CaptureCallback() {
                override fun onCaptureStarted(cs: CameraCaptureSession, q: CaptureRequest, timestamp: Long, frame: Long) {
                    r.match.exposed(mine, timestamp)
                    if (rawMine != null) rawReader?.match?.exposed(rawMine, timestamp)
                }

                override fun onCaptureCompleted(cs: CameraCaptureSession, q: CaptureRequest, result: TotalCaptureResult) {
                    taken = result
                    if (rawReader != null) latch.countDown()
                }
            }, cb)
            latch.await(10, TimeUnit.SECONDS)
        } finally {
            r.match.giveUp(mine, mayStillCome = true)
            if (rawMine != null) rawReader?.match?.giveUp(rawMine, mayStillCome = true)
        }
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
        check(PhoneStorage.free(dir) > 2L * image.width * image.height * 2 + RecordingRoom.SPARE_BYTES) { "storage almost full" }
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

    // ─── Photos during a video ─────────────────────────────────────

    /** How large a photo during a video of this [level] will be, or null: none. */
    private fun videoPhoto(level: VideoLevel): List<Int>? {
        val plan = level.plans(offer, PhoneOffer.encoders, quality.tenBit).firstOrNull() ?: return null
        return snapshotFor(plan)?.let { listOf(it.width, it.height) }
    }

    /** Worked out once for each plan while the camera is open, and before the video begins. */
    private fun snapshotFor(plan: VideoPlan): Snapshot? {
        if (snapshots.containsKey(plan)) return snapshots[plan]
        val c = chars ?: return null
        val record = device?.let { PhoneOffer.recordSize(it.id) }
        val promise = PhoneOffer.promise(c)
        val screen = PhoneOffer.screen(activity)
        return Snapshots.pick(
            Snapshots.sizes(quality.photo, PhoneOffer.usualJpegs(c), record, plan), plan,
            ask = { size, shared -> says(plan, size, shared) },
            promised = { size, shared -> Snapshots.promised(promise, size, shared, plan, record, screen) },
        ).also { snapshots[plan] = it }
    }

    /**
     * Whether the camera says it can do a video of [plan] with photos of
     * [size] beside it; null where it can't be asked (before Android 10,
     * and some later ones). Asked with stand-ins of the same kind and size:
     * no picture ever reaches them, and the open session isn't touched.
     */
    private fun says(plan: VideoPlan, size: Pair<Int, Int>, shared: Boolean): Boolean? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val d = device ?: return null
        val readers = ArrayList<ImageReader>()
        fun standIn(w: Int, h: Int, usage: Long) =
            ImageReader.newInstance(w, h, ImageFormat.PRIVATE, 1, usage).also { readers.add(it) }.surface
        return try {
            val screen = if (shared) plan.width to plan.height else idleSize
            val shown = standIn(screen.first, screen.second, HardwareBuffer.USAGE_GPU_SAMPLED_IMAGE)
            val encoder = standIn(plan.width, plan.height, HardwareBuffer.USAGE_VIDEO_ENCODE)
            val still = ImageReader.newInstance(size.first, size.second, ImageFormat.JPEG, 1).also { readers.add(it) }.surface
            val streams = if (shared) listOf(Stream(shown, also = encoder)) else listOf(Stream(shown), Stream(encoder, plan.tenBit))
            d.isSessionConfigurationSupported(
                SessionConfiguration(
                    SessionConfiguration.SESSION_REGULAR, outputs(streams + Stream(still)), cbExecutor,
                    object : CameraCaptureSession.StateCallback() {
                        override fun onConfigured(s: CameraCaptureSession) = Unit
                        override fun onConfigureFailed(s: CameraCaptureSession) = Unit
                    },
                ).also { atRate(it, d, plan.fps) },
            )
        } catch (_: UnsupportedOperationException) {
            null
        } catch (_: CameraAccessException) {
            false
        } catch (_: RuntimeException) {
            false // sizes or surfaces it can't combine
        } finally {
            readers.forEach { it.close() }
        }
    }

    /**
     * Adds the frame rate to a session, asked about or begun, where the
     * camera looks at it. Elsewhere it is not known beforehand whether it
     * keeps the rate with photos beside the video.
     */
    private fun atRate(s: SessionConfiguration, d: CameraDevice, fps: Int) {
        if (chars?.let(PhoneOffer::saysHowFast) != true) return
        val b = d.createCaptureRequest(CameraDevice.TEMPLATE_RECORD)
        b.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, fpsRange(fps) ?: return)
        s.sessionParameters = b.build()
    }

    /** Photos of [s] arrive from now on, as long as the video runs. */
    private fun readyForSnaps(s: Snapshot): PhotoReader<ByteArray> {
        val r = jpeg?.takeIf { it.width == s.width && it.height == s.height } ?: PhotoReader.jpeg(s.width, s.height, cb)
        snap = r
        return r
    }

    private fun endOfSnaps() {
        shot.get()?.end(null, "the video ended first")
        val r = snap ?: return
        snap = null
        if (r !== jpeg) r.close()
    }

    /**
     * One photo, into the running video's pictures and beside them. The
     * request that keeps the video going isn't touched. [spoil], in debug
     * builds: "refused" by the camera, "late" (none comes), or "given up"
     * (its picture comes when nothing waits for it any more).
     */
    private fun photoDuringVideo(result: MethodChannel.Result, spoil: String?) {
        val r = snap ?: throw IllegalStateException("no photos during this video")
        val d = device ?: throw IllegalStateException("camera closed")
        val s = session ?: throw IllegalStateException("camera closed")
        check(shot.get() == null) { "one photo at a time" }
        val b = try {
            running(d, CameraDevice.TEMPLATE_VIDEO_SNAPSHOT)
        } catch (_: IllegalArgumentException) {
            running(d) // the oldest cameras don't have it
        }
        b.addTarget(r.surface)
        b.set(CaptureRequest.JPEG_ORIENTATION, captureRotation())
        b.set(CaptureRequest.JPEG_QUALITY, quality.photo.quality.toByte())
        val where = if (located) place.now() else null
        where?.let { b.set(CaptureRequest.JPEG_GPS_LOCATION, it) }
        val stray = if (spoil == "refused") ImageReader.newInstance(64, 64, ImageFormat.JPEG, 1) else null
        stray?.let { b.addTarget(it.surface) }
        // (Its picture can't come before it is asked for, below.)
        val mine = Shot(r, where != null, result)
        shot.set(mine)
        cb.postDelayed({ mine.end(null, "the photo didn't arrive") }, SHOT_MS)
        try {
            if (spoil == "late") return
            s.capture(b.build(), object : CameraCaptureSession.CaptureCallback() {
                override fun onCaptureStarted(cs: CameraCaptureSession, q: CaptureRequest, timestamp: Long, frame: Long) {
                    r.match.exposed(mine.number, timestamp)
                }

                override fun onCaptureFailed(cs: CameraCaptureSession, q: CaptureRequest, failure: CaptureFailure) =
                    mine.end(null, "the camera left it out", mayStillCome = false)

                override fun onCaptureBufferLost(cs: CameraCaptureSession, q: CaptureRequest, target: Surface, frame: Long) {
                    if (target == r.surface) mine.end(null, "the camera lost it", mayStillCome = false)
                }
            }, cb)
            if (spoil == "given up") mine.end(null, "given up")
        } catch (e: Exception) {
            mine.end(null, e.message ?: e.toString(), mayStillCome = false)
        } finally {
            stray?.close()
        }
    }

    // ─── Video ─────────────────────────────────────────────────────

    private fun startVideo(key: ByteArray, audio: Boolean, partBytes: Long): Map<String, Any?> {
        check(videoOnly || both) { "not in video mode" }
        check(recorder == null) { "already recording" }
        finished = null
        check(previewSurface != null) { "camera closed" }
        fromEarly(key, partBytes)?.let { return it }
        endEarly()
        // Never take the microphone from a hidden recording in progress.
        val hiddenRecording = hiddenRecording()
        val sounds = if (audio && !hiddenRecording) sounds() else emptyList()
        var failed: Throwable? = null
        // A camera can refuse what it lists: then without photos, then the
        // next lower one.
        for ((plan, photos) in ways()) {
            val rec = VideoRecorder(
                RecorderService.stagingDir(activity), key, plan, sounds, captureRotation(), bootClock(), place.now(),
                onWriting = inUse.writer(),
                partBytes = partBytes,
            )
            try {
                val from = System.nanoTime()
                rec.prepare()
                val prepared = System.nanoTime()
                sessionFor(rec, photos)
                val opened = System.nanoTime()
                rec.goesOn = goesOn
                recorder = rec
                repeatPreview()
                rec.start()
                return started(rec, photos) +
                    mapOf("prepareMs" to (prepared - from) / 1_000_000, "sessionMs" to (opened - prepared) / 1_000_000)
            } catch (e: Throwable) {
                recorder = null
                rec.abort()
                endOfSnaps()
                failed = e
                if (device == null) break // taken away meanwhile
            }
        }
        try {
            idle()
        } catch (_: Throwable) {
        }
        throw failed ?: IllegalStateException("no video size this phone can encode")
    }

    /** The plans to try, each with photos beside the video and without. */
    private fun ways() = plans.flatMap { p -> listOf(if (both) snapshotFor(p) else null, null).distinct().map { p to it } }

    /** Whether camera timestamps run on the boot clock. */
    private fun bootClock() = chars?.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE) ==
        CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME

    /** The sound to try; none without the permission. */
    private fun sounds(): List<SoundPlan> =
        if (activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) emptyList()
        else quality.video.sounds(PhoneOffer.unprocessedSound(activity))

    /** (The recorder of the capture keys runs in a process of its own: ask it.) */
    private fun hiddenRecording() = try {
        RecorderState.query(activity).getBoolean("recording")
    } catch (_: Exception) {
        false
    }

    /** The screen, [rec], and photos beside it. */
    private fun sessionFor(rec: VideoRecorder, photos: Snapshot?) {
        val plan = rec.plan
        resizePreview(if (photos?.shared == true) plan.width to plan.height else idleSize)
        val screen = previewSurface!!
        startSession(
            (if (photos?.shared == true) listOf(Stream(screen, also = rec.inputSurface))
            else listOf(Stream(screen), Stream(rec.inputSurface, plan.tenBit))) +
                listOfNotNull(photos?.let { Stream(readyForSnaps(it).surface) }),
            fps = plan.fps,
        )
    }

    /** What is said of [rec] once it records. */
    private fun started(rec: VideoRecorder, photos: Snapshot?): Map<String, Any?> = mapOf(
        "photo" to photos?.let { listOf(it.width, it.height) }, "shared" to (photos?.shared == true),
        "id" to rec.files.first().name, "audio" to rec.hasAudio, "stereo" to (rec.sound?.channels == 2),
        "width" to rec.plan.width, "height" to rec.plan.height, "fps" to rec.plan.fps, "hevc" to rec.plan.hevc, "tenBit" to rec.plan.tenBit,
    )

    // ─── The seconds before a video ────────────────────────────────

    /** Encodes from now on, into memory only. Whether it does; if not, [earlyOff] says why. */
    private fun startEarly(): Boolean {
        earlyOff = tooMuch()
        if (earlyOff != null) return false
        val sounds = sounds()
        for ((plan, photos) in ways()) {
            if (device == null) break
            val seconds = EarlySeconds(EarlySeconds.usFor(quality.video), EarlySeconds.bytesFor(Runtime.getRuntime().maxMemory()))
            val rec = VideoRecorder(
                RecorderService.stagingDir(activity), null, plan, sounds, 0, bootClock(),
                onWriting = inUse.writer(),
                early = seconds,
            )
            try {
                rec.prepare()
                sessionFor(rec, photos)
                early = rec
                earlySeconds = seconds
                earlyPhotos = photos
                repeatPreview()
                rec.start()
                return true
            } catch (_: Throwable) {
                early = null
                earlySeconds = null
                earlyPhotos = null
                rec.abort()
                endOfSnaps()
            }
        }
        earlyOff = "camera"
        return false
    }

    /** What speaks against it now: the phone is hot or short of memory, or the capture keys need the microphone. */
    private fun tooMuch(): String? {
        if (tooHot()) return "hot"
        val m = ActivityManager.MemoryInfo()
        activity.getSystemService(ActivityManager::class.java).getMemoryInfo(m)
        if (m.lowMemory) return "memory"
        return if (hiddenRecording()) "microphone" else null
    }

    /** Asked every few seconds: gives them up if the phone can't afford them any more. */
    private fun checkEarly() {
        val rec = early ?: return
        earlyOff = if (rec.runs) tooMuch() else "camera"
        if (earlyOff != null) rest()
    }

    private fun earlyStatus(): Map<String, Any?> = mapOf(
        "on" to (early != null),
        "keepsMs" to EarlySeconds.usFor(quality.video) / 1000,
        "sound" to (early?.hasAudio == true),
        "off" to earlyOff,
        "bytes" to (earlySeconds?.bytes ?: 0L),
        "lengthMs" to (earlySeconds?.lengthUs ?: 0L) / 1000,
    )

    /** Throws them away. */
    private fun endEarly() {
        val rec = early ?: return
        early = null
        earlySeconds = null
        earlyPhotos = null
        try {
            session?.stopRepeating()
        } catch (_: Exception) {
        }
        rec.discard()
    }

    /** The video that begins with them; null: there are none, and it begins now. */
    private fun fromEarly(key: ByteArray, partBytes: Long): Map<String, Any?>? {
        val rec = early ?: return null
        val before = earlySeconds?.lengthUs ?: 0
        try {
            rec.begin(key, captureRotation(), place.now(), partBytes)
        } catch (_: Throwable) {
            return null
        }
        val said = started(rec, earlyPhotos) + mapOf("beforeMs" to before / 1000)
        rec.goesOn = goesOn
        recorder = rec
        early = null
        earlySeconds = null
        earlyPhotos = null
        return said
    }

    private fun tooHot() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
        activity.getSystemService(PowerManager::class.java).currentThermalStatus >= PowerManager.THERMAL_STATUS_SEVERE

    /** What is said of [rec] once it has ended. */
    private fun result(rec: VideoRecorder, error: String?): Map<String, Any?> = mapOf(
        "id" to rec.files.first().name,
        "ids" to rec.files.map { it.name },
        "durationMs" to rec.durationMs,
        "stalledMs" to rec.stalledMs,
        "soundMissingMs" to rec.soundMissingMs,
        "error" to error,
    )

    private fun videoStatus(): Map<String, Any?> {
        val rec = recorder
        val ended = finished?.get("error") ?: rec?.ended
        return mapOf(
            "recording" to (rec != null && ended == null),
            "durationMs" to (rec?.durationMs ?: finished?.get("durationMs") ?: 0L),
            "secondsLeft" to (rec?.secondsLeft() ?: 0L),
            "bytes" to (rec?.bytes ?: 0L),
            "rate" to (rec?.rate ?: 0L),
            "part" to (rec?.part ?: 0),
            "tight" to (rec?.tight == true),
            // Its finished parts: these can move into the vault now.
            "done" to (rec?.let { r -> r.files.filter { it !in inUse.files }.map { it.name } } ?: emptyList<String>()),
            "stalledMs" to (rec?.stalledMs ?: 0L),
            "ended" to ended,
            "hot" to tooHot(),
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
            // The pictures and the sound both go on until the photo is there:
            // neither ends before the other.
            lastShot()
            session?.stopRepeating()
            session?.abortCaptures()
        } catch (_: Exception) {
        }
        session?.close()
        session = null
        val error = rec.stop()
        try {
            rest()
        } catch (_: Exception) {
            // The camera went away meanwhile; the video is saved regardless.
        }
        return result(rec, error)
    }

    // ─── The cover camera's video ──────────────────────────────────

    @Suppress("DEPRECATION")
    private fun startPlainVideo(audio: Boolean): Map<String, Any> {
        check(videoOnly) { "not in video mode" }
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
            startSession(listOf(Stream(surface), Stream(input)))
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
                idle()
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
            idle()
        } catch (_: Exception) {
        }
        return ok
    }

    /** A photo just asked for beside a video still counts: waits for it, not long. */
    private fun lastShot() {
        shot.get()?.over?.await(LAST_SHOT_MS, TimeUnit.MILLISECONDS)
    }

    private fun stopRecordingIfAny() {
        if (plain != null) stopPlainVideo()
        lastShot()
        endEarly()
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
        endOfSnaps()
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
