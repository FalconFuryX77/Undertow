package com.videotrimmer.local

import android.hardware.camera2.CameraMetadata

/**
 * When a camera that has just opened is ready for a photo: taken the instant
 * it opens, a photo is black or dark. For the hidden camera's first photo
 * ([HiddenCamera]) and one asked for while a camera on screen was still
 * opening ([VaultCamera]).
 */
internal object Exposure {
    /** The longest such a photo waits for the exposure to settle. */
    const val SETTLE_MS = 700L

    /** [ae]: the camera's CONTROL_AE_STATE, null where it doesn't say. */
    fun settled(ae: Int?): Boolean = ae == null ||
        ae == CameraMetadata.CONTROL_AE_STATE_CONVERGED ||
        ae == CameraMetadata.CONTROL_AE_STATE_FLASH_REQUIRED ||
        ae == CameraMetadata.CONTROL_AE_STATE_LOCKED
}
