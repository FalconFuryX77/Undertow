package com.videotrimmer.local

/**
 * What the volume keys do while the hidden recorder is armed in "capture
 * keys" mode and the screen is off. Nothing here touches Android: the
 * service feeds it key events and carries out what it asks for, so the
 * rules can be tested on their own.
 *
 *  - **Up** starts a video, with sound, at once. Up again stops it.
 *  - **Down** takes a photo, at once. Every press takes another, also
 *    while a video or sound is recording.
 *  - **The assistant button** (if the vault allows it) records sound only,
 *    and stops it. During a video it does nothing: the video has the sound.
 *  - **Up while sound records** ends that file, and starts the video as
 *    soon as it is complete: only one thing can hold the microphone.
 *
 * One press, one action: nothing depends on how quickly two presses follow
 * each other, because phones don't report that reliably. There is no guard
 * against accidental presses either: an unwanted capture is cheaper than a
 * missed one.
 */
class CaptureKeys(private val actions: Actions) {
    /** What is known when a key asks for a photo, before the camera is even open. */
    object PhotoAtPress {
        /**
         * Why none can be taken now; null: it is tried. [size]: how large it
         * will be, null if that isn't known, or during a video if the camera
         * takes none beside it. [free]: what the phone has left, in bytes.
         */
        fun refusal(mayUseCamera: Boolean, duringVideo: Boolean, size: Pair<Int, Int>?, free: Long): String? = when {
            !mayUseCamera -> "camera permission missing"
            size == null -> if (duringVideo) "this camera takes no photos during such a video" else null
            !RecordingRoom.holdsPhoto(free, size.first, size.second) -> "storage full, no photo taken"
            else -> null
        }
    }

    interface Actions {
        /**
         * Takes a photo. False if that can't even be tried (no storage, no
         * camera permission). If it fails after that, [onPhotoFailed]
         * follows.
         */
        fun photo(): Boolean

        /**
         * Starts a video. False if that can't even be tried (no camera
         * permission, something else is recording). If the camera then
         * fails to start, [onStopped] follows.
         */
        fun startVideo(): Boolean

        /** Starts recording sound only. False if that can't be; [onStopped] follows if it ends by itself. */
        fun startAudio(): Boolean

        /** Asks the video or the sound to finish; [onStopped] follows when its file is complete. */
        fun stop()

        fun buzz(kind: Buzz)
    }

    /**
     * What is felt, in milliseconds: off, on, off, on... None can be taken
     * for another if a part of it is missed.
     */
    enum class Buzz(vararg val pattern: Long) {
        PHOTO(0, 25),
        VIDEO(0, 90),
        AUDIO(0, 25, 90, 25, 90, 25),
        STOP(0, 60, 120, 60),

        /** No photo: a rattle, no longer than the sound's ticks and no stronger than the two buzzes at a stop. */
        FAILED(0, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20),
    }

    enum class State {
        IDLE,
        VIDEO,
        AUDIO,

        /** The video is being finished. */
        STOPPING,

        /** The sound is being finished. */
        STOPPING_AUDIO,
    }

    var state = State.IDLE
        private set

    /** Up was pressed while sound recorded: a video follows it. */
    private var videoNext = false

    /** The button being held down, so its key repeats aren't taken for presses. */
    private var held = 0
    private var lastEventAt = 0L

    /**
     * A volume event as Android's VolumeProvider reports it: -1 down, +1 up,
     * and 0 when the button is let go. While a button is held Android repeats
     * its direction; only the first counts. Should a release ever go
     * unreported, the hold is forgotten after [HOLD_EXPIRES_MS] without
     * events (key repeats start after about 400 ms and come 50 ms apart).
     */
    fun onAdjust(direction: Int, nowMs: Long) {
        if (direction == 0) {
            held = 0
            return
        }
        val repeat = direction == held && nowMs - lastEventAt < HOLD_EXPIRES_MS
        held = direction
        lastEventAt = nowMs
        if (repeat) return
        if (direction < 0) down() else up()
    }

    /** One press of the assistant button. */
    fun assist() {
        when (state) {
            State.IDLE -> if (actions.startAudio()) {
                state = State.AUDIO
                actions.buzz(Buzz.AUDIO)
            }
            State.AUDIO -> {
                state = State.STOPPING_AUDIO
                actions.stop()
                actions.buzz(Buzz.STOP)
            }
            State.VIDEO, State.STOPPING, State.STOPPING_AUDIO -> Unit
        }
    }

    private fun down() = actions.buzz(if (actions.photo()) Buzz.PHOTO else Buzz.FAILED)

    /** A photo that was tried has failed. Its tick has been felt already, at the press. */
    fun onPhotoFailed() = actions.buzz(Buzz.FAILED)

    private fun up() {
        when (state) {
            State.IDLE -> if (actions.startVideo()) {
                state = State.VIDEO
                actions.buzz(Buzz.VIDEO)
            }
            State.VIDEO -> {
                state = State.STOPPING
                actions.stop()
                actions.buzz(Buzz.STOP)
            }
            State.STOPPING -> Unit // the last video is still being written
            State.AUDIO -> {
                videoNext = true
                state = State.STOPPING_AUDIO
                actions.stop() // no buzz yet: it comes when the video starts
            }
            State.STOPPING_AUDIO -> videoNext = true
        }
    }

    /** The video or sound has ended: by [Actions.stop], on its own (storage full), or it never started. */
    fun onStopped() {
        state = State.IDLE
        val video = videoNext
        videoNext = false
        if (video) up()
    }

    companion object {
        /** Longer than Android waits before the first key repeat (about 400 ms). */
        const val HOLD_EXPIRES_MS = 1000L
    }
}
