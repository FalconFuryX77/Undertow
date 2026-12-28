package com.videotrimmer.local

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * What the camera is asked for on phones of different kinds: never more
 * than the camera and an encoder both offer, and always something.
 */
class CameraPlanTest {
    private val uhd = 3840 to 2160
    private val hd = 1920 to 1080
    private val sd = 1280 to 720

    private fun camera(vararg sizes: Pair<Pair<Int, Int>, Int>, rates: Set<Int> = setOf(30, 60), tenBit: Boolean = false) =
        CameraOffer(sizes.map { (s, fps) -> VideoSize(s.first, s.second, fps.toDouble()) }, rates, tenBit)

    /** Encodes up to the given sizes and rates; each entry is (width, fps). */
    private class Encoders(
        val avc: Set<Pair<Int, Int>>,
        val hevc: Set<Pair<Int, Int>> = emptySet(),
        val ten: Set<Pair<Int, Int>> = emptySet(),
        val max: Int = 200_000_000,
    ) : EncoderOffer {
        override fun can(hevc: Boolean, width: Int, height: Int, fps: Int, tenBit: Boolean) =
            (width to fps) in (if (tenBit) ten else if (hevc) this.hevc else avc)

        override fun maxBitRate(hevc: Boolean) = max
    }

    private val all = setOf(3840 to 60, 3840 to 30, 1920 to 60, 1920 to 30, 1280 to 30)
    private val good = camera(uhd to 60, hd to 60, sd to 60, tenBit = true)

    @Test
    fun `a phone that has everything gets what each level promises`() {
        val e = Encoders(all, all, all)
        assertEquals(VideoPlan(1280, 720, 30, false, 2_500_000), VideoLevel.SMALL.plans(good, e)[0])
        assertEquals(VideoPlan(1920, 1080, 30, false, 8_294_400), VideoLevel.STANDARD.plans(good, e)[0])
        assertEquals(VideoPlan(1920, 1080, 60, true, 25_000_000), VideoLevel.HIGH.plans(good, e)[0])
        assertEquals(VideoPlan(3840, 2160, 60, true, 120_000_000), VideoLevel.BEST.plans(good, e)[0])
        assertEquals(VideoPlan(3840, 2160, 60, true, 120_000_000, true), VideoLevel.BEST.plans(good, e, tenBit = true)[0])
    }

    @Test
    fun `ten bits only at the upper levels, where the camera and the encoder have them`() {
        val e = Encoders(all, all, setOf(1920 to 30))
        assertFalse(VideoLevel.STANDARD.plans(good, e, tenBit = true).any { it.tenBit })
        assertFalse(VideoLevel.BEST.plans(good, e, tenBit = true)[0].tenBit)
        val without = camera(uhd to 60, hd to 60, sd to 60)
        assertFalse(VideoLevel.BEST.plans(without, Encoders(all, all, all), tenBit = true).any { it.tenBit })
    }

    @Test
    fun `what the camera has and the encoder has not is not chosen, nor the other way round`() {
        // 4K from the camera at 30 only; the encoder would do 60.
        assertEquals(30, VideoLevel.BEST.plans(camera(uhd to 30, hd to 60, sd to 60), Encoders(all, all))[0].fps)
        // 60 frames from the sensor, but no exposure range to hold them at.
        val p = VideoLevel.HIGH.plans(camera(hd to 60, sd to 60, rates = setOf(30)), Encoders(all, all))[0]
        assertEquals(VideoPlan(1920, 1080, 30, true, 15_000_000), p)
        // No H.265: H.264, with more bits.
        assertEquals(VideoPlan(1920, 1080, 60, false, 37_500_000), VideoLevel.HIGH.plans(good, Encoders(all))[0])
        // An encoder with a limit isn't asked for more.
        assertEquals(40_000_000, VideoLevel.BEST.plans(good, Encoders(all, all, max = 40_000_000))[0].bitRate)
    }

    @Test
    fun `a camera that refuses is asked for less, down to 720p`() {
        for (level in VideoLevel.entries) {
            val plans = level.plans(good, Encoders(all, all))
            assertEquals(1280, plans.last().width)
            assertEquals(plans.distinct(), plans)
            for ((a, b) in plans.zipWithNext()) {
                assertTrue("$a then $b", a.width * a.fps >= b.width * b.fps)
            }
        }
    }

