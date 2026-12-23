package com.videotrimmer.local

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.file.Files

/**
 * The M4A made of a video's own AAC frames ("Save only the audio"): the
 * frames come out untouched, and the file lasts as long as the sound did in
 * the video, also when a frame is not 1024 samples or the sound has a gap.
 */
class SoundCopyTest {
    private val dir: File = Files.createTempDirectory("sound").toFile()
    private val keys = RecordingFormat.newVaultKeyPair()

    private fun frame(i: Int) = ByteArray(20 + i % 7) { (i * 31 + it).toByte() }

    /** Staged as PreviewMaker's StagingMuxer does it: one AAC track. */
    private fun staged(rate: Int, times: List<Long>): File {
        val f = File(dir, "${System.nanoTime()}.bin")
        val w = SegmentWriter(f, keys.first)
        val mime = "audio/mp4a-latm".toByteArray()
        val csd = byteArrayOf(0x11, 0x90.toByte())
        w.pending.write(ByteBuffer.allocate(9).put(RecordingFormat.REC_START.toByte()).putLong(0).array())
        w.pending.write(
            ByteBuffer.allocate(5 + mime.size + 11 + 4 + csd.size)
                .put(RecordingFormat.REC_TRACK.toByte()).put(2).put(1).putShort(mime.size.toShort()).put(mime)
                .putInt(rate).putInt(2).putShort(0).put(1).putInt(csd.size).put(csd).array(),
        )
        times.forEachIndexed { i, t ->
            val d = frame(i)
            w.pending.write(
                ByteBuffer.allocate(15 + d.size).put(RecordingFormat.REC_SAMPLE.toByte()).put(2).put(1)
                    .putLong(t).putInt(d.size).put(d).array(),
            )
            if (i % 50 == 49) w.flush()
        }
        w.finish()
        return f
    }

    private fun mp4(f: File, audioTimes: Boolean): ByteArray {
        val out = ByteArrayOutputStream()
        Mp4Exporter.open(f, keys.first, keys.second, audioTimes)!!.use { e ->
            while (true) out.write(e.read(1000).also { if (it.isEmpty()) return@use })
        }
        return out.toByteArray()
    }

    /** The sound's length in seconds, as the file's `mdhd` says it. */
    private fun seconds(mp4: ByteArray): Double {
        val at = String(mp4, Charsets.ISO_8859_1).indexOf("mdhd")
        val b = ByteBuffer.wrap(mp4, at + 4 + 12, 8)
        val scale = b.int
        return b.int.toDouble() / scale
    }

    /** Frame times as a parser hands them out: whole microseconds. */
    private fun steady(n: Int, samples: Int, rate: Int) = List(n) { it.toLong() * samples * 1_000_000 / rate }

    @Test
    fun `HE-AAC, whose frames last 2048 samples, keeps its length`() {
        assertEquals(200 * 2048 / 48000.0, seconds(mp4(staged(48000, steady(200, 2048, 48000)), audioTimes = true)), 0.001)
    }

    @Test
    fun `a gap in the sound stays a gap`() {
        val t = steady(100, 1024, 44100)
        val gap = t.mapIndexed { i, x -> if (i < 50) x else x + 3_000_000 }
        assertEquals(100 * 1024 / 44100.0 + 3, seconds(mp4(staged(44100, gap), audioTimes = true)), 0.001)
    }

    @Test
    fun `plain AAC gives the very file the camera's writer makes`() {
        for (rate in listOf(48000, 44100, 22050, 16000)) {
            val f = staged(rate, steady(300, 1024, rate))
            assertArrayEquals("$rate Hz", mp4(f, audioTimes = false), mp4(f, audioTimes = true))
        }
    }

    @Test
    fun `the frames come out as they went in`() {
        val out = mp4(staged(48000, steady(120, 1024, 48000)), audioTimes = true)
        val frames = ByteArrayOutputStream().also { o -> repeat(120) { o.write(frame(it)) } }.toByteArray()
        assertArrayEquals(frames, out.copyOfRange(out.size - frames.size, out.size))
    }
}
