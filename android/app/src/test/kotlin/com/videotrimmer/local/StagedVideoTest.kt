package com.videotrimmer.local

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.random.Random

/**
 * Long recordings: cut into parts, none too large, no picture missing, each
 * playable on its own; and a storage that is slow, or fails. H.265 in the
 * MP4, checked against what ffmpeg writes for the same stream. Raw photos.
 */
class StagedVideoTest {
    private val dir: File = Files.createTempDirectory("parts").toFile()
    private val keys = RecordingFormat.newVaultKeyPair()
    private var made = 0

    private fun hex(s: String) = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    private fun track(mime: String, vararg csd: ByteArray): ByteArray {
        val m = mime.toByteArray()
        val out = ByteArrayOutputStream()
        out.write(
            ByteBuffer.allocate(5 + m.size + 11).put(RecordingFormat.REC_TRACK.toByte()).put(1).put(2)
                .putShort(m.size.toShort()).put(m).putInt(1280).putInt(720).putShort(90).put(csd.size.toByte()).array(),
        )
        for (c in csd) out.write(ByteBuffer.allocate(4 + c.size).putInt(c.size).put(c).array())
        return out.toByteArray()
    }

    // From x264; any will do.
    private val avc = track(
        "video/avc",
        hex("000000016764001facd9405005bb011000000300100000030320f183196000000001"),
        hex("0000000168ebe3cb22c0"),
    )

    private fun prologue(part: Int): ByteArray {
        val b = ByteArrayOutputStream()
        b.write(ByteBuffer.allocate(9).put(RecordingFormat.REC_START.toByte()).putLong(0).array())
        if (part > 1) b.write(ByteBuffer.allocate(3).put(RecordingFormat.REC_VIDEO_PART.toByte()).putShort(part.toShort()).array())
        b.write(avc)
        return b.toByteArray()
    }

    private fun picture(i: Int) = Random(i).nextBytes(900 + i % 300)

    private fun head(i: Int, size: Int, key: Boolean): ByteArray = ByteBuffer.allocate(15)
        .put(RecordingFormat.REC_SAMPLE.toByte()).put(1).put(if (key) 1 else 0).putLong(i * 33_333L).putInt(size).array()

    private fun scan(f: File) = MediaScan.scan(f, keys.first, keys.second)!!

    /** The pictures in the MP4 made of [f], as they lie in it. */
    private fun media(f: File): ByteArray {
        val out = ByteArrayOutputStream()
        Mp4Exporter.open(f, keys.first, keys.second)!!.use { e ->
            while (true) out.write(e.read(70_000).also { if (it.isEmpty()) return@use })
            assertEquals(e.length, out.size().toLong())
        }
        val all = out.toByteArray()
        val s = scan(f)
        return all.copyOfRange(all.size - s.payloadBytes.toInt(), all.size)
    }

    private fun file() = File(dir, "${made++}.bin")

    @Test
    fun `a long recording is cut into parts at key frames, and no picture is lost`() {
        val limit = 200_000L
        val writing = ArrayList<List<File>>()
        val w = PartWriter(keys.first, ::file, { synchronized(writing) { writing.add(it) } }, partBytes = limit,
            segmentBytes = 10_000, prologue = ::prologue)
        val all = ByteArrayOutputStream()
        for (i in 0 until 1000) {
            val key = i % 30 == 0
            if (key && w.full) w.nextPart()
            val p = picture(i)
            all.write(p)
            w.record(head(i, p.size, key), p)
        }
        w.finish()

        assertTrue("${w.files.size} parts", w.files.size in 4..7)
        val got = ByteArrayOutputStream()
        for ((n, f) in w.files.withIndex()) {
            val s = scan(f)
            assertEquals(n + 1, s.part)
            assertTrue(s.complete)
            assertTrue("each can be played from its first picture", s.sampleSync[0])
            // It is cut at the first key frame after it is full: 30 pictures at most.
            assertTrue("${f.length()}", f.length() < limit + 30 * 1300)
            got.write(media(f))
        }
        assertArrayEquals(all.toByteArray(), got.toByteArray())
        assertTrue(w.largest in limit..limit + 30 * 1300)
        assertEquals("while a part is being finished, it and the next are spoken for", 2, writing[1].size)
        assertEquals(listOf(w.files.last()), writing.last())
    }

