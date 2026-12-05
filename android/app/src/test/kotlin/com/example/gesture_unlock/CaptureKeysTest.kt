package com.example.gesture_unlock

import org.junit.Assert.assertEquals
import org.junit.Test

class CaptureKeysTest {
    private class Fake(var videoStarts: Boolean = true) : CaptureKeys.Actions {
        val log = mutableListOf<String>()
        override fun photo() { log += "photo" }
        override fun startVideo(): Boolean { log += "video"; return videoStarts }
        override fun stop() { log += "stop" }
        override fun buzz(kind: CaptureKeys.Buzz) { log += "buzz:$kind" }
    }

    /** One full press: the button goes down, then is let go. */
    private fun CaptureKeys.press(direction: Int, at: Long) {
        onAdjust(direction, at)
        onAdjust(0, at + 40)
    }

    @Test
    fun `down takes a photo at once and every press takes another`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(-1, 1000)
        k.press(-1, 1150)
        k.press(-1, 1300)
        assertEquals(listOf("photo", "buzz:PHOTO", "photo", "buzz:PHOTO", "photo", "buzz:PHOTO"), f.log)
        assertEquals(CaptureKeys.State.IDLE, k.state)
    }

    @Test
    fun `one up starts a video at once and the next up stops it`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(1, 1000)
        assertEquals(listOf("video", "buzz:VIDEO"), f.log)
        assertEquals(CaptureKeys.State.VIDEO, k.state)
        k.press(1, 5000)
        assertEquals(listOf("video", "buzz:VIDEO", "stop", "buzz:STOP"), f.log)
        assertEquals(CaptureKeys.State.STOPPING, k.state)
        // Until the file is written, further ups do nothing.
        k.press(1, 5200)
        assertEquals(4, f.log.size)
        k.onStopped()
        assertEquals(CaptureKeys.State.IDLE, k.state)
    }

    @Test
    fun `how quickly two ups follow each other makes no difference`() {
        for (gap in listOf(60L, 200L, 499L, 501L, 3000L)) {
            val f = Fake()
            val k = CaptureKeys(f)
            k.press(1, 1000)
            k.press(1, 1000 + gap)
            assertEquals("gap $gap", listOf("video", "buzz:VIDEO", "stop", "buzz:STOP"), f.log)
        }
    }

    @Test
    fun `down still takes photos while a video is recording and while one is being written`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(1, 1000)
        k.press(-1, 2000)
        assertEquals(CaptureKeys.State.VIDEO, k.state)
        k.press(1, 3000)
        k.press(-1, 3100)
        assertEquals(CaptureKeys.State.STOPPING, k.state)
        k.onStopped()
        k.press(-1, 4000)
        assertEquals(3, f.log.count { it == "photo" })
        assertEquals(1, f.log.count { it == "stop" })
    }

    @Test
    fun `holding a button counts once however long it repeats`() {
        val f = Fake()
        val k = CaptureKeys(f)
        // Android repeats a held key: first after a few hundred ms, then every 50 ms.
        k.onAdjust(-1, 1000)
        var t = 1250L
        while (t < 3000) {
            k.onAdjust(-1, t)
            t += 50
        }
        k.onAdjust(0, 3000)
        assertEquals(1, f.log.count { it == "photo" })
        // Held up: one video start, not a start and a stop.
        k.onAdjust(1, 4000)
        t = 4400
        while (t < 6000) {
            k.onAdjust(1, t)
            t += 50
        }
        k.onAdjust(0, 6000)
        assertEquals(1, f.log.count { it == "video" })
        assertEquals(0, f.log.count { it == "stop" })
        assertEquals(CaptureKeys.State.VIDEO, k.state)
    }

    @Test
    fun `a release that goes unreported does not swallow the next press for ever`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.onAdjust(-1, 1000) // no release reported
        k.onAdjust(-1, 1000 + CaptureKeys.HOLD_EXPIRES_MS + 1)
        assertEquals(2, f.log.count { it == "photo" })
    }

    @Test
    fun `if nothing starts nothing is claimed`() {
        val f = Fake(videoStarts = false)
        val k = CaptureKeys(f)
        k.press(1, 1000)
        assertEquals(listOf("video"), f.log)
        assertEquals(CaptureKeys.State.IDLE, k.state)
    }

    @Test
    fun `a video that ends on its own or never starts leaves the keys ready`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(1, 1000)
        k.onStopped()
        k.press(1, 9000)
        assertEquals(2, f.log.count { it == "video" })
        assertEquals(CaptureKeys.State.VIDEO, k.state)
    }
}
