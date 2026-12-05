package com.example.gesture_unlock

/**
 * What the volume keys do while the hidden recorder is armed in "capture
 * keys" mode and the screen is off. Nothing here touches Android: the
 * service feeds it key events and carries out what it asks for, so the
 * rules can be tested on their own.
 *
 *  - **Up** starts a video, with sound, at once. Up again stops it.
 *  - **Down** takes a photo, at once. Every press takes another, also
 *    while a video is recording.
 *
 * One press, one action: nothing depends on how quickly two presses follow
 * each other, because phones don't report that reliably. There is no guard
 * against accidental presses either: an unwanted capture is cheaper than a
 * missed one.
 */
class CaptureKeys(private val actions: Actions) {
    interface Actions {
        fun photo()

        /**
         * Starts a video. False if that can't even be tried (no camera
         * permission, something else is recording). If the camera then
         * fails to start, [onStopped] follows.
         */
        fun startVideo(): Boolean

        /** Asks the video to finish; [onStopped] follows when its file is complete. */
        fun stop()

        fun buzz(kind: Buzz)
    }

    enum class Buzz { PHOTO, VIDEO, STOP }

    enum class State { IDLE, VIDEO, STOPPING }

    var state = State.IDLE
        private set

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

    private fun down() {
        actions.photo()
        actions.buzz(Buzz.PHOTO)
    }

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
        }
    }

    /** The video has ended: by [Actions.stop], on its own (storage full), or it never started. */
    fun onStopped() {
        state = State.IDLE
    }

    companion object {
        /** Longer than Android waits before the first key repeat (about 400 ms). */
        const val HOLD_EXPIRES_MS = 1000L
    }
}
