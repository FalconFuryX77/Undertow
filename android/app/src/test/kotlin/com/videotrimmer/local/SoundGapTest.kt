package com.videotrimmer.local

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.file.Files
import java.security.MessageDigest
import kotlin.math.abs

/**
 * Sound that the microphone or its encoder left out: what comes after it is
 * heard with its own picture in the exported video, and a video without such
 * a gap stays the very file it was.
 */
class SoundGapTest {
    private val dir: File = Files.createTempDirectory("gap").toFile()
    private val keys = RecordingFormat.newVaultKeyPair()
    private var made = 0

    /** A frame of sound at 48 kHz, in microseconds. */
    private val frame = 1024e6 / 48000

    private class S(val video: Boolean, val us: Long)

    private fun track(id: Int, kind: Int, mime: String, a: Int, b: Int, vararg csd: ByteArray): ByteArray {
        val m = mime.toByteArray()
        val out = ByteArrayOutputStream()
        out.write(
            ByteBuffer.allocate(5 + m.size + 11).put(RecordingFormat.REC_TRACK.toByte()).put(id.toByte()).put(kind.toByte())
                .putShort(m.size.toShort()).put(m).putInt(a).putInt(b).putShort(0).put(csd.size.toByte()).array(),
        )
        for (c in csd) out.write(ByteBuffer.allocate(4 + c.size).putInt(c.size).put(c).array())
        return out.toByteArray()
    }

    private fun hex(s: String) = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    private fun prologue(part: Int): ByteArray {
        val b = ByteArrayOutputStream()
        b.write(ByteBuffer.allocate(9).put(RecordingFormat.REC_START.toByte()).putLong(0).array())
        if (part > 1) b.write(ByteBuffer.allocate(3).put(RecordingFormat.REC_VIDEO_PART.toByte()).putShort(part.toShort()).array())
        // The video's from x264; any will do.
        b.write(
            track(
                1, 2, "video/avc", 1280, 720,
                hex("000000016764001facd9405005bb011000000300100000030320f183196000000001"), hex("0000000168ebe3cb22c0"),
            ),
        )
        b.write(track(2, 1, "audio/mp4a-latm", 48000, 2, byteArrayOf(0x11, 0x90.toByte())))
        return b.toByteArray()
    }

    private val start = 43_758_680_550L // the phone's clock, as the recorder writes it

    /** [n] pictures, 30 a second. */
    private fun pictures(n: Int) = List(n) { start + 10_000 + it * 100_000L / 3 }

    /** The times of [n] frames of sound; [late]: by how much the i-th comes later than if none were missing. */
    private fun sound(n: Int, late: (Int) -> Long = { 0 }) = List(n) { start + (it * frame).toLong() + late(it) }

    /** Written as the recorder does it, each frame of sound at the time [written]; cut at the pictures [cuts]. */
    private fun record(pictures: List<Long>, sound: List<Long>, written: List<Long>, cuts: Set<Int> = emptySet()): List<File> {
        val w = PartWriter(keys.first, { File(dir, "${made++}.bin") }, {}, prologue = ::prologue)
        val all = pictures.map { S(true, it) to it } + sound.zip(written) { s, at -> S(false, s) to at }
        var picture = 0
        var sounds = 0
        for ((s, _) in all.sortedBy { it.second }) {
            if (s.video && picture in cuts) w.nextPart()
            val key = !s.video || picture == 0 || picture in cuts
            if (s.video) picture++
            val n = if (s.video) picture else 1000 + sounds++
            val data = ByteArray(20 + n % 7) { (n * 31 + it).toByte() }
            w.record(
                ByteBuffer.allocate(15).put(RecordingFormat.REC_SAMPLE.toByte()).put(if (s.video) 1 else 2).put(if (key) 1 else 0)
                    .putLong(s.us).putInt(data.size).array(),
                data,
            )
        }
        w.finish()
        return w.files
    }

    private fun mp4(f: File): ByteArray {
        val out = ByteArrayOutputStream()
        Mp4Exporter.open(f, keys.first, keys.second)!!.use { e ->
            while (true) out.write(e.read(100_000).also { if (it.isEmpty()) return@use })
        }
        return out.toByteArray()
    }

    /** When each sample of the track [kind] is shown or heard, in microseconds from the file's start, as a player reads it. */
    private fun times(mp4: ByteArray, kind: String): List<Double> {
        val b = ByteBuffer.wrap(mp4)
        fun find(type: String, from: Int, to: Int): Sequence<IntRange> = sequence {
            var at = from
            while (at + 8 <= to) {
                val size = b.getInt(at)
                if (size == 1) return@sequence // mdat, the last one
                if (String(mp4, at + 4, 4) == type) yield(at + 8 until at + size)
                at += size
            }
        }
        fun one(within: IntRange, vararg path: String) = path.fold(within) { r, type -> find(type, r.first, r.last + 1).first() }
        val moov = one(mp4.indices, "moov")
        val trak = find("trak", moov.first, moov.last + 1).first { String(mp4, one(it, "mdia", "hdlr").first + 8, 4) == kind }
        val scale = b.getInt(one(trak, "mdia", "mdhd").first + 12)
        val elst = one(trak, "edts", "elst").first
        val waits = b.getInt(elst + 12) == -1
        var at = if (waits) b.getInt(elst + 8) * 1000.0 else 0.0
        val begins = at
        val stts = one(trak, "mdia", "minf", "stbl", "stts").first
        return buildList {
            for (i in 0 until b.getInt(stts + 4)) repeat(b.getInt(stts + 8 + 8 * i)) {
                add(at)
                at += b.getInt(stts + 12 + 8 * i) * 1e6 / scale
            }
            // Else a player stops before the end.
            val lasts = (at - begins) / 1000
            assertEquals("$kind: its length", lasts, b.getInt(one(trak, "mdia", "mdhd").first + 16) * 1000.0 / scale, 0.1)
            assertEquals("$kind: how much of it is played", lasts, b.getInt(elst + if (waits) 20 else 8).toDouble(), 1.1)
        }
    }

