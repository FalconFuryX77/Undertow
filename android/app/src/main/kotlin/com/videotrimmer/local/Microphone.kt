package com.videotrimmer.local

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTimestamp
import android.media.MediaCodec
import android.os.Process
import android.os.SystemClock

/**
 * Gives this thread the priority that Android gives sound: on a busy phone it
 * mustn't wait for others. A phone may refuse that ([set] throws); then the
 * recording goes on without.
 */
fun soundFirst(set: (Int) -> Unit = Process::setThreadPriority) {
    try {
        set(Process.THREAD_PRIORITY_AUDIO)
    } catch (_: Exception) {
    }
}

/** The phone's microphone, for a [SoundFeed]: 16 bits, one or two channels. */
class Microphone private constructor(
    private val rec: AudioRecord,
    rate: Int,
    channels: Int,
    /** Times by the clock that also runs while the phone sleeps. */
    private val bootClock: Boolean,
) : SoundSource {
    companion object {
        /**
         * How large its own buffer may be, the best first: a few seconds, for
         * a phone so busy that even reading it has to wait; at last [least],
         * for a phone that refuses more. [second]: bytes of a second.
         */
        fun sizes(least: Int, second: Int): List<Int> = listOf(4, 2, 1).map { it * second }.filter { it > least } + least

        /** What [open] gives for the first of [sizes] that it doesn't refuse, by null or by throwing. */
        fun <T : Any> largest(sizes: List<Int>, open: (Int) -> T?): T? = sizes.firstNotNullOfOrNull {
            try {
                open(it)
            } catch (_: Exception) {
                null
            }
        }

        /** Null if the phone has none like that. */
        @SuppressLint("MissingPermission")
        fun open(source: Int, rate: Int, channels: Int, bootClock: Boolean): Microphone? {
            val mask = if (channels == 2) AudioFormat.CHANNEL_IN_STEREO else AudioFormat.CHANNEL_IN_MONO
            val least = maxOf(AudioRecord.getMinBufferSize(rate, mask, AudioFormat.ENCODING_PCM_16BIT) * 4, 16384 * channels)
            return largest(sizes(least, 2 * channels * rate)) { bytes ->
                val rec = AudioRecord(source, rate, mask, AudioFormat.ENCODING_PCM_16BIT, bytes)
                if (rec.state == AudioRecord.STATE_INITIALIZED) Microphone(rec, rate, channels, bootClock)
                else null.also { rec.release() }
            }
        }
    }

    private val frame = 2 * channels
    private val clock = SoundClock(rate)
    private val stamp = AudioTimestamp()
    private val base = if (bootClock) AudioTimestamp.TIMEBASE_BOOTTIME else AudioTimestamp.TIMEBASE_MONOTONIC
    private var first = true

    override var atUs = 0L
        private set
    override val nowUs: Long get() = (if (bootClock) SystemClock.elapsedRealtimeNanos() else System.nanoTime()) / 1000

    fun start() = rec.startRecording()

    override fun read(into: ByteArray, wait: Boolean): Int {
        if (first) {
            first = false
            soundFirst() // the thread that reads it does nothing else
        }
        val n = rec.read(into, 0, into.size, if (wait) AudioRecord.READ_BLOCKING else AudioRecord.READ_NON_BLOCKING)
        if (n > 0) {
            val known = rec.getTimestamp(stamp, base) == AudioRecord.SUCCESS
            atUs = clock.next(n / frame, nowUs, if (known) stamp.nanoTime else null, stamp.framePosition)
        }
        return n
    }

    /** Also ends a [read] that still waits. */
    fun stop() {
        try {
            rec.stop()
        } catch (_: Exception) {
        }
    }

    fun release() = rec.release()
}

/** The input of an AAC encoder, for a [SoundFeed]. [frame]: bytes of one moment, in all channels. */
class AacInput(private val codec: MediaCodec, private val frame: Int) : SoundEncoder {
    private companion object {
        const val WAIT_US = 100_000L
    }

    override fun give(pcm: ByteArray, from: Int, atUs: Long): Int {
        val i = codec.dequeueInputBuffer(WAIT_US)
        if (i < 0) return 0
        val buf = codec.getInputBuffer(i)!!
        buf.clear()
        val n = minOf(pcm.size - from, buf.remaining() / frame * frame)
        buf.put(pcm, from, n)
        codec.queueInputBuffer(i, 0, n, atUs, 0)
        return n
    }

    override fun end(atUs: Long): Boolean {
        val i = codec.dequeueInputBuffer(WAIT_US)
        if (i >= 0) codec.queueInputBuffer(i, 0, 0, atUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
        return i >= 0
    }
}