    @Test
    fun `slow storage - what waits is bounded, nothing is lost, and the delay is told`() {
        var most = 0L
        val w = PartWriter(keys.first, ::file, {}, queueBytes = 50_000, segmentBytes = 10_000, open = { f, k ->
            Thread.sleep(300)
            SegmentWriter(f, k)
        }, prologue = ::prologue)
        val all = ByteArrayOutputStream()
        val slow = CountDownLatch(1)
        for (i in 0 until 400) {
            if (i == 100) w.nextPart() // its opening takes 300 ms
            val p = picture(i)
            all.write(p)
            w.record(head(i, p.size, i == 0 || i == 100), p)
            most = maxOf(most, w.waiting)
        }
        slow.countDown()
        w.finish()
        assertTrue("$most waited", most in 30_000..60_000)
        assertTrue("${w.stalledMs} ms", w.stalledMs in 100..2000)
        assertArrayEquals(all.toByteArray(), media(w.files[0]) + media(w.files[1]))
    }

    @Test
    fun `storage that fails ends the recording with its reason, and what was written stays readable`() {
        var opened = 0
        val w = PartWriter(keys.first, ::file, {}, queueBytes = 50_000, segmentBytes = 10_000, open = { f, k ->
            if (opened++ == 1) throw IOException("no space left")
            SegmentWriter(f, k)
        }, prologue = ::prologue)
        var said: Throwable? = null
        val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(20)
        var i = 0
        while (said == null && System.nanoTime() < until) {
            try {
                if (i == 50) w.nextPart()
                val p = picture(i)
                w.record(head(i, p.size, i == 0 || i == 50), p)
                i++
            } catch (e: Throwable) {
                said = e
            }
        }
        assertEquals("no space left", said?.message)
        try {
            w.finish()
            fail("it said nothing at the end")
        } catch (e: IOException) {
            assertEquals("no space left", e.message)
        }
        val s = scan(w.files[0])
        assertEquals(50, s.count)
        assertTrue(s.complete)
    }

    // ffmpeg's own hvcC for two x265 streams: 8 bits, and 10 bits HLG.
    private val vps8 = "40010c01ffff01600000030090000003000003005d928090"
    private val sps8 = "42010101600000030090000003000003005da00280802d16592a4932bc05a020000003002000000303c1"
    private val pps = "4401c172b46240"
    private val vps10 = "40010c01ffff022000000300900000030000030078928090"
    private val sps10 = "420101022000000300900000030000030078a003c08010e4d964a924caf016a122412080000003008000000f04"

    private fun expected(head: String, vps: String, sps: String): ByteArray {
        fun arr(type: Int, nal: String) = "%02x0001%04x".format(0x80 or type, nal.length / 2) + nal
        return hex(head + "03" + arr(32, vps) + arr(33, sps) + arr(34, pps))
    }

    @Test
    fun `the H265 header says what ffmpeg says of the same stream`() {
        assertArrayEquals(
            expected("0101600000009000000000005df000fcfdf8f800000f", vps8, sps8),
            Mp4Writer.hevcConfig(listOf(vps8, sps8, pps).map(::hex)),
        )
        assertArrayEquals(
            expected("01022000000090000000000078f000fcfdfafa00000f", vps10, sps10),
            Mp4Writer.hevcConfig(listOf(vps10, sps10, pps).map(::hex)),
        )
    }

    @Test
    fun `an H265 recording becomes an hvc1 file with its colours`() {
        val f = file()
        val w = SegmentWriter(f, keys.first)
        w.pending.write(ByteBuffer.allocate(9).put(RecordingFormat.REC_START.toByte()).putLong(0).array())
        // As Android's encoders give them: all three in one buffer.
        w.pending.write(track("video/hevc", listOf(vps10, sps10, pps).map { hex("00000001$it") }.reduce { a, b -> a + b }))
        w.pending.write(byteArrayOf(RecordingFormat.REC_COLOR.toByte(), 1, 9, 18, 9, 0))
        for (i in 0 until 3) {
            val p = picture(i)
            w.pending.write(head(i, p.size, i == 0))
            w.pending.write(p)
        }
        w.finish()
        assertArrayEquals(picture(0) + picture(1) + picture(2), media(f))
        val all = ByteArrayOutputStream()
        Mp4Exporter.open(f, keys.first, keys.second)!!.use { all.write(it.read(1 shl 20)) }
        val text = String(all.toByteArray(), Charsets.ISO_8859_1)
        assertTrue("hvc1" in text && "hvcC" in text)
        assertFalse("avc1" in text)
        val colr = text.indexOf("colrnclx")
        assertArrayEquals(byteArrayOf(0, 9, 0, 18, 0, 9, 0), all.toByteArray().copyOfRange(colr + 8, colr + 15))
    }

