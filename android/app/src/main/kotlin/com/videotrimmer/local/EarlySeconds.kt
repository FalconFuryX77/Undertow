package com.videotrimmer.local

import java.util.ArrayDeque

/** One encoded picture, or a bit of sound. */
class Sample(
    val video: Boolean,
    /** Stands on its own: a video can begin with it. */
    val key: Boolean,
    val ptsUs: Long,
    val data: ByteArray,
    /** When it arrived, by the phone's clock. */
    val atMs: Long,
)

/**
 * The seconds before a video is begun, for vaults that want them: what the
 * encoders give goes in here, and only here, in memory. Never more than
 * [keepUs] and up to the picture before that which stands on its own (they
 * come every second), and never more than [maxBytes]. What falls out is
 * wiped, and so is all of it, once a video that begins has it ([handOn]) or
 * if none does ([wipe]).
 *
 * Used by one thread.
 */
class EarlySeconds(private val keepUs: Long, private val maxBytes: Long = MAX_BYTES) {
    companion object {
        /** For a level: two seconds of the largest, five of the others. */
        fun usFor(level: VideoLevel): Long = if (level == VideoLevel.BEST) 2_000_000L else 5_000_000L

        const val MAX_BYTES = 64L * 1024 * 1024

        /** No more than a quarter of what the app may use. */
        fun bytesFor(maxMemory: Long): Long = minOf(MAX_BYTES, maxMemory / 4)
    }

    private val samples = ArrayDeque<Sample>()

    @Volatile var bytes = 0L
        private set

    /** How much picture there is, in microseconds. */
    @Volatile var lengthUs = 0L
        private set

    /** When the video begins that was made of it: with its first picture. */
    private var beganUs = Long.MIN_VALUE

    /**
     * Whether [s] is sound from before that. It may have waited for its
     * encoder until now, but is older than what was to be kept.
     */
    fun tooOld(s: Sample): Boolean = !s.video && s.ptsUs < beganUs

    fun add(s: Sample) {
        samples.add(s)
        bytes += s.data.size
        if (s.video) trim()
    }

    private fun trim() {
        val newest = samples.lastOrNull { it.video }?.ptsUs ?: return
        val keys = samples.filter { it.video && it.key }.map { it.ptsUs }
        // The last one that is early enough; or, if that is too much, the
        // next, and so on.
        var from = keys.lastOrNull { it <= newest - keepUs } ?: keys.firstOrNull() ?: return
        while (bytesFrom(from) > maxBytes) from = keys.firstOrNull { it > from } ?: break
        dropBefore(from)
        lengthUs = newest - from
    }

    private fun bytesFrom(us: Long) = samples.sumOf { if (it.ptsUs >= us) it.data.size.toLong() else 0L }

    private fun dropBefore(us: Long) {
        val it = samples.iterator()
        while (it.hasNext()) {
            val s = it.next()
            if (s.ptsUs >= us) continue
            it.remove()
            bytes -= s.data.size
            s.data.fill(0)
        }
    }

    /** All of it, in order, for a video that begins with it: the first picture stands on its own. Empty afterwards. */
    fun take(): List<Sample> {
        val from = samples.firstOrNull { it.video && it.key }?.ptsUs
        if (from == null) {
            wipe()
        } else {
            dropBefore(from)
            beganUs = from
        }
        val all = samples.toList()
        samples.clear()
        bytes = 0
        lengthUs = 0
        return all
    }

    /**
     * [take]s all of it for a video: [begin] hears the first picture, then
     * [write] gets each in order. Each is wiped and let go of once it is
     * written, and so are all that are left if something fails.
     */
    fun handOn(begin: (Sample) -> Unit, write: (Sample) -> Unit) {
        val left = ArrayDeque(take())
        try {
            begin(left.firstOrNull { it.video } ?: throw IllegalStateException("no picture yet"))
            while (true) {
                val s = left.peek() ?: break
                write(s)
                s.data.fill(0)
                left.remove()
            }
        } finally {
            left.forEach { it.data.fill(0) }
        }
    }

    fun wipe() {
        samples.forEach { it.data.fill(0) }
        samples.clear()
        bytes = 0
        lengthUs = 0
    }
}
