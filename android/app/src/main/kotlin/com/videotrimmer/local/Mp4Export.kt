package com.videotrimmer.local

import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.File
import java.nio.ByteBuffer

/**
 * Turns a staged camera video (encrypted records, see [RecordingFormat]) into
 * an MP4 file *as a stream*, so a video of any length moves into the vault
 * without ever existing in the clear, in memory as a whole or on disk.
 *
 * Pass 1 ([scan]) decrypts the file once and keeps only the sample table
 * (sizes, times, sync flags). That fixes every offset, so the complete
 * header (`ftyp` + `moov`, with the index first, "fast start") is written
 * before any media. Pass 2 ([Mp4Exporter.read]) decrypts the file again and
 * hands out the samples in the order they were recorded, as the `mdat` body.
 * Every segment is authenticated on both passes, and pass 2 must find the
 * same samples as pass 1 or the export fails.
 *
 * Like a phone camera's own videos, the MP4 records when it was made (the
 * recording's start), where (if the place was known) and the phone's make
 * and model.
 */
class MediaTrack(
    val id: Int,
    val kind: Int, // 1 audio, 2 video
    val mime: String,
    val a: Int, // sample rate, or width
    val b: Int, // channels, or height
    val rotation: Int,
    val csd: List<ByteArray>,
) {
    val isVideo: Boolean get() = kind == 2
    val isHevc: Boolean get() = mime == "video/hevc"

    /** Primaries, transfer, matrix, full range (1 or 0), if the recording says. */
    var color: ByteArray? = null
}

/** What a staged file becomes in the vault, handed out piece by piece. */
interface StagedExport : Closeable {
    /** All of it, in bytes. */
    val length: Long

    /** Up to [max] more bytes; empty once all [length] bytes were read. */
    fun read(max: Int): ByteArray
}