    @Test
    fun `a photo that waits comes out as it went in, and one too large is refused`() {
        val f = RecordingFormat.newFile(dir)
        assertTrue("its name says nothing: ${f.name}", Regex("[0-9a-f]{24}\\.bin").matches(f.name))
        val jpeg = Random(5).nextBytes(2 * RecordingFormat.PHOTO_PART + 321)
        StagedPhoto.write(f, keys.first, jpeg, 1234567890123)
        val (takenAt, back) = RecordingReader.openPhoto(f, keys.first, keys.second)!!
        assertEquals(1234567890123, takenAt)
        assertArrayEquals(jpeg, back)

        // The reader takes none this large: better refused than lost later.
        val large = RecordingFormat.newFile(dir)
        try {
            StagedPhoto.write(large, keys.first, ByteArray(RecordingFormat.MAX_PHOTO + 1), 1)
            fail("a photo larger than the reader takes")
        } catch (_: IllegalArgumentException) {
        }
        assertFalse(large.exists())
    }

    @Test
    fun `a raw photo comes out as it went in, whatever the pieces`() {
        for (size in listOf(1, RecordingFormat.PHOTO_PART, 2 * RecordingFormat.PHOTO_PART + 12345)) {
            val data = Random(size).nextBytes(size)
            val f = file()
            val w = RawWriter(f, keys.first, 1234567890123)
            w.write(data[0].toInt())
            var at = 1
            while (at < size) {
                val n = minOf(size - at, 777_777)
                w.write(data, at, n)
                at += n
            }
            w.finish()
            assertEquals(RecordingReader.Kind.RAW, RecordingReader.probe(f, keys.first, keys.second))
            RawExporter.open(f, keys.first, keys.second)!!.use { e ->
                assertEquals(size.toLong(), e.length)
                assertEquals(1234567890123, e.takenAtMs)
                val out = ByteArrayOutputStream()
                while (true) {
                    val p = e.read(300_000)
                    if (p.isEmpty()) break
                    out.write(p)
                }
                assertArrayEquals(data, out.toByteArray())
            }
            val other = RecordingFormat.newVaultKeyPair()
            assertNull("another vault's", RawExporter.open(f, other.first, other.second))
        }
    }

    @Test
    fun `half a raw photo is not taken for a whole one`() {
        val f = file()
        val w = RawWriter(f, keys.first, 1)
        w.write(Random(1).nextBytes(3 * RecordingFormat.PHOTO_PART))
        assertNull("not finished", RawExporter.open(f, keys.first, keys.second))
        w.finish()
        assertNotNull(RawExporter.open(f, keys.first, keys.second)?.also { it.close() })
        f.outputStream().channel.use { } // emptied
        assertNull(RawExporter.open(f, keys.first, keys.second))
    }

    @Test
    fun `a raw photo given up is never whole`() {
        val f = file()
        val w = RawWriter(f, keys.first, 1)
        w.write(Random(1).nextBytes(2 * RecordingFormat.PHOTO_PART))
        w.abandon()
        assertNull(RawExporter.open(f, keys.first, keys.second))
        assertTrue("and it can be deleted at once", f.delete())
    }

    @Test
    fun `a recording that is slow to end keeps its files in use, though the next has begun`() {
        val inUse = FilesInUse()
        val (a1, a2, b1) = List(3) { file() }
        val first = inUse.writer()
        val second = inUse.writer()
        first(listOf(a1))
        first(listOf(a1, a2)) // from part to part
        first(listOf(a2))
        second(listOf(b1))
        assertEquals(setOf(a2, b1), inUse.files.toSet())
        first(emptyList())
        assertEquals(listOf(b1), inUse.files)
        second(emptyList())
        assertEquals(emptyList<File>(), inUse.files)
    }
}
