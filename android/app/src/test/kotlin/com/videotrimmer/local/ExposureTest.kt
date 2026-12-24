package com.videotrimmer.local

import android.hardware.camera2.CameraMetadata
import org.junit.Assert.assertEquals
import org.junit.Test

/** When a photo asked for before the camera was ready may be taken. */
class ExposureTest {
    @Test
    fun settledStates() {
        val settled = mapOf(
            null to true, // the camera doesn't say: don't hold the photo back
            CameraMetadata.CONTROL_AE_STATE_CONVERGED to true,
            CameraMetadata.CONTROL_AE_STATE_FLASH_REQUIRED to true,
            CameraMetadata.CONTROL_AE_STATE_LOCKED to true,
            CameraMetadata.CONTROL_AE_STATE_INACTIVE to false,
            CameraMetadata.CONTROL_AE_STATE_SEARCHING to false,
            CameraMetadata.CONTROL_AE_STATE_PRECAPTURE to false,
        )
        assertEquals(settled, settled.mapValues { Exposure.settled(it.key) })
    }
}
