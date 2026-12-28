package com.videotrimmer.local

import android.app.Activity
import android.content.Context
import android.graphics.ImageFormat
import android.graphics.Point
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.params.DynamicRangeProfiles
import android.media.AudioManager
import android.media.CamcorderProfile
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build

/** Reads what a camera and the phone's encoders offer, for [VideoLevel.plans]. */
object PhoneOffer {
    fun camera(c: CameraCharacteristics): CameraOffer {
        val map = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) ?: return CameraOffer(emptyList(), emptySet())
        val sizes = map.getOutputSizes(MediaCodec::class.java).orEmpty().map {
            val ns = map.getOutputMinFrameDuration(MediaCodec::class.java, it)
            VideoSize(it.width, it.height, if (ns > 0) 1e9 / ns else 30.0)
        }
        val rates = c.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES).orEmpty().map { it.upper }.toSet()
        return CameraOffer(sizes, rates, tenBit(c))
    }

    /** HLG with an ordinary picture on the screen in the same request. */
    private fun tenBit(c: CameraCharacteristics): Boolean {
        if (Build.VERSION.SDK_INT < 33) return false
        val p = c.get(CameraCharacteristics.REQUEST_AVAILABLE_DYNAMIC_RANGE_PROFILES) ?: return false
        if (DynamicRangeProfiles.HLG10 !in p.supportedProfiles) return false
        val with = p.getProfileCaptureRequestConstraints(DynamicRangeProfiles.HLG10)
        return with.isEmpty() || DynamicRangeProfiles.STANDARD in with
    }

    /** Width and height of every JPEG the camera makes, the slow large ones too. */
    fun jpegs(c: CameraCharacteristics): List<Pair<Int, Int>> = stills(c, ImageFormat.JPEG)

    /** The size of its raw photos, or null if it makes none. */
    fun raw(c: CameraCharacteristics): Pair<Int, Int>? {
        val can = c.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES) ?: return null
        if (CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_RAW !in can) return null
        return stills(c, ImageFormat.RAW_SENSOR).maxByOrNull { it.first.toLong() * it.second }
    }

    private fun stills(c: CameraCharacteristics, format: Int): List<Pair<Int, Int>> {
        val map = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) ?: return emptyList()
        return (map.getOutputSizes(format).orEmpty().toList() + map.getHighResolutionOutputSizes(format).orEmpty().toList())
            .map { it.width to it.height }.distinct()
    }

    /** The JPEG sizes without those a camera lists as slow. */
    fun usualJpegs(c: CameraCharacteristics): List<Pair<Int, Int>> =
        c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)?.getOutputSizes(ImageFormat.JPEG).orEmpty().map { it.width to it.height }

    fun promise(c: CameraCharacteristics): Promise = when (c.get(CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL)) {
        CameraMetadata.INFO_SUPPORTED_HARDWARE_LEVEL_FULL, CameraMetadata.INFO_SUPPORTED_HARDWARE_LEVEL_3 -> Promise.FULL
        CameraMetadata.INFO_SUPPORTED_HARDWARE_LEVEL_LIMITED, CameraMetadata.INFO_SUPPORTED_HARDWARE_LEVEL_EXTERNAL -> Promise.LIMITED
        else -> Promise.LEGACY
    }

    /**
     * Whether asking what this camera can combine also asks how fast (from
     * Android 15 on, and not every camera then).
     */
    fun saysHowFast(c: CameraCharacteristics): Boolean = Build.VERSION.SDK_INT >= 35 &&
        (c.get(CameraCharacteristics.INFO_SESSION_CONFIGURATION_QUERY_VERSION) ?: 0) >= 35 &&
        CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE in c.availableSessionKeys.orEmpty()

    /** What Android's tables call RECORD: the largest video of the camera's own profiles. */
    fun recordSize(id: String): Pair<Int, Int>? = try {
        @Suppress("DEPRECATION")
        CamcorderProfile.get(id.toInt(), CamcorderProfile.QUALITY_HIGH)?.let { it.videoFrameWidth to it.videoFrameHeight }
    } catch (_: Exception) { // no number, or no profiles
        null
    }

    /** The phone's screen, its longer side first. */
    fun screen(activity: Activity): Pair<Int, Int> {
        val p = Point()
        @Suppress("DEPRECATION")
        activity.windowManager.defaultDisplay.getRealSize(p)
        return maxOf(p.x, p.y) to minOf(p.x, p.y)
    }

    /** Whether this camera takes pictures at all: some only measure depth. */
    fun takesPictures(c: CameraCharacteristics): Boolean =
        c.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)
            ?.contains(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_BACKWARD_COMPATIBLE) == true

    fun lens(c: CameraCharacteristics): Lens? {
        val f = c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.firstOrNull() ?: return null
        val w = c.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE)?.width ?: return null
        return if (f > 0 && w > 0) Lens(f.toDouble(), w.toDouble()) else null
    }

    /** The lenses a camera changes between by itself as one zooms. */
    fun lensesBehind(manager: CameraManager, c: CameraCharacteristics): List<Lens> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return emptyList()
        return c.physicalCameraIds.mapNotNull {
            try {
                lens(manager.getCameraCharacteristics(it))
            } catch (_: Exception) {
                null // not every phone lets one ask
            }
        }
    }

    /** The phone has a microphone source without its own noise reduction and level control. */
    fun unprocessedSound(ctx: Context): Boolean =
        ctx.getSystemService(AudioManager::class.java)
            ?.getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED) == "true"

    val encoders: EncoderOffer by lazy { PhoneEncoders() }

    fun mime(hevc: Boolean): String = if (hevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
}

private class PhoneEncoders : EncoderOffer {
    private class Encoder(val caps: MediaCodecInfo.CodecCapabilities, val hardware: Boolean)

    private fun list(mime: String) = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
        .filter { it.isEncoder && it.supportedTypes.any { t -> t.equals(mime, true) } }
        .map { Encoder(it.getCapabilitiesForType(mime), Build.VERSION.SDK_INT < 29 || !it.isSoftwareOnly) }

    private val avc = list(MediaFormat.MIMETYPE_VIDEO_AVC)
    private val hevc = list(MediaFormat.MIMETYPE_VIDEO_HEVC)

    override fun can(hevc: Boolean, width: Int, height: Int, fps: Int, tenBit: Boolean): Boolean =
        (if (hevc) this.hevc else avc).any { e ->
            val v = e.caps.videoCapabilities
            when {
                // As the app always asked: 1080p at 30 needs only the size.
                !hevc && fps <= 30 && width <= 1920 -> v.isSizeSupported(width, height)
                // A program can't keep up with these, whatever it says.
                !e.hardware -> false
                else -> v.areSizeAndRateSupported(width, height, fps.toDouble()) && (!tenBit || main10(e.caps))
            }
        }

    private fun main10(c: MediaCodecInfo.CodecCapabilities) =
        c.profileLevels.any { it.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10 }

    override fun maxBitRate(hevc: Boolean): Int =
        (if (hevc) this.hevc else avc).maxOfOrNull { it.caps.videoCapabilities.bitrateRange.upper } ?: Int.MAX_VALUE
}
