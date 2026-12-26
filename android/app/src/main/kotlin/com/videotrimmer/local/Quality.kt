package com.videotrimmer.local

import android.content.Intent
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CaptureRequest
import io.flutter.plugin.common.MethodCall

/**
 * What the vault's owner chose for its camera (kept in the vault). Its
 * defaults are the camera as it was before there was a choice; the cover's
 * camera always has them.
 */
data class Quality(
    val video: VideoLevel = VideoLevel.STANDARD,
    val photo: PhotoLevel = PhotoLevel.STANDARD,
    val raw: Boolean = false,
    val tenBit: Boolean = false,
    val lessProcessed: Boolean = false,
) {
    /** For the capture keys, which work while the vault is locked; without raw photos. */
    fun putInto(i: Intent): Intent = i.putExtra(VIDEO, video.id).putExtra(PHOTO, photo.id).putExtra(TEN, tenBit).putExtra(LESS, lessProcessed)

    companion object {
        private const val VIDEO = "videoLevel"
        private const val PHOTO = "photoLevel"
        private const val TEN = "tenBit"
        private const val LESS = "lessProcessed"

        fun from(c: MethodCall) = Quality(
            VideoLevel.of(c.argument<String>(VIDEO)),
            PhotoLevel.of(c.argument<String>(PHOTO)),
            c.argument<Boolean>("raw") == true,
            c.argument<Boolean>(TEN) == true,
            c.argument<Boolean>(LESS) == true,
        )

        fun from(i: Intent) = Quality(
            VideoLevel.of(i.getStringExtra(VIDEO)),
            PhotoLevel.of(i.getStringExtra(PHOTO)),
            raw = false,
            i.getBooleanExtra(TEN, false),
            i.getBooleanExtra(LESS, false),
        )
    }
}

/** Leaving the picture as the sensor gave it: no noise reduction, no sharpening. */
object Look {
    private fun has(c: CameraCharacteristics, key: CameraCharacteristics.Key<IntArray>, mode: Int) = c.get(key)?.contains(mode) == true

    private fun noiseOff(c: CameraCharacteristics) =
        has(c, CameraCharacteristics.NOISE_REDUCTION_AVAILABLE_NOISE_REDUCTION_MODES, CaptureRequest.NOISE_REDUCTION_MODE_OFF)

    private fun edgeOff(c: CameraCharacteristics) = has(c, CameraCharacteristics.EDGE_AVAILABLE_EDGE_MODES, CaptureRequest.EDGE_MODE_OFF)

    fun canLeaveAlone(c: CameraCharacteristics): Boolean = noiseOff(c) || edgeOff(c)

    fun leaveAlone(b: CaptureRequest.Builder, c: CameraCharacteristics) {
        if (noiseOff(c)) b.set(CaptureRequest.NOISE_REDUCTION_MODE, CaptureRequest.NOISE_REDUCTION_MODE_OFF)
        if (edgeOff(c)) b.set(CaptureRequest.EDGE_MODE, CaptureRequest.EDGE_MODE_OFF)
    }
}