/** The sample table of one staged video, from [MediaScan.scan]. */
class MediaScan(
    val startedAtMs: Long,
    /** Latitude, longitude, altitude (NaN if unknown), or null. */
    val place: DoubleArray?,
    val tracks: List<MediaTrack>,
    val sampleTrack: ByteArray,
    val sampleSize: IntArray,
    val samplePts: LongArray,
    val sampleSync: BooleanArray,
    val count: Int,
    /** False if the recording was cut short (phone died) or damaged. */
    val complete: Boolean,
    /** Which part of a long recording it is: 1 for the first, or the only one. */
    val part: Int = 1,
    /** So much of the sound is missing, in microseconds. */
    val missingUs: Long = 0,
) {
    val payloadBytes: Long get() {
        var n = 0L
        for (i in 0 until count) n += sampleSize[i]
        return n
    }

    val durationMs: Long get() {
        if (count == 0) return 0
        var lo = Long.MAX_VALUE
        var hi = Long.MIN_VALUE
        for (i in 0 until count) {
            lo = minOf(lo, samplePts[i])
            hi = maxOf(hi, samplePts[i])
        }
        return (hi - lo) / 1000
    }

    companion object {
        /**
         * Reads the sample table of [file]. Null if it isn't this vault's,
         * or isn't a video.
         */
        fun scan(file: File, publicKey: ByteArray?, privateKey: ByteArray): MediaScan? {
            val reader = SegmentReader.open(file, publicKey, privateKey) ?: return null
            reader.use { r ->
                var startedAt = 0L
                var place: DoubleArray? = null
                var part = 1
                var missingUs = 0L
                val tracks = LinkedHashMap<Int, MediaTrack>()
                var cap = 4096
                var track = ByteArray(cap)
                var size = IntArray(cap)
                var pts = LongArray(cap)
                var sync = BooleanArray(cap)
                var n = 0
                var ended = false
                var video = false
                outer@ while (!ended) {
                    val seg = r.next() ?: break
                    val b = ByteBuffer.wrap(seg)
                    try {
                        while (b.hasRemaining()) {
                            when (b.get().toInt() and 0xff) {
                                RecordingFormat.REC_START -> {
                                    startedAt = b.long
                                    video = true
                                }
                                RecordingFormat.REC_PLACE -> {
                                    place = doubleArrayOf(b.double, b.double, b.double)
                                    b.float
                                }
                                RecordingFormat.REC_VIDEO_PART -> part = b.short.toInt() and 0xffff
                                RecordingFormat.REC_COLOR -> {
                                    val t = tracks[b.get().toInt() and 0xff] ?: break@outer
                                    t.color = ByteArray(4).also { b.get(it) }
                                }
                                RecordingFormat.REC_TRACK -> {
                                    val t = readTrack(b)
                                    if (tracks.containsKey(t.id)) break@outer
                                    tracks[t.id] = t
                                    video = true
                                }
                                RecordingFormat.REC_SAMPLE -> {
                                    val id = b.get().toInt() and 0xff
                                    val flags = b.get().toInt()
                                    val time = b.long
                                    val len = b.int
                                    if (len < 0 || len > b.remaining() || !tracks.containsKey(id)) break@outer
                                    b.position(b.position() + len)
                                    if (n == cap) {
                                        cap *= 2
                                        track = track.copyOf(cap)
                                        size = size.copyOf(cap)
                                        pts = pts.copyOf(cap)
                                        sync = sync.copyOf(cap)
                                    }
                                    track[n] = id.toByte()
                                    size[n] = len
                                    pts[n] = time
                                    sync[n] = flags and 1 != 0
                                    n++
                                }
                                RecordingFormat.REC_LOST -> missingUs += b.long
                                RecordingFormat.REC_END -> {
                                    ended = true
                                    break
                                }
                                else -> break@outer
                            }
                        }
                    } catch (_: Exception) {
                        // A record cut short: keep what came before it.
                        break
                    } finally {
                        seg.fill(0)
                    }
                }
                if (!video) return null
                return MediaScan(startedAt, place, tracks.values.toList(), track, size, pts, sync, n, r.finalSeen && ended, part, missingUs)
            }
        }

        private fun readTrack(b: ByteBuffer): MediaTrack {
            val id = b.get().toInt() and 0xff
            val kind = b.get().toInt()
            val mime = String(ByteArray(b.short.toInt() and 0xffff).also { b.get(it) })
            val x = b.int
            val y = b.int
            val rotation = b.short.toInt() and 0xffff
            val count = b.get().toInt() and 0xff
            val csd = ArrayList<ByteArray>()
            repeat(count) {
                val len = b.int
                require(len in 0..65536)
                csd.add(ByteArray(len).also { b.get(it) })
            }
            return MediaTrack(id, kind, mime, x, y, rotation, csd)
        }
    }
}

/**
 * Streams the MP4 for one staged video: [length] bytes in all, handed out
 * by [read]. Not thread-safe.
 */
