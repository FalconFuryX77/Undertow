package com.videotrimmer.local

import android.app.Activity
import android.app.ActivityManager
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock

/**
 * Shown for a moment when the vault locks while the app is on screen, so
 * the app's main process can end without the app disappearing.
 *
 * The main process holds the keys of an open vault, and Dart can't promise
 * that every copy of them is gone from memory, so on every lock that
 * process ends (see MainActivity.endProcess). If it simply ended while on
 * screen, Android would drop the app and show the home screen. Instead the
 * main process opens this screen on top of itself, in the recorder's
 * process (which never holds a vault key), and ends once it has been
 * stopped and its state saved. This screen looks like the app's own launch
 * screen; once the main process is gone it closes, and Android starts the
 * app again below it, at the cover. To the user it looks like the app
 * starting: the cover, the launch screen for a moment, the cover.
 *
 * On a slow device Android may take longer to stop the app's screen than
 * the main process waits. It then drops that screen, and nothing is left
 * below this one: this one starts the app itself, as its icon would
 * ([ReopenRule]). If the main process is still there after [WAIT_MS], this
 * one ends it.
 */
class ReopenActivity : Activity() {
    companion object {
        /** The longest the main process may take to end by itself. */
        private const val WAIT_MS = 4000L

        /** Give up after this long; the app is reopened either way. */
        private const val GIVE_UP_MS = 6000L
        private const val POLL_MS = 50L
    }

    private val handler = Handler(Looper.getMainLooper())
    private var started = 0L

    /** The process to wait for. Not one that starts later: the upload
     *  queue's, which is empty and may work on. */
    private var ending: Int? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        started = SystemClock.elapsedRealtime()
        ending = mainProcess()
    }

    override fun onResume() {
        super.onResume()
        handler.post(::check)
    }

    override fun onPause() {
        handler.removeCallbacksAndMessages(null)
        super.onPause()
    }

    private fun check() {
        if (isFinishing) return
        val waited = SystemClock.elapsedRealtime() - started
        val main = ending
        if (main == null || main != mainProcess() || waited > GIVE_UP_MS) {
            // A moment later Android has also dropped the screen, if it does
            // and is not slow (ReopenRule).
            handler.postDelayed(::reopen, POLL_MS)
            return
        }
        if (waited > WAIT_MS) Process.killProcess(main)
        handler.postDelayed(::check, POLL_MS)
    }

    private fun reopen() {
        if (isFinishing) return
        val since = if (intent.hasExtra(ReopenRule.SINCE)) intent.getLongExtra(ReopenRule.SINCE, 0) else null
        if (ReopenRule.startsApp(since, SystemClock.elapsedRealtime(), isTaskRoot)) {
            try {
                // The flag: in place of all that is left of the app's task,
                // a screen Android has yet to drop and this one. Without it
                // an app that was opened by its icon would not start: its
                // task has the same intent, so Android would only show that.
                packageManager.getLaunchIntentForPackage(packageName)
                    ?.addFlags(Intent.FLAG_ACTIVITY_CLEAR_TASK)
                    ?.let(::startActivity)
            } catch (_: Exception) {
            }
        }
        finish()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }

    /** The main process's id; null once it is gone. */
    private fun mainProcess(): Int? {
        val am = getSystemService(ActivityManager::class.java) ?: return null
        return am.runningAppProcesses?.firstOrNull { it.processName == packageName }?.pid
    }
}

/** Whether [ReopenActivity] has to start the app, or Android brings it back by itself. Pure, for ReopenRuleTest. */
object ReopenRule {
    /**
     * In [ReopenActivity]'s intent: when it was opened, by the clock that
     * can't be set. Nothing is said of why.
     */
    const val SINCE = "since"

    /** The main process waits this long for its screen to be stopped, and then ends without. */
    const val LIMIT_MS = 3000L

    /**
     * [alone]: no screen is left below. One that is still there says
     * nothing if the main process took until its limit: its state was not
     * saved, and a slow Android drops it only later. Should it have been
     * saved just before, the app starts all the same, but at the cover even
     * if it was to come back at the PIN screen.
     */
    fun startsApp(since: Long?, now: Long, alone: Boolean): Boolean =
        alone || (since != null && now - since >= LIMIT_MS)
}
