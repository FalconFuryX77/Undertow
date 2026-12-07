package com.example.gesture_unlock

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.os.Build
import org.json.JSONObject

/**
 * The opt-in Android notification about erase orders (Stage 4d's last
 * part). Off by default and marked "not recommended" in the vault: by
 * default a notice about an order appears only inside the vault. When the
 * vault has turned it on (`notify` in the listener's state), the locked
 * listener posts one notification per order it meets: an order it ignored
 * (another key, another phone, past its day), or one it carried out.
 *
 * The text is the cover's, not the vault's: it never says vault, erase,
 * order or backup.
 */
object OrderNotice {
    const val CHANNEL_ID = "updates"
    private const val NOTIFICATION_ID = 4407

    /** What the notification says, by what happened (under the app's own name). */
    const val TEXT_IGNORED = "A request could not be completed."
    const val TEXT_DONE = "Cleanup started."

    /**
     * The locked listener met an order it does not carry out: noted in
     * [listen] for the vault to show (`ignored`), with the check-in time.
     * True if a notification is to be posted for it (see [shouldPost]).
     */
    fun recordIgnored(listen: JSONObject, orderId: String, now: Long): Boolean {
        listen.put("ignored", orderId)
        listen.put("last", now)
        return shouldPost(listen, orderId)
    }

    /**
     * Whether to post for [orderId], and if so notes it in [listen] (the
     * caller saves the state): only when the vault turned notifications
     * on, and only once per order.
     */
    fun shouldPost(listen: JSONObject, orderId: String): Boolean {
        if (!listen.optBoolean("notify", false)) return false
        if (listen.optString("notified", "") == orderId) return false
        listen.put("notified", orderId)
        return true
    }

    fun post(ctx: Context, text: String) {
        try {
            val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                nm.createNotificationChannel(NotificationChannel(CHANNEL_ID, "Updates", NotificationManager.IMPORTANCE_DEFAULT))
            }
            val open = android.app.PendingIntent.getActivity(
                ctx, 0,
                Intent(ctx, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                android.app.PendingIntent.FLAG_IMMUTABLE,
            )
            @Suppress("DEPRECATION")
            val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) Notification.Builder(ctx, CHANNEL_ID) else Notification.Builder(ctx)
            nm.notify(
                NOTIFICATION_ID,
                b.setContentTitle(ctx.applicationInfo.loadLabel(ctx.packageManager))
                    .setContentText(text)
                    .setSmallIcon(android.R.drawable.stat_notify_sync_noanim)
                    .setContentIntent(open)
                    .setAutoCancel(true)
                    .build(),
            )
        } catch (_: Exception) {
            // Not allowed (Android 13+ without the permission), or no
            // manager: nothing is shown, as by default.
        }
    }
}