class Mp4Exporter private constructor(
    private val file: File,
    private val publicKey: ByteArray?,
    private val privateKey: ByteArray,
    val scan: MediaScan,
    audioTimes: Boolean,
) : StagedExport {
    private val header: ByteArray
    override val length: Long
    private var headerAt = 0
    private var reader: SegmentReader? = null
    private var sample = 0
    private var pendingSeg: ByteBuffer? = null
    private var current: ByteArray? = null
    private var currentAt = 0

    companion object {
        /**
         * Null if [file] isn't this vault's video (or has no samples).
         * [audioTimes]: see [Mp4Writer.header].
         */
        fun open(file: File, publicKey: ByteArray?, privateKey: ByteArray, audioTimes: Boolean = false): Mp4Exporter? {
            val scan = MediaScan.scan(file, publicKey, privateKey) ?: return null
            return Mp4Exporter(file, publicKey, privateKey.copyOf(), scan, audioTimes)
        }
    }

    init {
        header = Mp4Writer.header(scan, audioTimes)
        length = header.size + scan.payloadBytes
    }

    override fun read(max: Int): ByteArray {
        val out = ByteArrayOutputStream(minOf(max, 4 shl 20))
        while (out.size() < max) {
            if (headerAt < header.size) {
                val n = minOf(max - out.size(), header.size - headerAt)
                out.write(header, headerAt, n)
                headerAt += n
                continue
            }
            val cur = current
            if (cur != null && currentAt < cur.size) {
                val n = minOf(max - out.size(), cur.size - currentAt)
                out.write(cur, currentAt, n)
                currentAt += n
                if (currentAt == cur.size) {
                    cur.fill(0)
                    current = null
                }
                continue
            }
            if (sample >= scan.count) break
            current = nextSample()
            currentAt = 0
        }
        return out.toByteArray()
    }

    /** The data of sample [sample], checked against pass 1. */
    private fun nextSample(): ByteArray {
        while (true) {
            val b = pendingSeg
            if (b != null && b.hasRemaining()) {
                when (b.get().toInt() and 0xff) {
                    RecordingFormat.REC_START -> b.long
                    RecordingFormat.REC_PLACE -> b.position(b.position() + RecordingFormat.PLACE_LEN - 1)
                    RecordingFormat.REC_VIDEO_PART -> b.short
                    RecordingFormat.REC_LOST -> b.long
                    RecordingFormat.REC_COLOR -> b.position(b.position() + 5)
                    RecordingFormat.REC_TRACK -> skipTrack(b)
                    RecordingFormat.REC_SAMPLE -> {
                        val id = b.get().toInt() and 0xff
                        b.get()
                        b.long
                        val len = b.int
                        check(id == (scan.sampleTrack[sample].toInt() and 0xff) && len == scan.sampleSize[sample]) {
                            "the video changed between passes"
                        }
                        val data = ByteArray(len).also { b.get(it) }
                        sample++
                        return data
                    }
                    else -> {
                        b.array().fill(0)
                        pendingSeg = null
                    }
                }
                continue
            }
            b?.array()?.fill(0)
            val r = reader ?: (SegmentReader.open(file, publicKey, privateKey)
                ?: throw IllegalStateException("the video can no longer be opened")).also { reader = it }
            val seg = r.next() ?: throw IllegalStateException("the video ended early on the second pass")
            pendingSeg = ByteBuffer.wrap(seg)
        }
    }

    private fun skipTrack(b: ByteBuffer) {
        b.get()
        b.get()
        val mimeLen = b.short.toInt() and 0xffff
        b.position(b.position() + mimeLen + 4 + 4 + 2)
        repeat(b.get().toInt() and 0xff) {
            val len = b.int
            b.position(b.position() + len)
        }
    }

    override fun close() {
        reader?.close()
        pendingSeg?.array()?.fill(0)
        current?.fill(0)
        privateKey.fill(0)
    }
}

/** Builds the `ftyp` + `moov` + `mdat` header of a fast-start MP4. */
object Mp4Writer {
    private const val MOVIE_TIMESCALE = 1000
    private const val VIDEO_TIMESCALE = 90000

    /** Moments of sound in one frame of AAC. */
    const val AAC_FRAME = 1024

    /**
     * Sound that is further than this ahead of its picture has a gap before
     * it. Less than the least that a recorder used to leave out itself: a
     * block of 2048 samples, 42.7 ms at 48 kHz. Less than
     * the 45 ms from which sound that comes too early is noticed (ITU-R
     * BT.1359). And far more than its times are unsteady: they are read anew
     * for each block, on an emulator within 0.02 ms.
     */
    const val GAP_US = 35_000L

    /**
     * So many frames later it must still be missing, about a third of a
     * second. After a moment that is too much for the phone, Android gives a
     * few blocks a time that is too late (94 ms on an emulator), and then the
     * right one again: nothing is missing there.
     */
    const val GAP_LASTS = 16

    /** Seconds from 1904-01-01 (MP4) to 1970-01-01 (Unix). */
    private const val MP4_EPOCH_OFFSET = 2_082_844_800L

    private class Timing(
        val timescale: Int,
        val deltas: IntArray,
        val offsets: IntArray?, // composition offsets (ctts), when B-frames reorder
        val startUs: Long, // presentation time of the first presented sample
        val mediaStart: Int, // media time of that sample (elst)
        val duration: Long,
    )

