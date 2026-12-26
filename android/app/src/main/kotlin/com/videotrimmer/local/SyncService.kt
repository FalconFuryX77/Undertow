package com.videotrimmer.local

import android.app.ActivityManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.Process

/**
 * Keeps the app running when it is left while files come back from the
 * backup (KeepRunning in Dart). Without it Android takes the network from
 * an app that has been left within seconds, and freezes it after about a
 * minute: with the vault's keys in memory, and deaf to a hard shake.
 *
 * It does nothing but be there, with the processor kept awake: the files
 * come back in Dart, in this same process, under the cover. So it must never
 * outlive what it is there for. Whenever it ends without having been told to
 * (Android's time limit, a restriction the user set), Dart is told, closes
 * the vault and answers with [stop]; without that answer the process is
 * ended here. The same where Dart is gone but the process would live on:
 * the app swiped out of the list of recent apps, its screen closed by
 * Android ([MainActivity.onDestroy]).
 *
 * A service of type dataSync rather than a job for transfers the user
 * started (Android 14): Android runs such a job again later, in a new
 * process, which after a panic stop would start the app by itself.
 */
class SyncService : Service() {
    companion object {
        private const val NOTIFICATION_ID = 8

        /** The channel [RecorderService] uses too: one entry in Settings. */
        private const val CHANNEL_ID = "background"

        private const val LOOK_EVERY_MS = 4_000L
        private const val ANSWER_WITHIN_MS = 3_000L

        // All of it on the main thread.
        private val main = Handler(Looper.getMainLooper())
        private var service: SyncService? = null
        private var onEnded: (() -> Unit)? = null
        private var answer: ((Boolean) -> Unit)? = null
        private val die = Runnable { Process.killProcess(Process.myPid()) }

        /** Between [start] and [stop]. */
        var wanted = false
            private set

        /**
         * To be called with the app on screen. [answer]: whether the app is
         * kept running from now on. [ended]: it no longer is.
         */
        fun start(ctx: Context, ended: () -> Unit, answer: (Boolean) -> Unit) {
            wanted = true
            onEnded = ended
            main.removeCallbacks(die)
            if (service?.told == false) return answer(true)
            this.answer = answer
            // A plain start, which an app on screen may do: one that Android
            // refuses is then an answer, not a crash some seconds later.
            val started = try {
                !restricted(ctx) && ctx.startService(Intent(ctx, SyncService::class.java)) != null
            } catch (_: Exception) {
                false
            }
            if (!started) reply(false)
        }

        fun stop(ctx: Context) {
            wanted = false
            onEnded = null
            main.removeCallbacks(die)
            service?.told = true
            service = null
            ctx.stopService(Intent(ctx, SyncService::class.java))
            reply(false)
        }

        /**
         * Ends the process because its screen is gone. The service is
         * stopped first: Android calls it about that ([onTaskRemoved]), and
         * if the process dies before the call has returned, takes it for a
         * crash and starts the app again, by itself.
         */
        fun endProcess(ctx: Context) {
            ctx.stopService(Intent(ctx, SyncService::class.java))
            Process.killProcess(Process.myPid())
        }

        private fun reply(kept: Boolean) {
            val a = answer
            answer = null
            a?.invoke(kept)
        }

        /** The user has set the app's battery use to "Restricted". */
        private fun restricted(ctx: Context) = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
            ctx.getSystemService(ActivityManager::class.java).isBackgroundRestricted
    }

    /**
     * Nobody has to be told of the end: Dart knows, or asked for it, or was
     * never promised anything.
     */
    private var told = true
    private var started = false
    private val wakeLock by lazy {
        getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "files:sync")
            .apply { setReferenceCounted(false) }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        started = true
        if (!wanted || !goForeground()) {
            told = true
            stopSelf()
            reply(false)
            return START_NOT_STICKY
        }
        service = this
        told = false
        // With the screen off the processor would sleep, and with it the
        // transfer and the motion sensor.
        @Suppress("WakelockTimeout")
        wakeLock.acquire()
        main.removeCallbacks(look)
        main.postDelayed(look, LOOK_EVERY_MS)
        reply(true)
        // Not sticky: started again by Android, there would be nothing to keep.
        return START_NOT_STICKY
    }

    /** Android can also take a running service's standing away and say nothing. */
    private val look = object : Runnable {
        // The type is deprecated to start a service with, not as this answer.
        @Suppress("DEPRECATION")
        override fun run() {
            if (told) return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                foregroundServiceType == ServiceInfo.FOREGROUND_SERVICE_TYPE_NONE
            ) {
                ended()
            } else {
                main.postDelayed(this, LOOK_EVERY_MS)
            }
        }
    }

    /** Android's time limit (Android 15 and later: 6 hours in the background within 24). */
    override fun onTimeout(startId: Int, fgsType: Int) = ended()

    private fun ended() {
        if (told) return
        told = true
        main.postDelayed(die, ANSWER_WITHIN_MS)
        onEnded?.invoke()
    }

    /** Swiped out of the recent apps: Dart ends with the screen, but not this process. */
    override fun onTaskRemoved(rootIntent: Intent?) = endProcess(applicationContext)

    override fun onDestroy() {
        main.removeCallbacks(look)
        if (service === this) service = null
        if (told) {
            wakeLock.release()
        } else {
            // Awake until the vault has closed or the process has ended.
            wakeLock.acquire(ANSWER_WITHIN_MS + 2_000)
            ended()
        }
        if (!started) reply(false)
        super.onDestroy()
    }

    /**
     * As plain as [RecorderService]'s, under the name and icon the launcher
     * shows. On Android 13+ it is only in the system's list of active apps
     * unless notifications are allowed for the app; nobody is asked for that.
     */
    private fun goForeground(): Boolean = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Background tasks", NotificationManager.IMPORTANCE_MIN).apply {
                    setShowBadge(false)
                },
            )
        }
        @Suppress("DEPRECATION")
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            Notification.Builder(this).setPriority(Notification.PRIORITY_MIN)
        }
        val skin = packageManager.getActivityInfo(ComponentName(packageName, Skins.ALIASES.getValue(Skins.current(this))), 0)
        // What a tap on the launcher's icon does: the app as it was left,
        // which is the cover.
        val open = packageManager.getLaunchIntentForPackage(packageName)?.let {
            it.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED)
            PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE)
        }
        val n = builder
            .setSmallIcon(android.R.drawable.stat_notify_sync_noanim)
            .setLargeIcon(Icon.createWithResource(this, skin.iconResource))
            .setContentTitle(skin.loadLabel(packageManager))
            .setContentText("Running in the background")
            .setContentIntent(open)
            .setVisibility(Notification.VISIBILITY_SECRET) // not on the lock screen
            .setShowWhen(false)
            .setLocalOnly(true)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, n)
        }
        true
    } catch (_: Exception) {
        false // left meanwhile, or its time for today is used up
    }
}