    @Test
    fun `an old phone keeps what it had`() {
        // 1080p listed at a hair under 30 frames, as cameras do.
        val old = CameraOffer(listOf(VideoSize(1920, 1080, 29.97), VideoSize(1280, 720, 30.0)), setOf(30))
        for (level in listOf(VideoLevel.STANDARD, VideoLevel.HIGH, VideoLevel.BEST)) {
            assertEquals(1920 to 30, level.plans(old, Encoders(all))[0].let { it.width to it.fps })
        }
        // None of the usual sizes: the largest wide one, else the largest.
        val odd = camera((640 to 480) to 30, (960 to 540) to 30, (854 to 480) to 30)
        val e = Encoders(setOf(640 to 30, 960 to 30, 854 to 30))
        for (level in VideoLevel.entries) assertEquals(960 to 540, level.plans(odd, e)[0].let { it.width to it.height })
        assertEquals(emptyList<VideoPlan>(), VideoLevel.BEST.plans(odd, Encoders(emptySet())))
    }

    @Test
    fun `sound - the upper levels try stereo, unprocessed where there is such a source`() {
        val old = SoundPlan(44100, 1, 96_000)
        assertEquals(listOf(old), VideoLevel.STANDARD.sounds(unprocessed = true))
        val s = SoundPlan(48000, 2, 256_000)
        assertEquals(listOf(s.copy(unprocessed = true), s, old), VideoLevel.BEST.sounds(unprocessed = true))
        assertEquals(listOf(s, old), VideoLevel.HIGH.sounds(unprocessed = false))
    }

    @Test
    fun `photos - small, as before, and the largest there is`() {
        val sizes = listOf(8160 to 6120, 4080 to 3060, 4032 to 2268, 2048 to 1536, 1920 to 1080, 640 to 480)
        assertEquals(2048 to 1536, PhotoLevel.SMALL.pick(sizes))
        assertEquals(4080 to 3060, PhotoLevel.STANDARD.pick(sizes))
        assertEquals(8160 to 6120, PhotoLevel.FULL.pick(sizes))
        assertEquals(PhotoLevel.STANDARD, PhotoLevel.of("no such level"))
        assertEquals(VideoLevel.STANDARD, VideoLevel.of(null))
    }

    /**
     * A recording at [rate] on a phone with [free] left, whose parts move into
     * the vault at [moves] a second, one after the other, for [seconds]. The
     * seconds it lasted, its parts, and the least that was free.
     */
    private fun fill(free: Long, rate: Long, moves: Long, seconds: Int, part: Long = RecordingRoom.PART_BYTES): Triple<Int, List<Long>, Long> {
        var left = free
        var least = free
        var current = 0L
        val parts = ArrayList<Long>()
        val waiting = java.util.ArrayDeque<Long>()
        var moved = 0L
        for (t in 0 until seconds) {
            left -= rate
            current += rate
            waiting.peek()?.let {
                moved += moves
                if (moved >= it) {
                    left += waiting.remove() // only a whole part gives its room back
                    moved = 0
                }
            }
            least = minOf(least, left)
            val next = RecordingRoom.whenFull(left, current, rate)
            if (next == RecordingRoom.Next.STOP) return Triple(t, parts, least)
            if (next == RecordingRoom.Next.NEW_PART || current >= part) {
                parts.add(current)
                waiting.add(current)
                current = 0
            }
        }
        return Triple(seconds, parts, least)
    }

    @Test
    fun `a full phone, a recording goes on as long as its parts move in fast enough`() {
        val gb = 1_000_000_000L
        val spare = RecordingRoom.SPARE_BYTES
        for ((rate, moves) in listOf(
            500_000L to RecordingRoom.MOVED_A_SECOND, 1_000_000L to RecordingRoom.MOVED_A_SECOND,
            3_160_000L to RecordingRoom.MOVED_A_SECOND, 7_000_000L to 10_000_000L,
        )) {
            for (free in listOf(gb / 4, gb, 5 * gb, 30 * gb)) {
                val (lasted, parts, least) = fill(spare + free, rate, moves, 40_000)
                assertEquals("at $rate with $free", 40_000, lasted)
                assertTrue("$parts", parts.all { it in RecordingRoom.LEAST_PART..RecordingRoom.PART_BYTES + rate })
                assertTrue("$least", least > spare)
            }
        }
        // Best, on a phone that moves them no faster than it was thought: it
        // ends by itself, as without this, and nothing is cut into crumbs.
        val (lasted, parts, least) = fill(spare + 5 * gb, 15_000_000, RecordingRoom.MOVED_A_SECOND, 40_000)
        assertTrue("$lasted", lasted in 5 * gb / 15_000_000..4000)
        assertTrue("$parts", parts.all { it >= RecordingRoom.LEAST_PART })
        assertTrue("$least", least > spare - 15_000_000)
    }