    /**
     * [audioTimes]: time AAC by its samples' own times instead of as steady
     * 1024-sample frames with a gap only where sound is missing. For sound
     * copied from a file the app didn't make: HE-AAC frames last twice as
     * long, and there may be gaps.
     */
    fun header(scan: MediaScan, audioTimes: Boolean = false): ByteArray {
        val tracks = scan.tracks.filter { t -> (0 until scan.count).any { scan.sampleTrack[it].toInt() and 0xff == t.id } }
        val indices = tracks.associate { t ->
            t.id to (0 until scan.count).filter { scan.sampleTrack[it].toInt() and 0xff == t.id }.toIntArray()
        }
        val timings = tracks.associate { t -> t.id to timing(t, indices.getValue(t.id), scan, audioTimes) }
        val t0 = timings.values.minOf { it.startUs }
        // When it was recorded, in seconds since 1904 (MP4's epoch); 0 if unknown.
        val made = if (scan.startedAtMs > 0) scan.startedAtMs / 1000 + MP4_EPOCH_OFFSET else 0L

        val ftyp = box("ftyp") {
            it.str("isom"); it.u32(0x200); it.str("isom"); it.str("iso2")
            it.str(if (tracks.any { t -> t.isHevc }) "hvc1" else "avc1"); it.str("mp41")
        }
        // The moov size doesn't depend on the chunk offsets' values, so build
        // it once with zero offsets to learn where the media will start.
        fun moov(mediaStart: Long): ByteArray {
            val offsets = LongArray(scan.count)
            var at = mediaStart
            for (i in 0 until scan.count) {
                offsets[i] = at
                at += scan.sampleSize[i]
            }
            var movieDuration = 0L
            val traks = tracks.mapIndexed { n, t ->
                val tm = timings.getValue(t.id)
                val gapMs = (tm.startUs - t0) / 1000
                val durMs = tm.duration * 1000 / tm.timescale
                movieDuration = maxOf(movieDuration, gapMs + durMs)
                trak(n + 1, t, tm, indices.getValue(t.id), offsets, scan, gapMs, durMs, made)
            }
            return box("moov") { b ->
                b.raw(box("mvhd") {
                    it.u32(0); it.u32(made.toInt()); it.u32(made.toInt()); it.u32(MOVIE_TIMESCALE); it.u32(movieDuration.toInt())
                    it.u32(0x00010000); it.u16(0x0100); it.zeros(10); matrix(it, 0); it.zeros(24); it.u32(tracks.size + 1)
                })
                traks.forEach { b.raw(it) }
                if (scan.startedAtMs > 0) b.raw(userData(scan))
            }
        }
        val probe = moov(0)
        val mediaStart = ftyp.size.toLong() + probe.size + 16
        val moov = moov(mediaStart)
        check(moov.size == probe.size)
        val mdat = ByteBuffer.allocate(16).putInt(1).put("mdat".toByteArray()).putLong(16 + scan.payloadBytes).array()
        return ftyp + moov + mdat
    }

    private fun timing(t: MediaTrack, idx: IntArray, scan: MediaScan, audioTimes: Boolean): Timing {
        val n = idx.size
        if (!t.isVideo && t.mime == "audio/mp4a-latm" && !audioTimes) {
            // AAC frames are exactly 1024 samples long: steady deltas, timed
            // from the first frame, but for the gaps.
            val deltas = steadyButForGaps(idx, scan, t.a)
            return Timing(t.a, deltas, null, scan.samplePts[idx[0]], 0, deltas.sumOf { it.toLong() })
        }
        val scale = if (!t.isVideo && audioTimes && t.a > 0) t.a else VIDEO_TIMESCALE
        val pts = LongArray(n) { scan.samplePts[idx[it]] }
        val sorted = pts.sortedArray()
        // Decode times are the sorted presentation times, shifted so no
        // sample is decoded after it's presented.
        var shift = 0L
        for (i in 0 until n) shift = maxOf(shift, sorted[i] - pts[i])
        val dts = LongArray(n) { sorted[it] - shift }
        fun ticks(us: Long) = (us * scale + 500_000) / 1_000_000
        val deltas = IntArray(n)
        for (i in 0 until n - 1) deltas[i] = maxOf(1L, ticks(dts[i + 1]) - ticks(dts[i])).toInt()
        deltas[n - 1] = if (n > 1) deltas[n - 2] else if (t.isVideo) scale / 30 else AAC_FRAME
        val reordered = shift > 0 || (0 until n - 1).any { pts[it + 1] <= pts[it] }
        val offsets = if (reordered) IntArray(n) { (ticks(pts[it]) - ticks(dts[it])).toInt() } else null
        val first = sorted[0]
        var duration = 0L
        deltas.forEach { duration += it }
        return Timing(scale, deltas, offsets, first, (ticks(first) - ticks(dts[0])).toInt(), duration)
    }

