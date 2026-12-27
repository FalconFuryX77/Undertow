package com.videotrimmer.local

import android.location.Location
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.media.MediaRecorder
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.Surface
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.ExecutionException
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit

/**
 * Camera frames (through an encoder input surface) and the microphone →
 * H.264 or H.265 and AAC → encrypted records (see [RecordingFormat] and
 * [MediaScan]), about a second at a time, in parts no larger than 2 GB
 * ([PartWriter]). How large and how fast is [plan]'s business.
 *
 * With [early] it first runs without any file, or key: what it records stays
 * in there, in memory, until [begin] makes a video of it, or [discard]
 * throws it away.
 */
class VideoRecorder(
    private val dir: File,
    private var recKey: ByteArray?,
    val plan: VideoPlan,
    /** The sound to try, best first; empty for none. */
    private val sounds: List<SoundPlan>,
    private var rotation: Int,
    /** Whether camera timestamps run on the boot clock (else monotonic). */
    private val bootClock: Boolean,
    /** Where the recording starts, if known: kept with it, encrypted. */
    private var where: Location? = null,
    /** Hears which staged files are being written; none once the last is closed. */
    private val onWriting: (List<File>) -> Unit,
    private var partBytes: Long = RecordingRoom.PART_BYTES,
    private val early: EarlySeconds? = null,
) {
    companion object {
        private const val VIDEO_TRACK = 1
        private const val AUDIO_TRACK = 2

        /** So long after the end the encoders may do nothing at all ([EndLimit]). */
        private const val END_MS = 5000L

        /** ISO 23091-2: BT.2020 colours, HLG, limited range. */
        private val HLG = byteArrayOf(9, 18, 9, 0)
    }

    lateinit var inputSurface: Surface
        private set

    /** The sound it records; null for none. */
    var sound: SoundPlan? = null
        private set
    val hasAudio: Boolean get() = sound != null

    /** Where it goes; null while it is only kept in [early]. */
    @Volatile private var out: PartWriter? = null

    /** Asked for by [begin], and done by the thread that has the samples. */
    @Volatile private var beginning: FutureTask<Unit>? = null
    @Volatile private var quit = false
    private lateinit var video: MediaCodec
    private var audio: MediaCodec? = null
    private var mic: Microphone? = null
    private var feed: SoundFeed? = null
    private var drain: Thread? = null
    @Volatile private var stopping = false
    @Volatile private var error: String? = null

    private var startedAtMs = System.currentTimeMillis()

    /** The tracks so far: every part begins with their records. */
    private val tracks = LinkedHashMap<Int, MediaFormat>()
    private var askedForKeyFrame = false
    private var firstPts = -1L
    @Volatile private var lastPts = -1L

    /** When the last sound that was written began, and what is missing of it. */
    private var soundUs = 0L
    private var gaps: SoundGaps? = null
    private val cutWait = CutWait()

    /** Taken from the encoders so far. */
    private var pieces = 0L

    val durationMs: Long get() = if (firstPts < 0) 0 else (lastPts - firstPts) / 1000

    /** Its staged files, in order. */
    val files: List<File> get() = out?.files?.toList().orEmpty()

    /** Why it ended by itself; null while it runs, and if it didn't. */
    val ended: String? get() = error

    /** The storage held the encoder up this long in all: pictures are missing. */
    val stalledMs: Long get() = out?.stalledMs ?: 0

    /** So much of the sound is missing. */
    val soundMissingMs: Long get() = (gaps?.missingUs ?: 0) / 1000

    val part: Int get() = out?.part ?: 0

    /**
     * It may go on when the phone is full, as its finished parts move into
     * the vault meanwhile ([RecordingRoom.whenFull]).
     */
    @Volatile var goesOn = false

    /** A part is to be ended for want of room, at the next picture that allows it. */
    private var cutForRoom = false

    /** How large the last part was that was ended for want of room; 0: none was. */
    @Volatile private var cutAt = 0L

    /**
     * A part was ended for want of room, and there is no more now than then.
     * Not until then may anything in the vault give way to this recording.
     */
    val tight: Boolean get() = goesOn && cutAt > 0 && RecordingRoom.tight(room(), cutAt, rate)

    /** Bytes of all its files so far. */
    val bytes: Long get() = out?.total ?: 0

    /** What it is told to write, in bytes a second; a still picture takes less. */
    val rate: Long get() = (plan.bitRate + (sound?.bitRate ?: 0)) / 8L

    /** Seconds until the storage is too full to go on, at this plan's rate. */
    fun secondsLeft(): Long {
        if (goesOn) return maxOf(0, room() - RecordingRoom.SPARE_BYTES) / rate
        return RecordingRoom.secondsLeft(room(), out?.largest ?: 0, out?.current ?: 0, rate, partBytes)
    }

    private fun room() = PhoneStorage.free(dir) - (out?.waiting ?: 0)

    /** Opens the encoders, and the first file unless there are [early] seconds. */
    fun prepare() {
        val f = MediaFormat.createVideoFormat(PhoneOffer.mime(plan.hevc), plan.width, plan.height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, plan.bitRate)
            setInteger(MediaFormat.KEY_FRAME_RATE, plan.fps)
            // A key frame every second: quick seeking, and little lost if cut.
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
            if (plan.tenBit) {
                setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10)
                setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT2020)
                setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_HLG)
                setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            }
        }
        video = encoder(f)
        video.configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        inputSurface = video.createInputSurface()
        for (s in sounds) if (prepareAudio(s)) break
        if (early == null) out = file()
    }

    private fun file() = PartWriter(
        recKey!!,
        { RecordingFormat.newFile(dir) },
        onWriting,
        partBytes,
        // Four times a second at most: each is flushed to the storage.
        segmentBytes = (plan.bitRate / 8 / 4).coerceIn(512 * 1024, 8 * 1024 * 1024),
        prologue = ::prologue,
    )

    /** Records, and nothing went wrong so far. */
    val runs: Boolean get() = error == null && !stopping && drain?.isAlive == true

    /**
     * Makes a video of the [early] seconds and all that follows. Throws if
     * it can't, and then nothing is written; [discard] it.
     */
    fun begin(recKey: ByteArray, rotation: Int, where: Location?, partBytes: Long) {
        check(runs && out == null) { "the seconds before are not there" }
        val task = FutureTask<Unit> {
            this.recKey = recKey
            this.rotation = rotation
            this.where = where
            this.partBytes = partBytes
            early!!.handOn({
                startedAtMs = it.atMs
                out = file()
            }) { write(out!!, it) }
        }
        beginning = task
        try {
            task.get(3, TimeUnit.SECONDS)
        } catch (e: ExecutionException) {
            throw e.cause ?: e
        }
    }

    /** Stops without a video: the [early] seconds are wiped, or what [begin] left half done is removed. */
    fun discard() {
        stopping = true
        feed?.quit()
        quit = true
        drain?.join(3000)
    }

    /** The one that says it can do all of [f]; the phone's first choice may not. */
    private fun encoder(f: MediaFormat): MediaCodec {
        val name = try {
            MediaCodecList(MediaCodecList.REGULAR_CODECS).findEncoderForFormat(f)
        } catch (_: Exception) {
            null
        }
        return if (name != null) MediaCodec.createByCodecName(name) else MediaCodec.createEncoderByType(f.getString(MediaFormat.KEY_MIME)!!)
    }

    private fun prepareAudio(s: SoundPlan): Boolean {
        var rec: Microphone? = null
        var enc: MediaCodec? = null
        try {
            val source = if (s.unprocessed) MediaRecorder.AudioSource.UNPROCESSED else MediaRecorder.AudioSource.CAMCORDER
            rec = Microphone.open(source, s.rate, s.channels, bootClock) ?: return false
            val f = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, s.rate, s.channels).apply {
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setInteger(MediaFormat.KEY_BIT_RATE, s.bitRate)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16384)
            }
            enc = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            enc.configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            mic = rec
            audio = enc
            sound = s
            return true
        } catch (_: Exception) {
            rec?.release()
            enc?.release()
            return false
        }
    }

    fun start() {
        video.start()
        audio?.start()
        mic?.start()
        sound?.let { s ->
            gaps = SoundGaps(s.rate)
            feed = SoundFeed(mic!!, AacInput(audio!!, 2 * s.channels), s.rate, 2 * s.channels) {
                if (error == null) error = "audio: ${it.message}"
                requestStop()
            }
        }
        drain = Thread({ drainLoop() }, "video-writer").apply { start() }
        feed?.start()
    }

    private fun drainLoop() {
        // Little work, but 50 pieces a second or more: on a busy phone the sound falls behind if each has to wait for its turn.
        soundFirst()
        val info = MediaCodec.BufferInfo()
        val turns = Turns({ drainOne(video, VIDEO_TRACK, info, it) }, if (hasAudio) ({ drainOne(audio!!, AUDIO_TRACK, info, it) }) else null)
        var lastSpace = 0L
        val end = EndLimit(END_MS)
        try {
            while (!turns.done && !quit) {
                beginning?.let {
                    beginning = null
                    it.run()
                }
                turns.round()
                val o = out
                o?.flushIfDue()
                val now = SystemClock.elapsedRealtime()
                if (!stopping && o != null && now - lastSpace > 1000) {
                    lastSpace = now
                    val next = when {
                        goesOn -> RecordingRoom.whenFull(room(), o.current, rate, PhoneStorage.leastPart)
                        RecordingRoom.mustStop(room(), o.largest) -> RecordingRoom.Next.STOP
                        else -> RecordingRoom.Next.GO_ON
                    }
                    if (next == RecordingRoom.Next.NEW_PART) cutForRoom = true
                    if (next == RecordingRoom.Next.STOP) {
                        error = "storage almost full"
                        requestStop()
                    }
                }
                if (stopping && end.over(now, pieces + (feed?.taken ?: 0))) break
            }
            val o = out
            val f = feed
            if (o != null && f != null) f.untilUs?.let { lost(o, gaps!!.end(maxOf(f.fromUs, firstPts), it)) }
        } catch (e: Throwable) {
            if (error == null) error = e.message ?: e.toString()
            stopping = true
        } finally {
            early?.wipe()
            // Before the storage is waited for, which may take long.
            feed?.quit()
            mic?.stop()
            try {
                out?.finish()
            } catch (e: Throwable) {
                if (error == null) error = e.message ?: e.toString()
            }
            if (quit) files.forEach { RecordingFormat.shred(it) }
            onWriting(emptyList())
            release()
        }
    }

    /** One output buffer of [codec], if it has one within [waitUs]. */
    private fun drainOne(codec: MediaCodec, track: Int, info: MediaCodec.BufferInfo, waitUs: Long): Got {
        val idx = codec.dequeueOutputBuffer(info, waitUs)
        if (idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
            val f = codec.outputFormat
            tracks[track] = f
            out?.record(trackRecord(track, f))
            return Got.ONE
        }
        if (idx < 0) return Got.NOTHING
        pieces++
        val buf = codec.getOutputBuffer(idx)
        if (buf != null && info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
            val raw = ByteArray(info.size)
            buf.position(info.offset)
            buf.get(raw)
            val data = if (track == VIDEO_TRACK) Mp4Writer.toLengthPrefixed(raw, 0, raw.size) else raw
            val key = track == AUDIO_TRACK || info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
            val s = Sample(track == VIDEO_TRACK, key, info.presentationTimeUs, data, System.currentTimeMillis())
            val o = out
            if (o == null) {
                early!!.add(s) // wipes it, sooner or later
            } else {
                write(o, s)
                data.fill(0)
            }
            if (data !== raw) raw.fill(0)
        }
        codec.releaseOutputBuffer(idx, false)
        return if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) Got.THE_LAST else Got.ONE
    }

    private fun write(out: PartWriter, s: Sample) {
        if (early?.tooOld(s) == true) return
        if (s.video) {
            if (firstPts < 0) firstPts = s.ptsUs
            lastPts = maxOf(lastPts, s.ptsUs)
            if (out.full || cutForRoom) nextPartAt(out, s)
        } else {
            soundUs = s.ptsUs
            lost(out, gaps!!.add(s.ptsUs))
        }
        out.record(
            ByteBuffer.allocate(15).put(RecordingFormat.REC_SAMPLE.toByte()).put((if (s.video) VIDEO_TRACK else AUDIO_TRACK).toByte())
                .put(if (s.key) 1 else 0).putLong(s.ptsUs).putInt(s.data.size).array(),
            s.data,
        )
    }

    /** So much sound is missing here, in microseconds: told with the video, wherever it is opened. */
    private fun lost(out: PartWriter, us: Long) {
        if (us > 0) out.record(RecordingFormat.lost(us))
    }

    /** The part is full: the next one begins with a picture that stands on its own, once the sound has come so far. */
    private fun nextPartAt(out: PartWriter, s: Sample) {
        if (s.key && (feed == null || cutWait.over(s.ptsUs, soundUs))) {
            if (cutForRoom) cutAt = out.current
            cutForRoom = false
            out.nextPart()
            askedForKeyFrame = false
        } else if (!askedForKeyFrame) {
            askedForKeyFrame = true
            video.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) })
        } else {
            // No stored piece may ever pass 4 GB, whatever the encoder does.
            check(out.current < 2 * partBytes) { "the encoder gives no key frames" }
        }
    }

    /** What every part begins with. */
    private fun prologue(part: Int): ByteArray {
        val b = ByteArrayOutputStream()
        val since = if (firstPts < 0) 0 else (lastPts - firstPts) / 1000
        b.write(ByteBuffer.allocate(9).put(RecordingFormat.REC_START.toByte()).putLong(startedAtMs + since).array())
        if (part > 1) b.write(ByteBuffer.allocate(3).put(RecordingFormat.REC_VIDEO_PART.toByte()).putShort(part.toShort()).array())
        where?.let { l ->
            b.write(
                ByteBuffer.allocate(RecordingFormat.PLACE_LEN).put(RecordingFormat.REC_PLACE.toByte())
                    .putDouble(l.latitude).putDouble(l.longitude)
                    .putDouble(if (l.hasAltitude()) l.altitude else Double.NaN)
                    .putFloat(if (l.hasAccuracy()) l.accuracy else Float.NaN).array(),
            )
        }
        for ((track, f) in tracks) b.write(trackRecord(track, f))
        return b.toByteArray()
    }

    private fun trackRecord(track: Int, f: MediaFormat): ByteArray {
        val isVideo = track == VIDEO_TRACK
        val csd = listOf("csd-0", "csd-1").mapNotNull { k ->
            f.getByteBuffer(k)?.let { b -> ByteArray(b.remaining()).also { b.duplicate().get(it) } }
        }
        val mime = (if (isVideo) PhoneOffer.mime(plan.hevc) else MediaFormat.MIMETYPE_AUDIO_AAC).toByteArray()
        val a = if (isVideo) f.getInteger(MediaFormat.KEY_WIDTH) else f.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        val b = if (isVideo) f.getInteger(MediaFormat.KEY_HEIGHT) else f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        val out = ByteArrayOutputStream()
        out.write(
            ByteBuffer.allocate(1 + 1 + 1 + 2).put(RecordingFormat.REC_TRACK.toByte()).put(track.toByte())
                .put(if (isVideo) 2 else 1).putShort(mime.size.toShort()).array(),
        )
        out.write(mime)
        out.write(ByteBuffer.allocate(4 + 4 + 2 + 1).putInt(a).putInt(b).putShort((if (isVideo) rotation else 0).toShort()).put(csd.size.toByte()).array())
        for (c in csd) {
            out.write(ByteBuffer.allocate(4).putInt(c.size).array())
            out.write(c)
        }
        if (isVideo && plan.tenBit) out.write(byteArrayOf(RecordingFormat.REC_COLOR.toByte(), track.toByte()) + HLG)
        return out.toByteArray()
    }

    private fun requestStop() {
        if (stopping) return
        stopping = true
        feed?.stop()
        try {
            video.signalEndOfInputStream()
        } catch (_: Exception) {
        }
    }

    /**
     * Finishes the files. Returns why recording ended early, if it did. A
     * storage slower than this waits goes on writing; until it is done, the
     * files stay in use ([onWriting]).
     */
    fun stop(): String? {
        requestStop()
        // The encoders have a limit ([EndLimit]). And up to 64 MB may still wait for a slow storage.
        drain?.join(EndLimit.ALL_MS + 25_000)
        return error
    }

    /** Before [start] succeeded: undo everything, leave no file. */
    fun abort() {
        stopping = true
        out?.let { o ->
            try {
                o.finish()
            } catch (_: Throwable) {
            }
            o.files.forEach { RecordingFormat.shred(it) }
            onWriting(emptyList())
        }
        release()
    }

    private fun release() {
        // Neither may be used any more when they are let go.
        feed?.quit()
        mic?.stop()
        feed?.join(1000)
        mic?.release()
        mic = null
        for (c in listOfNotNull(if (::video.isInitialized) video else null, audio)) {
            try {
                c.stop()
            } catch (_: Throwable) {
            }
            try {
                c.release()
            } catch (_: Throwable) {
            }
        }
        audio = null
        if (::inputSurface.isInitialized) inputSurface.release()
    }
}
