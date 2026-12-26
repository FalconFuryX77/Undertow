package com.videotrimmer.local

import java.util.ArrayDeque

/** Where sound comes from: the [Microphone], or a test's. Read by one thread. */
interface SoundSource {
    /**
     * Puts the next sound [into]: all that fits, if it may [wait] for it, or
     * else what is there already. How many bytes; less than 0 if it can't.
     */
    fun read(into: ByteArray, wait: Boolean): Int

    /** When the sound that was [read] last began, in microseconds. */
    val atUs: Long

    /** What time it is now, by the same clock. */
    val nowUs: Long
}

/** Where it goes: the phone's encoder ([AacInput]), or a test's. Used by one thread. */
interface SoundEncoder {
    /**
     * Gives it what is in [pcm] from [from] on, which began at [atUs]. How
     * many bytes it took: 0 if it has no room now. Waits a tenth of a second
     * at most.
     */
    fun give(pcm: ByteArray, from: Int, atUs: Long): Int

    /** Tells it that nothing more comes. False if it has no room for that now. Waits no longer either. */
    fun end(atUs: Long): Boolean
}

/**
 * Sound on its way from the microphone to its encoder. One thread does
 * nothing but read the microphone. Another gives the encoder what was read,
 * and waits for it as long as it takes: so an encoder that is busy for a few
 * seconds costs no sound.
 *
 * What waits in between is in memory only, and only up to [maxBytes]. Then
 * the microphone isn't read, and its own buffer fills; only when that runs
 * over is sound lost, and [SoundGaps] finds it.
 *
 * Each bit is wiped once the encoder has it, and all that is left is wiped
 * however this ends.
 */
class SoundFeed(
    private val source: SoundSource,
    private val encoder: SoundEncoder,
    private val rate: Int,
    /** Bytes of one moment, in all channels. */
    private val frame: Int,
    private val maxBytes: Int = SECONDS * rate * frame,
    /** Hears why the sound ended by itself. */
    private val onFailure: (Throwable) -> Unit,
) {
    companion object {
        /** So much may wait for the encoder: 0.9 MB of one channel at 44.1 kHz, 1.9 MB of two at 48. */
        const val SECONDS = 10

        /** Moments that are read at a time: two frames of AAC. */
        const val BLOCK = 2048
    }

    private class Block(val pcm: ByteArray, val atUs: Long)

    private val lock = Object()
    private val queue = ArrayDeque<Block>()
    private var queued = 0

    /** Nothing more is read: what is in the [queue] is the rest. */
    private var last = false
    @Volatile private var over = false

    /** From when on sound was wanted, by the clock of its source. */
    @Volatile var fromUs = 0L
        private set

    /** Until when; null while it still is. */
    @Volatile var untilUs: Long? = null
        private set

    private val reading = Thread({ read() }, "sound-read")
    private val feeding = Thread({ feed() }, "sound-feed")

    /** Bytes that wait for the encoder. */
    val waiting: Int get() = synchronized(lock) { queued }

    fun start() {
        fromUs = source.nowUs
        feeding.start()
        reading.start()
    }

    /** Takes only what was recorded until now. The encoder still gets all of it, and then hears that it was all. */
    fun stop() = synchronized(lock) {
        if (untilUs == null) untilUs = source.nowUs
    }

    /** Ends at once, and wipes what still waits. */
    fun quit() = synchronized(lock) {
        over = true
        for (b in queue) b.pcm.fill(0)
        queue.clear()
        queued = 0
        lock.notifyAll()
    }

    /** Waits for both threads, [ms] at most. Whether they have ended. */
    fun join(ms: Long): Boolean {
        val until = System.nanoTime() + ms * 1_000_000
        for (t in listOf(feeding, reading)) t.join(maxOf(1, (until - System.nanoTime()) / 1_000_000))
        return !feeding.isAlive && !reading.isAlive
    }

    private fun read() {
        val pcm = ByteArray(BLOCK * frame)
        try {
            while (!over) {
                val stopped = untilUs != null
                val n = source.read(pcm, wait = !stopped)
                if (n < 0 && !stopped && !over) throw IllegalStateException("microphone read failed ($n)")
                val wanted = minOf(n, wanted(source.atUs))
                if (wanted > 0) add(Block(pcm.copyOf(wanted), source.atUs))
                if (stopped && n < pcm.size || wanted < n) return
            }
        } catch (e: Throwable) {
            onFailure(e)
        } finally {
            pcm.fill(0)
            synchronized(lock) {
                last = true
                lock.notifyAll()
            }
        }
    }

    /**
     * Bytes from [atUs] until it was told to [stop]. The microphone goes on
     * meanwhile, for seconds if its sound has to wait: none of that may be
     * in the recording.
     */
    private fun wanted(atUs: Long): Int {
        val us = (untilUs ?: return Int.MAX_VALUE) - atUs
        return (us * rate / 1_000_000).coerceIn(0, BLOCK.toLong()).toInt() * frame
    }

    private fun add(b: Block) = synchronized(lock) {
        while (queued + b.pcm.size > maxBytes && !over) lock.wait()
        if (over) {
            b.pcm.fill(0)
        } else {
            queue.add(b)
            queued += b.pcm.size
            lock.notifyAll()
        }
    }

    /** Waits for what comes next; null: nothing does. */
    private fun next(): Block? = synchronized(lock) {
        while (queue.isEmpty() && !last && !over) lock.wait()
        queue.poll()?.also {
            queued -= it.pcm.size
            lock.notifyAll()
        }
    }

    private fun feed() {
        var atUs = fromUs
        try {
            while (!over) {
                val b = next()
                if (b != null) {
                    atUs = b.atUs
                    give(b)
                } else if (over || encoder.end(atUs)) {
                    return
                }
            }
        } catch (e: Throwable) {
            onFailure(e)
        } finally {
            quit()
        }
    }

    /** All of [b], however little of it the encoder takes at a time. */
    private fun give(b: Block) {
        var given = 0
        try {
            while (given < b.pcm.size && !over) {
                given += encoder.give(b.pcm, given, b.atUs + given / frame * 1_000_000L / rate)
            }
        } finally {
            b.pcm.fill(0)
        }
    }
}