    /**
     * How long each frame of sound lasts, in samples: [AAC_FRAME]; the last
     * one before a gap until the next one begins, so that what comes after it
     * is heard with its own picture. Measured from the first frame on, not
     * from one to the next: so what is too small for a gap can't add up
     * either, nor can a microphone that is slower than the phone's clock.
     */
    private fun steadyButForGaps(idx: IntArray, scan: MediaScan, rate: Int): IntArray {
        val first = scan.samplePts[idx[0]]
        var gaps = 0L
        // How much later the frame [i] was recorded than it would be heard.
        fun early(i: Int) = (scan.samplePts[idx[i]] - first) * rate / 1_000_000 - i.toLong() * AAC_FRAME - gaps
        val gap = GAP_US * rate / 1_000_000
        val deltas = IntArray(idx.size) { AAC_FRAME }
        for (i in 1 until idx.size) {
            if (early(i) <= gap) continue
            val missing = (i..minOf(i + GAP_LASTS, idx.size - 1)).minOf { early(it) }
            if (missing <= gap) continue
            deltas[i - 1] += missing.toInt()
            gaps += missing
        }
        return deltas
    }

    private fun trak(
        trackId: Int,
        t: MediaTrack,
        tm: Timing,
        idx: IntArray,
        offsets: LongArray,
        scan: MediaScan,
        gapMs: Long,
        durMs: Long,
        made: Long,
    ): ByteArray = box("trak") { trak ->
        trak.raw(box("tkhd") {
            it.u32(0x00000003); it.u32(made.toInt()); it.u32(made.toInt()); it.u32(trackId); it.u32(0); it.u32((gapMs + durMs).toInt())
            it.zeros(8); it.u16(0); it.u16(0); it.u16(if (t.isVideo) 0 else 0x0100); it.u16(0)
            matrix(it, if (t.isVideo) t.rotation else 0)
            it.u32(if (t.isVideo) t.a shl 16 else 0); it.u32(if (t.isVideo) t.b shl 16 else 0)
        })
        trak.raw(box("edts") { edts ->
            edts.raw(box("elst") {
                val entries = if (gapMs > 0) 2 else 1
                it.u32(0); it.u32(entries)
                if (gapMs > 0) { it.u32(gapMs.toInt()); it.u32(-1); it.u32(0x00010000) }
                it.u32(durMs.toInt()); it.u32(tm.mediaStart); it.u32(0x00010000)
            })
        })
        trak.raw(box("mdia") { mdia ->
            mdia.raw(box("mdhd") {
                it.u32(0); it.u32(made.toInt()); it.u32(made.toInt()); it.u32(tm.timescale); it.u32(tm.duration.toInt()); it.u16(0x55C4); it.u16(0)
            })
            mdia.raw(box("hdlr") {
                it.u32(0); it.u32(0); it.str(if (t.isVideo) "vide" else "soun"); it.zeros(12)
                it.raw((if (t.isVideo) "VideoHandle" else "SoundHandle").toByteArray() + byteArrayOf(0))
            })
            mdia.raw(box("minf") { minf ->
                if (t.isVideo) {
                    minf.raw(box("vmhd") { it.u32(1); it.zeros(8) })
                } else {
                    minf.raw(box("smhd") { it.u32(0); it.zeros(4) })
                }
                minf.raw(box("dinf") { dinf ->
                    dinf.raw(box("dref") { it.u32(0); it.u32(1); it.raw(box("url ") { u -> u.u32(1) }) })
                })
                minf.raw(stbl(t, tm, idx, offsets, scan))
            })
        })
    }