    @Test
    fun `with room on the phone no part is ended early`() {
        val spare = RecordingRoom.SPARE_BYTES
        assertEquals(RecordingRoom.Next.GO_ON, RecordingRoom.whenFull(spare + 20_000_000_000, 1_900_000_000, 15_000_000))
        assertFalse(RecordingRoom.tight(spare + 20_000_000_000, 1_900_000_000, 15_000_000))
        // Too little, but not yet worth a part; and nothing at all.
        assertEquals(RecordingRoom.Next.GO_ON, RecordingRoom.whenFull(spare + 1, RecordingRoom.LEAST_PART - 1, 1_000_000))
        assertEquals(RecordingRoom.Next.NEW_PART, RecordingRoom.whenFull(spare + 1, RecordingRoom.LEAST_PART, 1_000_000))
        assertEquals(RecordingRoom.Next.STOP, RecordingRoom.whenFull(spare, 1_000_000_000, 1_000_000))
    }

    @Test
    fun `a pretended phone has what is left beside the files that wait, and the real one is asked again after it`() {
        val dir = java.nio.file.Files.createTempDirectory("waiting").toFile()
        try {
            val real = PhoneStorage.free(dir)
            assertEquals(RecordingRoom.LEAST_PART, PhoneStorage.leastPart)
            PhoneStorage.pretend(1000, 40)
            assertEquals(1000, PhoneStorage.free(dir))
            assertEquals(40, PhoneStorage.leastPart)
            java.io.File(dir, "a").writeBytes(ByteArray(300))
            java.io.File(dir, "b").writeBytes(ByteArray(200))
            assertEquals(500, PhoneStorage.free(dir))
            PhoneStorage.pretend(null, null)
            assertTrue(real > 1000 && PhoneStorage.free(dir) > 1000)
            assertEquals(RecordingRoom.LEAST_PART, PhoneStorage.leastPart)
        } finally {
            PhoneStorage.pretend(null, null)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `what a photo can take at most, before it is taken`() {
        val little = 1024L * 1024
        // The same numbers as in camera_quality_test.dart: both sides count alike.
        assertEquals(1_382_400 + little, RecordingRoom.photoBytes(1280, 720))
        assertEquals(18_727_200 + little, RecordingRoom.photoBytes(4080, 3060))
        // The largest that is ever kept outside a vault.
        assertEquals(RecordingFormat.MAX_PHOTO + little, RecordingRoom.photoBytes(16320, 12240))
    }

    @Test
    fun `recording stops while the largest part still fits once more, and the time left says when`() {
        val spare = RecordingRoom.SPARE_BYTES
        assertFalse(RecordingRoom.mustStop(1000 + spare, 1000))
        assertTrue(RecordingRoom.mustStop(999 + spare, 1000))
        assertEquals(0, RecordingRoom.secondsLeft(spare, 0, 0, 10))
        assertEquals(Long.MAX_VALUE, RecordingRoom.secondsLeft(spare, 0, 0, 0))
        // The same numbers as in time_left_test.dart: both sides count alike.
        assertEquals(100, RecordingRoom.secondsLeft(spare + 200_000_000, 0, 0, 1_000_000))
        assertEquals(2000, RecordingRoom.secondsLeft(spare + 4_000_000_000, 0, 0, 1_000_000))
        assertEquals(7000, RecordingRoom.secondsLeft(spare + 9_000_000_000, 0, 0, 1_000_000))

        // Against writing it out, second by second.
        for (part in listOf(400L, 1000L)) for (free in listOf(0L, 100L, 999L, 5000L, 40_000L)) {
            for ((largest, current) in listOf(0L to 0L, 100L to 100L, part to 10L, part to part - 10, 300L to 50L)) {
                var f = free + spare
                var l = largest
                var c = current
                var t = 0L
                while (!RecordingRoom.mustStop(f, l)) {
                    f--
                    c++
                    if (c > part) c = 1
                    l = maxOf(l, c)
                    t++
                }
                val said = RecordingRoom.secondsLeft(free + spare, largest, current, 1, part)
                assertTrue("free $free, largest $largest, current $current of $part: said $said, was $t", said in t - 2..t)
            }
        }
    }

    @Test
    fun `a tap lands where the picture shows it`() {
        val sensor = Area(0, 0, 4000, 3000)
        fun centre(a: Area) = (a.left + a.right) / 2 to (a.top + a.bottom) / 2
        fun near(x: Int, y: Int, a: Area) {
            val (cx, cy) = centre(a)
            assertTrue("$cx,$cy is not $x,$y", Math.abs(cx - x) <= 1 && Math.abs(cy - y) <= 1)
        }
        val s43 = 4.0 / 3
        // The middle stays the middle, whatever the turn.
        for (o in listOf(0, 90, 180, 270)) for (m in listOf(false, true)) {
            near(2000, 1500, FocusArea.of(0.5, 0.5, sensor, s43, o, m))
        }
        // A back camera (90): the top of the upright picture is the
        // sensor's left, its right side the sensor's top.
        near(1000, 1500, FocusArea.of(0.5, 0.25, sensor, s43, 90, false))
        near(2000, 750, FocusArea.of(0.75, 0.5, sensor, s43, 90, false))
        // A front camera (270), shown mirrored: top is the sensor's right.
        near(3000, 1500, FocusArea.of(0.5, 0.25, sensor, s43, 270, true))
        near(2000, 750, FocusArea.of(0.75, 0.5, sensor, s43, 270, true))
        near(2000, 2250, FocusArea.of(0.75, 0.5, sensor, s43, 270, false))
        // 16:9 video shows only the sensor's middle band.
        near(2000, 1500 - 1125 + 1125 / 2, FocusArea.of(0.75, 0.5, sensor, 16.0 / 9, 90, false))
        // Zoomed in, the picture is that part of the sensor.
        val zoomed = Area(1000, 750, 3000, 2250)
        near(1500, 1500, FocusArea.of(0.5, 0.25, zoomed, s43, 90, false))
        // In a corner the area stays on the sensor, and whole.
        for ((x, y) in listOf(0.0 to 0.0, 1.0 to 1.0, -3.0 to 9.0)) {
            val a = FocusArea.of(x, y, zoomed, s43, 90, false)
            assertTrue("$a", a.left >= 1000 && a.top >= 750 && a.right <= 3000 && a.bottom <= 2250)
            assertEquals(180, a.width)
            assertEquals(180, a.height)
        }
    }

    @Test
    fun `zoom has a stop for each lens`() {
        val main = Lens(5.4, 7.2)
        val wide = Lens(2.2, 5.0)
        val tele = Lens(9.0, 4.0)
        assertEquals(listOf(0.6, 1.0, 3.0), Zoom.stops(main, listOf(wide, main, tele), 0.6, 20.0))
        assertEquals(listOf(1.0), Zoom.stops(main, listOf(main), 1.0, 8.0))
        assertEquals("a lens the phone doesn't let one reach", listOf(1.0, 3.0), Zoom.stops(main, listOf(wide, main, tele), 1.0, 8.0))
        assertEquals("a hair below the range", listOf(0.65, 1.0), Zoom.stops(main, listOf(wide, main), 0.65, 8.0))
    }

    @Test
    fun `lenses that are cameras of their own are offered where the open one lacks them`() {
        val main = Lens(5.4, 7.2)
        val wide = Lens(2.2, 5.0)
        assertEquals(0.6, Zoom.times(main, wide), 0.0)
        assertEquals(1.0, Zoom.times(main, main), 0.0)
        val lenses = listOf("0" to 1.0, "2" to 0.6, "3" to 3.0)
        // The usual one is open and changes to no other.
        assertEquals(listOf("2" to 0.6, "3" to 3.0), Zoom.others(lenses.drop(1), 1.0, listOf(1.0)))
        // It reaches the wide one by itself: that one isn't offered twice.
        assertEquals(listOf("3" to 3.0), Zoom.others(lenses.drop(1), 1.0, listOf(0.6, 1.0)))
        // The wide one is open: its own 1 is the usual one's 0.6.
        assertEquals(listOf("0" to 1.0, "3" to 3.0), Zoom.others(listOf(lenses[0], lenses[2]), 0.6, listOf(1.0)))
        assertEquals("two alike", listOf("3" to 3.0), Zoom.others(listOf("3" to 3.0, "4" to 3.0), 1.0, listOf(1.0)))
    }

    // Photos during a video.
    private val stills = listOf(4080 to 3072, 4000 to 2252, 3264 to 2448, 1920 to 1440, 1920 to 1080, 1280 to 720)
    private fun video(s: Pair<Int, Int>, fps: Int = 30, ten: Boolean = false) = VideoPlan(s.first, s.second, fps, ten, 8_000_000, ten)

    @Test
    fun `a photo during a video is asked for as large as photos are, then smaller`() {
        assertEquals(
            listOf(4080 to 3072, 1920 to 1080), // 4:3 no larger than 1080p there is none here
            Snapshots.sizes(PhotoLevel.STANDARD, stills, hd, video(hd)),
        )
        assertEquals(
            listOf(4080 to 3072, 1920 to 1440, 1920 to 1080),
            Snapshots.sizes(PhotoLevel.STANDARD, stills, uhd, video(hd)),
        )
        assertEquals("small ones stay small", 1920 to 1440, Snapshots.sizes(PhotoLevel.SMALL, stills, uhd, video(uhd))[0])
        assertEquals("its largest video isn't known", listOf(4080 to 3072, 1280 to 720), Snapshots.sizes(PhotoLevel.FULL, stills, null, video(sd)))
        assertEquals(emptyList<Pair<Int, Int>>(), Snapshots.sizes(PhotoLevel.FULL, emptyList(), uhd, video(sd)))
    }

    @Test
    fun `the largest photo the camera says it can do, in a stream of its own if that goes`() {
        val sizes = listOf(4080 to 3072, 1920 to 1440, 1920 to 1080)
        fun pick(v: VideoPlan, can: (Pair<Int, Int>, Boolean) -> Boolean?) = Snapshots.pick(sizes, v, can) { _, _ -> false }
        assertEquals(Snapshot(4080, 3072), pick(video(hd)) { _, _ -> true })
        assertEquals("one stream for the screen and the video", Snapshot(4080, 3072, shared = true), pick(video(hd)) { _, shared -> shared })
        assertEquals("before a smaller photo", Snapshot(4080, 3072, shared = true), pick(video(hd)) { s, shared -> shared || s.first < 2000 })
        assertEquals("never for 4K", Snapshot(1920, 1440), pick(video(uhd)) { s, shared -> shared || s.first < 2000 })
        assertEquals("nor for 10 bits", Snapshot(1920, 1440), pick(video(hd, ten = true)) { s, shared -> shared || s.first < 2000 })
        assertEquals("none", null, pick(video(hd)) { _, _ -> false })
    }

    @Test
    fun `a camera that can't be asked gets what Android's tables promise, and no more`() {
        val screen = 2400 to 1080
        fun can(p: Promise, v: VideoPlan, on: Pair<Int, Int> = screen) =
            Snapshots.pick(listOf(4080 to 3072, 1920 to 1440, 1920 to 1080), v, { _, _ -> null }) { s, shared ->
                Snapshots.promised(p, s, shared, v, uhd, on)
            }
        assertEquals(Snapshot(4080, 3072), can(Promise.FULL, video(hd)))
        assertEquals("the video is larger than the screen", Snapshot(1920, 1440), can(Promise.FULL, video(hd), on = 1600 to 720))
        assertEquals(Snapshot(1920, 1440), can(Promise.FULL, video(uhd)))
        assertEquals(Snapshot(1920, 1440), can(Promise.FULL, video(hd, ten = true)))
        assertEquals(Snapshot(1920, 1440), can(Promise.LIMITED, video(hd)))
        assertEquals(null, can(Promise.LEGACY, video(hd)))
        assertFalse(Snapshots.promised(Promise.LIMITED, 1920 to 1080, false, video(hd), null, screen))
    }
}
