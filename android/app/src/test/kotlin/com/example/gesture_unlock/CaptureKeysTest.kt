package com.example.gesture_unlock

import org.junit.Assert.assertEquals
import org.junit.Test

class CaptureKeysTest {
    private class Fake(var audioStarts: Boolean = true, var videoStarts: Boolean = true) : CaptureKeys.Actions {
        val log = mutableListOf<String>()
        override fun photo() { log += "photo" }
        override fun startAudio(): Boolean { log += "audio"; return audioStarts }
        override fun upgradeToVideo(): Boolean { log += "video"; return videoStarts }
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
    fun `one up starts audio at once and a later up stops it`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(1, 1000)
        assertEquals(listOf("audio", "buzz:AUDIO"), f.log)
        assertEquals(CaptureKeys.State.AUDIO, k.state)
        k.press(1, 5000)
        assertEquals(listOf("audio", "buzz:AUDIO", "stop", "buzz:STOP"), f.log)
        assertEquals(CaptureKeys.State.STOPPING, k.state)
        // Until the file is written, further ups do nothing.
        k.press(1, 5200)
        assertEquals(4, f.log.size)
        k.onStopped()
        assertEquals(CaptureKeys.State.IDLE, k.state)
    }

    @Test
    fun `a second up within half a second makes it a video and the next up stops it`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(1, 1000)
        k.press(1, 1400)
        assertEquals(listOf("audio", "buzz:AUDIO", "video", "buzz:VIDEO"), f.log)
        assertEquals(CaptureKeys.State.VIDEO, k.state)
        k.press(1, 1600)
        assertEquals("stop", f.log[4])
        assertEquals(CaptureKeys.State.STOPPING, k.state)
    }

    @Test
    fun `a second up after half a second stops the audio instead`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(1, 1000)
        k.press(1, 1501)
        assertEquals(listOf("audio", "buzz:AUDIO", "stop", "buzz:STOP"), f.log)
    }

    @Test
    fun `down still takes photos while audio or video is recording and while one is being written`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(1, 1000)
        k.press(-1, 2000)
        assertEquals(CaptureKeys.State.AUDIO, k.state)
        k.press(1, 3000)
        k.press(-1, 3100)
        k.onStopped()
        k.press(1, 4000)
        k.press(1, 4200)
        k.press(-1, 5000)
        assertEquals(CaptureKeys.State.VIDEO, k.state)
        assertEquals(3, f.log.count { it == "photo" })
    }

    @Test
    fun `holding a button counts once however long it repeats`() {
        val f = Fake()
        val k = CaptureKeys(f)
        // Android repeats a held key: first after about 400 ms, then every 50 ms.
        k.onAdjust(-1, 1000)
        var t = 1400L
        while (t < 3000) {
            k.onAdjust(-1, t)
            t += 50
        }
        k.onAdjust(0, 3000)
        assertEquals(1, f.log.count { it == "photo" })
        // Held up: one audio start, not a start, a video and a stop.
        k.onAdjust(1, 4000)
        t = 4400
        while (t < 6000) {
            k.onAdjust(1, t)
            t += 50
        }
        k.onAdjust(0, 6000)
        assertEquals(listOf("audio", "buzz:AUDIO"), f.log.filter { !it.contains("photo") && !it.contains("PHOTO") })
    }

    @Test
    fun `if nothing starts nothing is claimed`() {
        val f = Fake(audioStarts = false)
        val k = CaptureKeys(f)
        k.press(1, 1000)
        assertEquals(listOf("audio"), f.log)
        assertEquals(CaptureKeys.State.IDLE, k.state)
    }

    @Test
    fun `if the camera will not start the audio goes on and the next up stops it`() {
        val f = Fake(videoStarts = false)
        val k = CaptureKeys(f)
        k.press(1, 1000)
        k.press(1, 1300)
        assertEquals(CaptureKeys.State.AUDIO, k.state)
        assertEquals(listOf("audio", "buzz:AUDIO", "video"), f.log)
        k.press(1, 1450)
        assertEquals("stop", f.log[3])
    }

    @Test
    fun `a recording that ends on its own leaves the keys ready`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(1, 1000)
        k.onStopped()
        k.press(1, 9000)
        assertEquals(2, f.log.count { it == "audio" })
        assertEquals(CaptureKeys.State.AUDIO, k.state)
    }

    @Test
    fun `a video that fails after it was promised falls back to audio or to nothing`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(1, 1000)
        k.press(1, 1200)
        assertEquals(CaptureKeys.State.VIDEO, k.state)
        k.onVideoFailed(audioGoesOn = true)
        assertEquals(CaptureKeys.State.AUDIO, k.state)
        // Not a second chance at a video: the next up stops the audio.
        k.press(1, 1300)
        assertEquals("stop", f.log[4])

        val g = Fake()
        val j = CaptureKeys(g)
        j.press(1, 1000)
        j.press(1, 1200)
        j.onVideoFailed(audioGoesOn = false)
        assertEquals(CaptureKeys.State.IDLE, j.state)
    }
}