    private fun stbl(t: MediaTrack, tm: Timing, idx: IntArray, offsets: LongArray, scan: MediaScan) = box("stbl") { stbl ->
        stbl.raw(box("stsd") {
            it.u32(0); it.u32(1)
            it.raw(if (!t.isVideo) mp4a(t) else if (t.isHevc) hvc1(t) else avc1(t))
        })
        stbl.raw(box("stts") { b ->
            val runs = ArrayList<Pair<Int, Int>>()
            for (d in tm.deltas) {
                if (runs.isNotEmpty() && runs.last().second == d) runs[runs.size - 1] = runs.last().first + 1 to d
                else runs.add(1 to d)
            }
            b.u32(0); b.u32(runs.size)
            runs.forEach { (count, d) -> b.u32(count); b.u32(d) }
        })
        tm.offsets?.let { off ->
            stbl.raw(box("ctts") { b ->
                val runs = ArrayList<Pair<Int, Int>>()
                for (o in off) {
                    if (runs.isNotEmpty() && runs.last().second == o) runs[runs.size - 1] = runs.last().first + 1 to o
                    else runs.add(1 to o)
                }
                b.u32(0); b.u32(runs.size)
                runs.forEach { (count, o) -> b.u32(count); b.u32(o) }
            })
        }
        if (t.isVideo) {
            val syncs = idx.indices.filter { scan.sampleSync[idx[it]] }
            stbl.raw(box("stss") { b ->
                b.u32(0); b.u32(syncs.size)
                syncs.forEach { b.u32(it + 1) }
            })
        }
        stbl.raw(box("stsc") { it.u32(0); it.u32(1); it.u32(1); it.u32(1); it.u32(1) })
        stbl.raw(box("stsz") { b ->
            b.u32(0); b.u32(0); b.u32(idx.size)
            idx.forEach { b.u32(scan.sampleSize[it]) }
        })
        stbl.raw(box("co64") { b ->
            b.u32(0); b.u32(idx.size)
            idx.forEach { b.u64(offsets[it]) }
        })
    }

    private fun avc1(t: MediaTrack): ByteArray {
        val nals = t.csd.flatMap { splitAnnexB(it) }
        val sps = nals.filter { it.isNotEmpty() && it[0].toInt() and 0x1f == 7 }
        val pps = nals.filter { it.isNotEmpty() && it[0].toInt() and 0x1f == 8 }
        require(sps.isNotEmpty() && pps.isNotEmpty()) { "no H.264 parameter sets" }
        val s0 = sps[0]
        val avcC = box("avcC") { b ->
            b.u8(1); b.u8(s0[1].toInt()); b.u8(s0[2].toInt()); b.u8(s0[3].toInt()); b.u8(0xFF)
            b.u8(0xE0 or sps.size)
            sps.forEach { b.u16(it.size); b.raw(it) }
            b.u8(pps.size)
            pps.forEach { b.u16(it.size); b.raw(it) }
            if ((s0[1].toInt() and 0xff) in setOf(100, 110, 122, 144)) {
                // 4:2:0, 8-bit, no SPS extensions (what phone encoders make).
                b.u8(0xFC or 1); b.u8(0xF8); b.u8(0xF8); b.u8(0)
            }
        }
        return picture("avc1", t, avcC)
    }

    /** A video's sample entry, with the encoder's settings in [config]. */
    private fun picture(type: String, t: MediaTrack, config: ByteArray): ByteArray = box(type) { b ->
        b.zeros(6); b.u16(1); b.zeros(16); b.u16(t.a); b.u16(t.b)
        b.u32(0x00480000); b.u32(0x00480000); b.u32(0); b.u16(1); b.zeros(32); b.u16(0x0018); b.u16(0xFFFF)
        b.raw(config)
        t.color?.let { (primaries, transfer, matrix, full) ->
            b.raw(box("colr") {
                it.str("nclx"); it.u16(primaries.toInt()); it.u16(transfer.toInt()); it.u16(matrix.toInt())
                it.u8(if (full.toInt() == 1) 0x80 else 0)
            })
        }
    }

