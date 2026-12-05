package com.example.gesture_unlock

/**
 * What the volume keys do while the hidden recorder is armed in "capture
 * keys" mode and the screen is off. Nothing here touches Android: the
 * service feeds it key events and carries out what it asks for, so the
 * rules can be tested on their own.
 *
 *  - **Down** takes a photo, at once. Every press takes another, also while
 *    something is recording.
 *  - **Up** starts an audio recording, at once. A second up within
 *    [upgradeWindowMs] turns it into a video.
 *  - **Up** again stops whatever is recording.
 *
 * There is no guard against accidental presses: an unwanted capture is
 * cheaper than a missed one.
 */
class CaptureKeys(
    private val actions: Actions,
    private val upgradeWindowMs: Long = 500,
) {
    interface Actions {
        fun photo()

        /** False if nothing started (no permission, microphone busy). */
        fun startAudio(): Boolean

        /**
         * Replaces the audio recording just started by a video. False if
         * that can't even be tried (no camera permission): the audio goes
         * on. If the camera then fails to start, [onVideoFailed] follows.
         */
        fun upgradeToVideo(): Boolean

        /** Asks the recording to finish; [onStopped] follows when it has. */
        fun stop()

        fun buzz(kind: Buzz)
    }

    enum class Buzz { PHOTO, AUDIO, VIDEO, STOP }

    enum class State { IDLE, AUDIO, VIDEO, STOPPING }

    var state = State.IDLE
        private set

    private var audioStartedAt = 0L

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
        if (direction < 0) down() else up(nowMs)
    }

    private fun down() {
        actions.photo()
        actions.buzz(Buzz.PHOTO)
    }

    private fun up(nowMs: Long) {
        when (state) {
            State.IDLE -> if (actions.startAudio()) {
                state = State.AUDIO
                audioStartedAt = nowMs
                actions.buzz(Buzz.AUDIO)
            }
            State.AUDIO -> if (nowMs - audioStartedAt <= upgradeWindowMs) {
                if (actions.upgradeToVideo()) {
                    state = State.VIDEO
                    actions.buzz(Buzz.VIDEO)
                }
                // Otherwise the audio goes on, and the next up stops it.
                audioStartedAt = Long.MIN_VALUE / 2
            } else {
                stop()
            }
            State.VIDEO -> stop()
            State.STOPPING -> Unit // the last recording is still being written
        }
    }

    private fun stop() {
        state = State.STOPPING
        actions.stop()
        actions.buzz(Buzz.STOP)
    }

    /**
     * The video that [Actions.upgradeToVideo] promised didn't start.
     * [audioGoesOn]: an audio recording was started in its place, and the
     * next up stops it; otherwise nothing is recording.
     */
    fun onVideoFailed(audioGoesOn: Boolean) {
        state = if (audioGoesOn) State.AUDIO else State.IDLE
        audioStartedAt = Long.MIN_VALUE / 2
    }

    /** The recording has ended, by [stop] or on its own (an error, storage full). */
    fun onStopped() {
        state = State.IDLE
    }

    companion object {
        /** Longer than Android waits before the first key repeat (about 400 ms). */
        const val HOLD_EXPIRES_MS = 1000L
    }
}