    /**
     * How much later than with its picture each frame of sound is heard in
     * the video made of [f], in milliseconds: less than nothing, too early.
     */
    private fun off(f: File): List<Double> {
        val scan = MediaScan.scan(f, keys.first, keys.second)!!
        fun of(track: Int) = scan.samplePts.indices.filter { it < scan.count && scan.sampleTrack[it].toInt() == track }.map { scan.samplePts[it] }
        val (pictures, sound) = of(1) to of(2)
        val file = mp4(f)
        val v = times(file, "vide")
        val a = times(file, "soun")
        assertEquals("no picture is left out", pictures.size, v.size)
        assertEquals("no sound is left out", sound.size, a.size)
        for (i in v.indices) assertEquals("the pictures", (pictures[i] - pictures[0]) / 1000.0, (v[i] - v[0]) / 1000, 0.1)
        return a.indices.map { ((a[it] - v[0]) - (sound[it] - pictures[0])) / 1000 }
    }

    /** No sound is heard more than [early] or [late] milliseconds beside its picture. */
    private fun assertInStep(off: List<Double>, early: Double = 1.1, late: Double = 1.1) {
        val (first, last) = off.min() to off.max()
        assertTrue("sample ${off.indexOf(first)} of ${off.size} is heard ${-first} ms too early", -first <= early)
        assertTrue("sample ${off.indexOf(last)} of ${off.size} is heard $last ms too late", last <= late)
    }

    /** Ten seconds, the bytes in the same order whatever is [late]. */
    private fun video(late: (Int) -> Long) = record(pictures(300), sound(460, late), sound(460)).single()

    private fun sha(b: ByteArray) = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }

    /** Of [video] without a gap, made by the code that did not look at the sound's times at all. */
    private val before = "98bdeae1524700aae4a55818e9c3eab15e1c17e6e96c88fea961ec29488ca471"

    @Test
    fun `without a gap it is the very file that it was`() {
        assertEquals("steady", before, sha(mp4(video { 0 })))
        // A clock that is read anew for each block is never quite steady.
        assertEquals("up to 15 ms off, now early, now late", before, sha(mp4(video { if (it == 0) 0 else (it / 2 * 7919L) % 30_000 - 15_000 })))
        assertEquals("the first block's time 30 ms too early", before, sha(mp4(video { if (it < 2) 0 else 30_000 })))
    }

    @Test
    fun `a time that is late and comes back is no gap`() {
        // Seen on an emulator: after a moment that was too much for it, a few blocks 94 ms late.
        assertEquals(before, sha(mp4(video { if (it in 200 until 206) 94_000 else 0 })))
        // With a gap in the same place, the sound comes later by the gap only.
        val off = off(video { if (it < 200) 0 else if (it < 206) 137_000 else 43_000 })
        assertInStep(off.take(200) + off.drop(206))
    }

    @Test
    fun `after a gap in the middle the sound is with its picture again`() {
        assertInStep(off(video { if (it < 230) 0 else 700_000 }))
    }

    @Test
    fun `one block that the encoder did not take is such a gap`() {
        assertInStep(off(video { if (it < 230) 0 else (2 * frame).toLong() }))
    }

    @Test
    fun `several gaps, close together, and one just before the end`() {
        val gaps = mapOf(40 to 50_000L, 41 to 43_000L, 45 to 2_300_000L, 200 to 120_000L, 207 to 60_000L, 458 to 80_000L)
        assertInStep(off(video { i -> gaps.filterKeys { it <= i }.values.sum() }))
    }

    @Test
    fun `many that are too small for a gap do not add up`() {
        assertInStep(off(video { it / 20 * 12_000L }), early = 35.1)
        // A microphone that is a little slower than the phone's clock.
        assertInStep(off(video { it * 800L }), early = 35.1)
    }

    @Test
    fun `a gap across the cut between two parts, and one just after it`() {
        // As measured: at a cut the sound still to come is up to 400 ms older than the picture.
        for ((from, name) in listOf(4_500_000L to "all that is before the gap in part 1", 4_800_000L to "some of it in part 2")) {
            val sound = sound(460).filter { it - start !in from until 5_300_000 }
            val parts = record(pictures(300), sound, sound.map { it + 400_000 }, setOf(150))
            assertEquals(2, parts.size)
            val off = parts.map { off(it) }
            assertEquals("$name: every frame is there", sound.size, off.sumOf { it.size })
            off.forEach { assertInStep(it) }
        }
    }

    @Test
    fun `what the frames hold is not touched`() {
        val whole = mp4(video { 0 })
        val gap = mp4(video { if (it < 230) 0 else 700_000 })
        val media = MediaScan.scan(video { 0 }, keys.first, keys.second)!!.payloadBytes.toInt()
        assertArrayEquals(whole.copyOfRange(whole.size - media, whole.size), gap.copyOfRange(gap.size - media, gap.size))
    }
}