    private fun hvc1(t: MediaTrack): ByteArray {
        val nals = t.csd.flatMap { splitAnnexB(it) }.filter { it.size > 2 }
        return picture("hvc1", t, box("hvcC") { it.raw(hevcConfig(nals)) })
    }

    /**
     * What a player needs to know before the first picture (`hvcC`, ISO
     * 14496-15): the profile and depth, read from the encoder's own
     * parameter sets, and those sets.
     */
    internal fun hevcConfig(nals: List<ByteArray>): ByteArray {
        fun of(type: Int) = nals.filter { (it[0].toInt() shr 1) and 0x3f == type }
        val sets = listOf(32, 33, 34).map { it to of(it) } // VPS, SPS, PPS
        require(sets.all { it.second.isNotEmpty() }) { "no H.265 parameter sets" }
        // Two bytes of header, then the bits; a 3 after two zeros is only
        // there so that no start code appears.
        val sps = Bits(unescape(sets[1].second[0].copyOfRange(2, sets[1].second[0].size)))
        sps.skip(4)
        val subLayers = sps.read(3)
        val nested = sps.read(1)
        val profile = ByteArray(12) { sps.read(8).toByte() } // profile, compatibility, constraints, level
        val present = List(subLayers) { sps.read(1) to sps.read(1) }
        if (subLayers > 0) sps.skip(2 * (8 - subLayers))
        for ((p, l) in present) sps.skip(88 * p + 8 * l)
        sps.ue() // its id
        val chroma = sps.ue()
        if (chroma == 3) sps.skip(1)
        sps.ue(); sps.ue() // width and height
        if (sps.read(1) == 1) repeat(4) { sps.ue() } // what is cropped off
        val luma = sps.ue()
        val chromaDepth = sps.ue()
        val b = Buf()
        b.u8(1); b.raw(profile)
        b.u16(0xF000); b.u8(0xFC); b.u8(0xFC or chroma); b.u8(0xF8 or luma); b.u8(0xF8 or chromaDepth)
        b.u16(0); b.u8(((subLayers + 1) shl 3) or (nested shl 2) or 3)
        b.u8(sets.size)
        for ((type, list) in sets) {
            b.u8(0x80 or type); b.u16(list.size)
            list.forEach { b.u16(it.size); b.raw(it) }
        }
        return b.out.toByteArray()
    }

    private fun unescape(d: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(d.size)
        var zeros = 0
        for (x in d) {
            if (zeros >= 2 && x.toInt() == 3) {
                zeros = 0
                continue
            }
            zeros = if (x.toInt() == 0) zeros + 1 else 0
            out.write(x.toInt())
        }
        return out.toByteArray()
    }

    private class Bits(private val d: ByteArray) {
        private var at = 0
        fun read(n: Int): Int {
            var v = 0
            repeat(n) {
                v = (v shl 1) or ((d[at shr 3].toInt() shr (7 - (at and 7))) and 1)
                at++
            }
            return v
        }
        fun skip(n: Int) { at += n }

        /** Exp-Golomb: as many zeros as bits follow the one. */
        fun ue(): Int {
            var zeros = 0
            while (read(1) == 0) zeros++
            return (1 shl zeros) - 1 + read(zeros)
        }
    }

    private fun mp4a(t: MediaTrack): ByteArray {
        val asc = t.csd.firstOrNull() ?: ByteArray(0)
        fun desc(tag: Int, body: ByteArray) = byteArrayOf(
            tag.toByte(), 0x80.toByte(), 0x80.toByte(), 0x80.toByte(), body.size.toByte(),
        ) + body
        val dsi = desc(0x05, asc)
        val dcd = desc(
            0x04,
            ByteBuffer.allocate(13).put(0x40).put(0x15).put(0).putShort(0x1800)
                .putInt(128000 * t.b).putInt(128000 * t.b).array() + dsi,
        )
        val sl = desc(0x06, byteArrayOf(0x02))
        val es = desc(0x03, byteArrayOf(0, 0, 0) + dcd + sl)
        val esds = box("esds") { it.u32(0); it.raw(es) }
        return box("mp4a") { b ->
            b.zeros(6); b.u16(1); b.zeros(8); b.u16(t.b); b.u16(16); b.u16(0); b.u16(0); b.u32(t.a shl 16)
            b.raw(esds)
        }
    }

