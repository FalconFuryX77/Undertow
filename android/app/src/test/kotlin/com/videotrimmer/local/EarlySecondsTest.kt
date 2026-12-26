package com.videotrimmer.local

import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** The seconds before a video: how much stays, where it begins, and that the rest is wiped. */
class EarlySecondsTest {
    private val all = ArrayList<Sample>()

    /** [seconds] of 30 pictures a second, one a second standing on its own, and sound that arrives a little late. */
    private fun EarlySeconds.run(seconds: Int, from: Int = 0, size: Int = 100) {
        for (i in from * 30 until (from + seconds) * 30) {
            val us = i * 1_000_000L / 30
            put(Sample(true, i % 30 == 0, us, ByteArray(size) { 7 }, us / 1000))
            if (i % 2 == 0 && us >= 50_000) put(Sample(false, true, us - 50_000, ByteArray(10) { 7 }, us / 1000))
        }
    }

    private fun EarlySeconds.put(s: Sample) {
        all.add(s)
        add(s)
    }

    @Test
    fun `keeps what was asked for, and less than a second more`() {
        val e = EarlySeconds(5_000_000)
        for (s in 0 until 20) {
            e.run(1, from = s)
            if (s >= 6) assertTrue("${e.lengthUs}", e.lengthUs in 5_000_000L until 6_000_000L)
        }
        val kept = e.take()
        assertTrue(kept.first { it.video }.key)
        assertEquals(kept.first { it.video }.ptsUs, kept.minOf { it.ptsUs })
        assertEquals("in order", kept.filter { it.video }.map { it.ptsUs }.sorted(), kept.filter { it.video }.map { it.ptsUs })
        assertEquals("nothing left out", 0, kept.filter { it.video }.zipWithNext { a, b -> b.ptsUs - a.ptsUs }.count { it > 34_000 })
        assertTrue(kept.any { !it.video })
    }

    @Test
    fun `what falls out is wiped, and what is taken isn't`() {
        val e = EarlySeconds(2_000_000)
        e.run(10)
        val kept = e.take().toSet()
        for (s in all) assertTrue("at ${s.ptsUs}", s.data.all { it == (if (s in kept) 7 else 0).toByte() })
        assertEquals(0L, e.bytes)
        assertTrue(e.take().isEmpty())
    }

    @Test
    fun `thrown away, all of it is wiped`() {
        val e = EarlySeconds(5_000_000)
        e.run(4)
        assertTrue(e.bytes > 0)
        e.wipe()
        assertTrue(all.all { s -> s.data.all { it == 0.toByte() } })
        assertEquals(0L to 0L, e.bytes to e.lengthUs)
    }

    private val EarlySeconds.empty get() = bytes == 0L && lengthUs == 0L && take().isEmpty()
    private fun List<Sample>.wiped() = all { s -> s.data.all { it == 0.toByte() } }

    @Test
    fun `handed on in order, the first picture first, and each wiped once it is written`() {
        val e = EarlySeconds(2_000_000)
        e.run(4)
        var first: Sample? = null
        val written = ArrayList<Sample>()
        e.handOn({ first = it }) { s ->
            assertTrue("not wiped before", s.data.all { it == 7.toByte() })
            assertTrue("the one before is", written.wiped())
            written.add(s)
        }
        assertEquals(written.first { it.video }, first)
        assertTrue(first!!.key)
        assertEquals(all.filter { it.ptsUs >= first!!.ptsUs }, written)
        assertTrue(all.wiped() && e.empty)
    }

    @Test
    fun `sound that comes late, from before the first picture, is not for the video`() {
        val e = EarlySeconds(2_000_000)
        fun sound(us: Long) = Sample(false, true, us, ByteArray(4), 0)
        e.run(6)
        assertFalse("nothing has begun", e.tooOld(sound(0)))
        val first = e.take().first { it.video }
        assertTrue(first.ptsUs > 0)
        assertTrue(e.tooOld(sound(first.ptsUs - 1)))
        assertFalse(e.tooOld(sound(first.ptsUs)))
        assertFalse("a picture never is", e.tooOld(Sample(true, false, first.ptsUs - 1, ByteArray(4), 0)))
    }

    @Test
    fun `if writing them fails half way, what was not written is wiped, too`() {
        val e = EarlySeconds(2_000_000)
        e.run(4)
        var n = 0
        assertThrows(IOException::class.java) { e.handOn({}) { if (++n == 20) throw IOException("full") } }
        assertEquals(20, n)
        assertTrue(all.wiped() && e.empty)
    }

    @Test
    fun `and all of it if the video can't begin`() {
        val e = EarlySeconds(2_000_000)
        e.run(4)
        assertThrows(IOException::class.java) { e.handOn({ throw IOException("no file") }) { error("nothing is written") } }
        assertTrue(all.wiped() && e.empty)
        assertThrows("no picture", IllegalStateException::class.java) { e.handOn({}) {} }
    }

    @Test
    fun `never more than its share of memory, though that is less time`() {
        val e = EarlySeconds(5_000_000, maxBytes = 90 * 1000L)
        for (s in 0 until 12) {
            e.run(1, from = s, size = 1000)
            assertTrue("${e.bytes}", e.bytes <= 90 * 1000 + 31 * 1000)
        }
        assertTrue(e.lengthUs in 1_000_000L until 3_000_000L)
        assertTrue(e.take().first { it.video }.key)
    }

    @Test
    fun `begins with a picture that stands on its own, even at once`() {
        val e = EarlySeconds(5_000_000)
        e.put(Sample(false, true, 1000, ByteArray(10) { 7 }, 0))
        assertTrue("sound alone is no video", e.take().isEmpty())
        e.put(Sample(false, true, 2000, ByteArray(10) { 7 }, 0))
        e.put(Sample(true, true, 5000, ByteArray(10) { 7 }, 5))
        e.put(Sample(false, true, 6000, ByteArray(10) { 7 }, 6))
        assertEquals(listOf(5000L, 6000L), e.take().map { it.ptsUs })
        // Sound takes longer to arrive: this was recorded before the picture.
        e.put(Sample(true, true, 9000, ByteArray(10) { 7 }, 9))
        val late = Sample(false, true, 8000, ByteArray(10) { 7 }, 10)
        e.put(late)
        assertEquals(listOf(9000L), e.take().map { it.ptsUs })
        assertTrue("and it is wiped", late.data.all { it == 0.toByte() })
    }

    @Test
    fun `two seconds of the largest, five of the others, and a quarter of the app's memory at most`() {
        assertEquals(2_000_000L, EarlySeconds.usFor(VideoLevel.BEST))
        for (l in VideoLevel.entries - VideoLevel.BEST) assertEquals(5_000_000L, EarlySeconds.usFor(l))
        assertEquals(EarlySeconds.MAX_BYTES, EarlySeconds.bytesFor(1L shl 30))
        assertEquals(48L shl 20, EarlySeconds.bytesFor(192L shl 20))
    }
}