/**
 * How much sound is missing, from the times of the AAC frames that were
 * recorded, in their order. Whatever it was lost by, what comes after it is
 * later than it would be otherwise.
 */
class SoundGaps(private val rate: Int) {
    companion object {
        /** The last sound comes from the microphone a little late: only more than this is missing at the end. */
        const val END_US = 300_000L
    }

    /** How much later than the frames before it make it, for the last ones. */
    private val late = LongArray(Mp4Writer.GAP_LASTS)
    private var frames = 0L

    /** The least of [late] a frame ago. Not compared with the start: a microphone slower than the clock loses nothing. */
    private var usual = 0L

    /** All of it so far, in microseconds. */
    @Volatile var missingUs = 0L
        private set

    private fun lasts(frames: Long) = frames * Mp4Writer.AAC_FRAME * 1_000_000L / rate

    /** The next frame began at [atUs]. How much is missing before it, or shortly before, that wasn't known yet. */
    fun add(atUs: Long): Long {
        late[(frames % late.size).toInt()] = atUs - lasts(frames)
        frames++
        val now = (0 until minOf(frames, late.size.toLong()).toInt()).minOf { late[it] }
        val more = now - usual
        usual = now
        return if (frames > 1 && more > Mp4Writer.GAP_US) found(more) else 0
    }

    /** No frame comes any more, and sound was wanted [fromUs] until [untilUs]. How much is missing at the end. */
    fun end(fromUs: Long, untilUs: Long): Long {
        val more = untilUs - if (frames == 0L) fromUs else usual + lasts(frames)
        return if (more > END_US) found(more) else 0
    }

    private fun found(us: Long): Long {
        missingUs += us
        return us
    }
}

/** What an encoder had when it was asked: [ONE] piece, or none, or its last. */
enum class Got { NOTHING, ONE, THE_LAST }

/**
 * Takes in turns what the encoders of [picture] and [sound] have ready. An
 * encoder takes no more until it is rid of what it has, so neither may wait
 * for the other: with one piece of sound for each picture the sound falls
 * behind, and if all of the sound is taken first, the pictures stand still
 * for as long as it has to catch up.
 *
 * Both are told how long they may wait for a piece, in microseconds.
 */
class Turns(private val picture: (Long) -> Got, private val sound: ((Long) -> Got)?) {
    companion object {
        /** So many pieces of sound at most for one picture: 30 pictures a second need two. */
        const val SOUNDS = 4
        const val WAIT_US = 5_000L
    }

    private var pictureDone = false
    private var soundDone = sound == null

    /** More sound may be ready: then nothing waits for a picture. */
    private var more = false

    /** Whether the last piece of both has come. */
    val done: Boolean get() = pictureDone && soundDone

    fun round() {
        if (!pictureDone) pictureDone = picture(if (more) 0 else WAIT_US) == Got.THE_LAST
        more = false
        if (soundDone) return
        var got = Got.ONE
        var n = 0
        while (got == Got.ONE && n++ < SOUNDS) got = sound!!(if (pictureDone) WAIT_US else 0)
        soundDone = got == Got.THE_LAST
        more = got == Got.ONE
    }
}

/** When each bit of sound began, from the times that Android gives for the microphone. */
class SoundClock(private val rate: Int) {
    private var frames = 0L
    private var nextUs = 0L

    /**
     * When the next [n] moments began, which were just read, at [nowUs].
     * [stampNs]: when the one numbered [stampFrame] was recorded, by Android.
     * Null if it doesn't say: then they follow what was read before, however
     * long that lay in the microphone's buffer.
     */
    fun next(n: Int, nowUs: Long, stampNs: Long?, stampFrame: Long = 0): Long {
        val lasts = n * 1_000_000L / rate
        val at = when {
            stampNs != null -> (stampNs + (frames - stampFrame) * 1_000_000_000L / rate) / 1000
            frames > 0 -> nextUs
            else -> nowUs - lasts
        }
        frames += n
        nextUs = at + lasts
        return at
    }
}

/**
 * Each part of a video should have the sound of its own pictures. If the
 * sound is behind when a part is to end, as it waits for its encoder, the
 * part goes on until it has caught up: over three more pictures that the
 * next part could begin with, at most. They come every second.
 */
class CutWait {
    companion object {
        const val BEHIND_US = 1_000_000L
        const val TIMES = 3
    }

    private var waited = 0

    /** Whether to end the part at the picture of [pictureUs]; the sound has come to [soundUs]. */
    fun over(pictureUs: Long, soundUs: Long): Boolean {
        val cut = pictureUs - soundUs < BEHIND_US || waited == TIMES
        waited = if (cut) 0 else waited + 1
        return cut
    }
}