    /** NAL units of an Annex-B buffer (start codes removed). */
    fun splitAnnexB(data: ByteArray): List<ByteArray> {
        val starts = ArrayList<Pair<Int, Int>>() // (start code position, NAL start)
        var i = 0
        while (i + 2 < data.size) {
            if (data[i].toInt() == 0 && data[i + 1].toInt() == 0) {
                if (data[i + 2].toInt() == 1) {
                    starts.add(i to i + 3)
                    i += 3
                    continue
                }
                if (i + 3 < data.size && data[i + 2].toInt() == 0 && data[i + 3].toInt() == 1) {
                    starts.add(i to i + 4)
                    i += 4
                    continue
                }
            }
            i++
        }
        if (starts.isEmpty()) return listOf(data)
        return starts.mapIndexed { n, (_, from) ->
            val to = if (n + 1 < starts.size) starts[n + 1].first else data.size
            data.copyOfRange(from, to)
        }
    }

    /** An Annex-B access unit as 4-byte-length-prefixed NAL units (MP4). */
    fun toLengthPrefixed(data: ByteArray, offset: Int, length: Int): ByteArray {
        val nals = splitAnnexB(data.copyOfRange(offset, offset + length))
        val out = ByteBuffer.allocate(nals.sumOf { 4 + it.size })
        nals.forEach { out.putInt(it.size); out.put(it) }
        return out.array()
    }

    /**
     * `udta` as phone cameras write it: where (`©xyz`, ISO 6709, the way
     * Android's own MediaMuxer writes it) and the phone (`©mak`, `©mod`).
     */
    private fun userData(scan: MediaScan): ByteArray = box("udta") { u ->
        scan.place?.let { (lat, lon, alt) ->
            val xyz = String.format(java.util.Locale.ROOT, "%+09.5f%+010.5f", lat, lon) +
                (if (alt.isNaN()) "" else String.format(java.util.Locale.ROOT, "%+.1f", alt)) + "/"
            u.raw(text("\u00A9xyz", xyz))
        }
        u.raw(text("\u00A9mak", android.os.Build.MANUFACTURER))
        u.raw(text("\u00A9mod", android.os.Build.MODEL))
    }

    /** A QuickTime user-data string: u16 length, u16 language, text. */
    private fun text(type: String, value: String): ByteArray = box(type) {
        val s = value.toByteArray()
        it.u16(s.size); it.u16(0x15C7); it.raw(s)
    }

    private fun matrix(b: Buf, rotation: Int) {
        val (a, bb, c, d) = when (rotation) {
            90 -> listOf(0, 0x00010000, -0x00010000, 0)
            180 -> listOf(-0x00010000, 0, 0, -0x00010000)
            270 -> listOf(0, -0x00010000, 0x00010000, 0)
            else -> listOf(0x00010000, 0, 0, 0x00010000)
        }
        b.u32(a); b.u32(bb); b.u32(0); b.u32(c); b.u32(d); b.u32(0); b.u32(0); b.u32(0); b.u32(0x40000000)
    }

    private class Buf {
        val out = ByteArrayOutputStream()
        fun u8(v: Int) = out.write(v and 0xff)
        fun u16(v: Int) { u8(v shr 8); u8(v) }
        fun u32(v: Int) { u16(v ushr 16); u16(v) }
        fun u64(v: Long) { u32((v ushr 32).toInt()); u32(v.toInt()) }
        fun str(s: String) = out.write(s.toByteArray())
        fun zeros(n: Int) = out.write(ByteArray(n))
        fun raw(b: ByteArray) = out.write(b)
    }

    private fun box(type: String, body: (Buf) -> Unit): ByteArray {
        val b = Buf()
        body(b)
        val content = b.out.toByteArray()
        // Box types are four Latin-1 bytes (the © of user data is 0xA9).
        return ByteBuffer.allocate(8 + content.size).putInt(8 + content.size).put(type.toByteArray(Charsets.ISO_8859_1)).put(content).array()
    }
}
