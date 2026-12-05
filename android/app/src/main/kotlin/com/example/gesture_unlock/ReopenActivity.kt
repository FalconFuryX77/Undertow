package com.example.gesture_unlock

import android.app.Activity
import android.app.ActivityManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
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
 */
class ReopenActivity : Activity() {
    companion object {
        /** Give up waiting after this long; the app is reopened either way. */
        private const val WAIT_MS = 4000L
        private const val POLL_MS = 50L
    }

    private val handler = Handler(Looper.getMainLooper())
    private var started = 0L

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        started = SystemClock.elapsedRealtime()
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
        if (mainProcessGone() || SystemClock.elapsedRealtime() - started > WAIT_MS) {
            finish()
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        } else {
            handler.postDelayed(::check, POLL_MS)
        }
    }

    private fun mainProcessGone(): Boolean {
        val am = getSystemService(ActivityManager::class.java) ?: return true
        val procs = am.runningAppProcesses ?: return true
        return procs.none { it.processName == packageName }
    }
}
