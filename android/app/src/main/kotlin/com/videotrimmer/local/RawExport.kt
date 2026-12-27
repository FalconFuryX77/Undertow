package com.videotrimmer.local

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.OutputStream
import java.nio.ByteBuffer

/**
 * A raw photo (DNG) on its way into a staged file: sealed as it is made, a
 * megabyte at a time ([RecordingFormat]), so it is never whole in memory
 * nor in the clear on the storage. [finish] makes it whole; without it the
 * file counts as cut short, and is of no use to anyone.
 */
class RawWriter(file: File, recKey: ByteArray, takenAtMs: Long) : OutputStream() {
    private val w = SegmentWriter(file, recKey)
    private val part = ByteArray(RecordingFormat.PHOTO_PART)
    private var n = 0

    init {
        w.pending.write(ByteBuffer.allocate(9).put(RecordingFormat.REC_RAW.toByte()).putLong(takenAtMs).array())
        w.flush()
    }

    override fun write(b: Int) {
        part[n++] = b.toByte()
        if (n == part.size) send()
    }

    override fun write(b: ByteArray, off: Int, len: Int) {
        var at = off
        while (at < off + len) {
            val k = minOf(off + len - at, part.size - n)
            System.arraycopy(b, at, part, n, k)
            n += k
            at += k
            if (n == part.size) send()
        }
    }

    private fun send() {
        if (n == 0) return
        w.pending.write(ByteBuffer.allocate(5).put(RecordingFormat.REC_PHOTO_PART.toByte()).putInt(n).array())
        w.pending.write(part, 0, n)
        w.flush()
        n = 0
    }

    fun finish() {
        send()
        part.fill(0)
        w.finish()
    }

    /** Lets go of the file without making it whole; delete it then. */
    fun abandon() {
        part.fill(0)
        w.abandon()
    }
}

/**
 * Hands out a staged raw photo. Opening it reads it through once: its
 * length, and whether all of it is there. Not thread-safe.
 */
class RawExporter private constructor(
    private val reader: SegmentReader,
    override val length: Long,
    val takenAtMs: Long,
) : StagedExport {
    private var part: ByteArray? = null
    private var at = 0
    private var given = 0L

    companion object {
        /** The parts of [r], one by one, to [each]; when it was taken, or null if it isn't a whole raw photo. */
        private fun head(r: SegmentReader): Long? {
            val h = r.next() ?: return null
            return if (h.size == 9 && h[0].toInt() == RecordingFormat.REC_RAW) ByteBuffer.wrap(h, 1, 8).long else null
        }

        /** The bytes in one segment of parts; -1 if it isn't one. */
        private fun size(seg: ByteArray): Int {
            if (seg.size < 5 || seg[0].toInt() != RecordingFormat.REC_PHOTO_PART) return -1
            return if (ByteBuffer.wrap(seg, 1, 4).int == seg.size - 5) seg.size - 5 else -1
        }

        /** Null if [file] isn't this vault's, or isn't a whole raw photo. */
        fun open(file: File, publicKey: ByteArray?, privateKey: ByteArray): RawExporter? {
            var length = 0L
            (SegmentReader.open(file, publicKey, privateKey) ?: return null).use { r ->
                head(r) ?: return null
                while (true) {
                    val seg = r.next() ?: return null // cut short
                    if (r.finalSeen) break
                    val n = size(seg)
                    seg.fill(0)
                    if (n < 0) return null
                    length += n
                }
            }
            if (length == 0L) return null
            val again = SegmentReader.open(file, publicKey, privateKey) ?: return null
            val takenAt = head(again) ?: return null.also { again.close() }
            return RawExporter(again, length, takenAt)
        }
    }

    override fun read(max: Int): ByteArray {
        val out = ByteArrayOutputStream(minOf(max.toLong(), length - given).toInt())
        while (out.size() < max && given < length) {
            val p = part ?: (reader.next() ?: throw IllegalStateException("the photo ended early on the second pass")).also {
                check(size(it) >= 0) { "the photo changed between passes" }
                part = it
                at = 5
            }
            val n = minOf(max - out.size(), p.size - at)
            out.write(p, at, n)
            at += n
            given += n
            if (at == p.size) {
                p.fill(0)
                part = null
            }
        }
        return out.toByteArray()
    }

    override fun close() {
        part?.fill(0)
        reader.close()
    }
}
