package com.example.gesture_unlock

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Where Orbot's HTTP tunnel is, asked of Orbot itself (P4, Stage 4b).
 *
 * Before, the app sent Tor traffic to 127.0.0.1:8118 and trusted whatever
 * listened there. Now the port comes from Orbot's status broadcast (its
 * documented intent API: ACTION_START with our package name; Orbot answers
 * with ACTION_STATUS, its state and its proxy ports), and only when:
 *
 * - the app `org.torproject.android` is installed, and its signing
 *   certificate is the one seen when Tor was turned on for this vault
 *   ([decide]'s expectedSigner, kept by the vault and the upload queue);
 * - it says it is ON and gives a port;
 * - on Android 14 and later, the answer doesn't say it came from another
 *   app (Android names the sender only if the sender agreed to it).
 *
 * What Android does not allow an app to check: which app sent a broadcast
 * (unless it opted in), or which app owns a port on 127.0.0.1. So another
 * app could still answer in Orbot's place, or listen on the port Orbot
 * named. With a pinned server address it can't read or change the backup
 * (the TLS key is checked end to end); it can see the server's name and
 * block. See docs/THREAT_MODEL.md, A6.
 */
object TorProxy {
    const val PACKAGE = "org.torproject.android"
    const val ACTION_START = "org.torproject.android.intent.action.START"
    const val ACTION_STATUS = "org.torproject.android.intent.action.STATUS"
    const val EXTRA_PACKAGE_NAME = "org.torproject.android.intent.extra.PACKAGE_NAME"
    const val EXTRA_STATUS = "org.torproject.android.intent.extra.STATUS"
    const val EXTRA_HTTP_PORT = "org.torproject.android.intent.extra.HTTP_PROXY_PORT"
    const val EXTRA_HTTP_PROXY = "org.torproject.android.intent.extra.HTTP_PROXY"
    const val STATUS_ON = "ON"

    /** What came back to ACTION_START. [sender]: the sending app, if Android said. */
    data class Reply(val status: String?, val httpPort: Int?, val httpProxy: String?, val sender: String?)

    sealed class Decision {
        data class Use(val port: Int) : Decision()
        object NotInstalled : Decision()
        /** Not running, not answering, or no port given. */
        object NotRunning : Decision()
        /** An app other than the Orbot seen before, or an answer from another app. */
        object OtherApp : Decision()
    }

    /** Pure: what to do, given what was found. */
    fun decide(installedSigner: String?, expectedSigner: String?, reply: Reply?): Decision {
        if (installedSigner == null) return Decision.NotInstalled
        if (expectedSigner != null && !installedSigner.equals(expectedSigner, ignoreCase = true)) return Decision.OtherApp
        if (reply == null) return Decision.NotRunning
        if (reply.sender != null && reply.sender != PACKAGE) return Decision.OtherApp
        if (reply.status != STATUS_ON) return Decision.NotRunning
        val port = reply.httpPort ?: portOf(reply.httpProxy) ?: return Decision.NotRunning
        if (port !in 1..65535) return Decision.NotRunning
        return Decision.Use(port)
    }

    /** "http://127.0.0.1:8118" → 8118, for an Orbot that names the proxy instead. */
    fun portOf(proxy: String?): Int? {
        if (proxy == null) return null
        val m = Regex("^(?:https?://)?(?:127\\.0\\.0\\.1|localhost):(\\d{1,5})/?$").find(proxy.trim()) ?: return null
        return m.groupValues[1].toIntOrNull()
    }

    /** SHA-256 (hex) of Orbot's signing certificate, or null if it isn't installed. */
    fun signer(ctx: Context): String? {
        val pm = ctx.packageManager
        return try {
            val certs: List<ByteArray> = if (Build.VERSION.SDK_INT >= 28) {
                val info = pm.getPackageInfo(PACKAGE, PackageManager.GET_SIGNING_CERTIFICATES)
                val si = info.signingInfo ?: return null
                (if (si.hasMultipleSigners()) si.apkContentsSigners else si.signingCertificateHistory)
                    ?.map { it.toByteArray() } ?: return null
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(PACKAGE, PackageManager.GET_SIGNATURES).signatures?.map { it.toByteArray() } ?: return null
            }
            if (certs.isEmpty()) return null
            // The first (original) signer: stays the same across Orbot's own key rotations.
            MessageDigest.getInstance("SHA-256").digest(certs.first()).joinToString("") { "%02x".format(it) }
        } catch (_: PackageManager.NameNotFoundException) {
            null
        }
    }

    /** Asks Orbot for its status; waits up to [timeoutMs]. Null if no answer. Not on the main thread. */
    fun ask(ctx: Context, timeoutMs: Long = 5000): Reply? {
        check(android.os.Looper.myLooper() != android.os.Looper.getMainLooper()) { "TorProxy.ask on the main thread" }
        val app = ctx.applicationContext
        val reply = java.util.concurrent.atomic.AtomicReference<Reply?>(null)
        val done = CountDownLatch(1)
        val thread = HandlerThread("tor-status").apply { start() }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context, intent: Intent) {
                if (intent.action != ACTION_STATUS) return
                val sender = if (Build.VERSION.SDK_INT >= 34) sentFromPackage else null
                val port = if (intent.hasExtra(EXTRA_HTTP_PORT)) intent.getIntExtra(EXTRA_HTTP_PORT, -1) else null
                val r = Reply(intent.getStringExtra(EXTRA_STATUS), port, intent.getStringExtra(EXTRA_HTTP_PROXY), sender)
                // Orbot sends STARTING before ON: wait for ON (or the timeout).
                if (r.status == STATUS_ON || reply.get() == null) reply.set(r)
                if (r.status == STATUS_ON) done.countDown()
            }
        }
        val filter = IntentFilter(ACTION_STATUS)
        val handler = Handler(thread.looper)
        try {
            if (Build.VERSION.SDK_INT >= 33) {
                app.registerReceiver(receiver, filter, null, handler, Context.RECEIVER_EXPORTED)
            } else {
                app.registerReceiver(receiver, filter, null, handler)
            }
            app.sendBroadcast(Intent(ACTION_START).setPackage(PACKAGE).putExtra(EXTRA_PACKAGE_NAME, app.packageName))
            done.await(timeoutMs, TimeUnit.MILLISECONDS)
        } finally {
            try {
                app.unregisterReceiver(receiver)
            } catch (_: Exception) {
            }
            thread.quitSafely()
        }
        return reply.get()
    }

    /** For the vault (Dart): what Orbot is, and where its tunnel is. */
    fun query(ctx: Context, expectedSigner: String?): Map<String, Any?> {
        // It may wait seconds for Orbot: never on the main thread.
        check(android.os.Looper.myLooper() != android.os.Looper.getMainLooper()) { "TorProxy.query on the main thread" }
        val signer = signer(ctx)
        val reply = if (signer == null) null else ask(ctx)
        val d = decide(signer, expectedSigner, reply)
        return mapOf(
            "installed" to (signer != null),
            "signer" to signer,
            "decision" to when (d) {
                is Decision.Use -> "use"
                Decision.NotInstalled -> "notInstalled"
                Decision.NotRunning -> "notRunning"
                Decision.OtherApp -> "otherApp"
            },
            "httpPort" to (d as? Decision.Use)?.port,
        )
    }
}
