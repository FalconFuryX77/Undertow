package com.videotrimmer.local

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CaptureKeysTest {
    private class Fake(var videoStarts: Boolean = true, var audioStarts: Boolean = true, var photoTried: Boolean = true) : CaptureKeys.Actions {
        val log = mutableListOf<String>()
        override fun photo(): Boolean { log += "photo"; return photoTried }
        override fun startVideo(): Boolean { log += "video"; return videoStarts }
        override fun startAudio(): Boolean { log += "audio"; return audioStarts }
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
    fun `a photo that can't be taken is felt as that, and never as one that was`() {
        val f = Fake(photoTried = false)
        val k = CaptureKeys(f)
        k.press(-1, 1000)
        assertEquals(listOf("photo", "buzz:FAILED"), f.log)
        // One that fails later has had its tick, and gets the other as well.
        f.photoTried = true
        k.press(-1, 2000)
        k.onPhotoFailed()
        assertEquals(listOf("photo", "buzz:FAILED", "photo", "buzz:PHOTO", "buzz:FAILED"), f.log)
        // Nothing else changes by it.
        k.press(1, 3000)
        k.onPhotoFailed()
        assertEquals(CaptureKeys.State.VIDEO, k.state)
    }

    @Test
    fun `whether the phone can hold the photo is decided at the press`() {
        val size = 4080 to 3060
        val need = RecordingRoom.photoBytes(size.first, size.second)
        var free = need
        var may = true
        var video = false
        var next: Pair<Int, Int>? = size
        val log = mutableListOf<String>()
        var why: String? = null
        val k = CaptureKeys(object : CaptureKeys.Actions {
            override fun photo(): Boolean {
                why = CaptureKeys.PhotoAtPress.refusal(may, video, next, free)
                return why == null
            }
            override fun startVideo() = true
            override fun startAudio() = true
            override fun stop() = Unit
            override fun buzz(kind: CaptureKeys.Buzz) { log += kind.name }
        })
        var at = 0L
        fun press(): Pair<String, String?> {
            log.clear()
            at += 2000
            k.press(-1, at)
            return log.single() to why
        }
        assertEquals("just enough", "PHOTO" to null, press())
        free = need - 1
        assertEquals("a byte too little", "FAILED" to "storage full, no photo taken", press())
        free = 0
        assertEquals("FAILED" to "storage full, no photo taken", press())
        // During a video photos are smaller, and what counts is their size.
        video = true
        next = 1280 to 720
        free = need - 1
        assertEquals("PHOTO" to null, press())
        free = RecordingRoom.photoBytes(1280, 720) - 1
        assertEquals("FAILED" to "storage full, no photo taken", press())
        // A camera that takes none beside this video.
        next = null
        free = Long.MAX_VALUE
        assertEquals("FAILED" to "this camera takes no photos during such a video", press())
        // Not known how large: tried, and the camera says what is wrong.
        video = false
        assertEquals("PHOTO" to null, press())
        may = false
        assertEquals("FAILED" to "camera permission missing", press())
    }

    @Test
    fun `a failed photo feels like nothing else, and is no longer or stronger than the others`() {
        fun parts(b: CaptureKeys.Buzz) = b.pattern.size / 2
        fun on(b: CaptureKeys.Buzz) = b.pattern.filterIndexed { i, _ -> i % 2 == 1 }.sum()
        val failed = CaptureKeys.Buzz.FAILED
        val others = CaptureKeys.Buzz.entries - failed
        assertEquals(0, failed.pattern.size % 2)
        assertTrue("many more parts than any other", others.all { parts(failed) >= 2 * parts(it) })
        assertTrue("no longer than the longest", failed.pattern.sum() <= others.maxOf { it.pattern.sum() })
        assertTrue("nor stronger than the strongest", on(failed) <= others.maxOf { on(it) })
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
    fun `the assistant button records sound only and stops it, with a buzz of its own`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.assist()
        assertEquals(listOf("audio", "buzz:AUDIO"), f.log)
        assertEquals(CaptureKeys.State.AUDIO, k.state)
        k.assist()
        assertEquals(listOf("audio", "buzz:AUDIO", "stop", "buzz:STOP"), f.log)
        k.assist() // still being written
        assertEquals(4, f.log.size)
        k.onStopped()
        assertEquals("nothing follows by itself", 4, f.log.size)
        assertEquals(CaptureKeys.State.IDLE, k.state)
    }

    @Test
    fun `the assistant button leaves a video alone`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.press(1, 1000)
        k.assist()
        assertEquals(listOf("video", "buzz:VIDEO"), f.log)
        assertEquals(CaptureKeys.State.VIDEO, k.state)
        k.press(1, 3000)
        k.assist()
        assertEquals("nor while it is being written", listOf("video", "buzz:VIDEO", "stop", "buzz:STOP"), f.log)
    }

    @Test
    fun `up while sound records ends the sound first and then starts the video`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.assist()
        k.press(1, 1000)
        assertEquals("the video waits for the microphone", listOf("audio", "buzz:AUDIO", "stop"), f.log)
        k.press(1, 1100) // pressed again meanwhile: still one video, not stopped
        assertEquals(3, f.log.size)
        k.onStopped()
        assertEquals(listOf("audio", "buzz:AUDIO", "stop", "video", "buzz:VIDEO"), f.log)
        assertEquals(CaptureKeys.State.VIDEO, k.state)
        k.press(1, 5000)
        k.onStopped()
        assertEquals("one video only", 1, f.log.count { it == "video" })
        assertEquals(CaptureKeys.State.IDLE, k.state)
    }

    @Test
    fun `up right after the assistant button stopped the sound still gives a video`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.assist()
        k.assist()
        k.press(1, 1000)
        k.onStopped()
        assertEquals(listOf("audio", "buzz:AUDIO", "stop", "buzz:STOP", "video", "buzz:VIDEO"), f.log)
    }

    @Test
    fun `down takes photos while sound records and does not end it`() {
        val f = Fake()
        val k = CaptureKeys(f)
        k.assist()
        k.press(-1, 1000)
        k.press(-1, 2000)
        assertEquals(2, f.log.count { it == "photo" })
        assertEquals(0, f.log.count { it == "stop" })
        assertEquals(CaptureKeys.State.AUDIO, k.state)
    }

    @Test
    fun `sound that can't start, or ends on its own, leaves the keys ready`() {
        val f = Fake(audioStarts = false)
        val k = CaptureKeys(f)
        k.assist()
        assertEquals(listOf("audio"), f.log)
        assertEquals(CaptureKeys.State.IDLE, k.state)
        f.audioStarts = true
        k.assist()
        k.onStopped() // storage full
        k.press(1, 1000)
        assertEquals(CaptureKeys.State.VIDEO, k.state)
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
