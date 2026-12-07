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
 * Where Orbot's HTTP tunnel is (P4, Stage 4b).
 *
 * Tor traffic goes to Orbot's HTTP tunnel on 127.0.0.1, and only when the
 * app `org.torproject.android` is installed with the signing certificate
 * seen when Tor was turned on for this vault ([decide]'s expectedSigner,
 * kept by the vault and the upload queue). Another app under Orbot's name
 * is refused.
 *
 * The port: Orbot 17.9.6 and later (September 2026) no longer answer other
 * apps (they removed the receiver for ACTION_START), and older ones answer
 * only with "Allow background starts" on, which is off by default. So in
 * almost every case the port is Orbot's fixed default, 8118, as before
 * Stage 4b ([Decision.Use] with confirmed = false). Only an older Orbot
 * that answers ON with a port is taken at its word (confirmed = true).
 *
 * What Android does not allow an app to check: which app sent a broadcast
 * (unless it opted in; on Android 14 and later an answer naming another
 * app is refused), or which app listens on a port of 127.0.0.1. So another
 * app could listen on 8118 (or answer in Orbot's place). With a pinned
 * server address it can't read or change the backup (the TLS key is
 * checked end to end); it sees the server's name and can block. See
 * docs/THREAT_MODEL.md, A6.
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

    /** Orbot's HTTP tunnel port unless it says otherwise (OrbotConstants.HTTP_PROXY_PORT_DEFAULT). */
    const val DEFAULT_HTTP_PORT = 8118

    /** How long to wait for an answer: current Orbot never answers, so keep it short. */
    const val ASK_TIMEOUT_MS = 1500L

    /** What came back to ACTION_START. [sender]: the sending app, if Android said. */
    data class Reply(val status: String?, val httpPort: Int?, val httpProxy: String?, val sender: String?)

    sealed class Decision {
        /** [confirmed]: Orbot itself named the port; otherwise it is the default. */
        data class Use(val port: Int, val confirmed: Boolean = true) : Decision()
        object NotInstalled : Decision()
        /** Orbot said it runs without an HTTP tunnel. */
        object NotRunning : Decision()
        /** An app other than the Orbot seen before, or an answer from another app. */
        object OtherApp : Decision()
    }

    /** Pure: what to do, given what was found. */
    fun decide(installedSigner: String?, expectedSigner: String?, reply: Reply?): Decision {
        if (installedSigner == null) return Decision.NotInstalled
        if (expectedSigner != null && !installedSigner.equals(expectedSigner, ignoreCase = true)) return Decision.OtherApp
        // No answer: current Orbot never answers other apps. The default port,
        // not confirmed; the caller checks something listens there.
        if (reply == null) return Decision.Use(DEFAULT_HTTP_PORT, confirmed = false)
        if (reply.sender != null && reply.sender != PACKAGE) return Decision.OtherApp
        // Not ON (OFF, STARTING, STARTS_DISABLED from an older Orbot with
        // background starts off): says nothing reliable about whether Tor is
        // up by now. The default port, not confirmed.
        if (reply.status != STATUS_ON) return Decision.Use(DEFAULT_HTTP_PORT, confirmed = false)
        val named = reply.httpPort ?: portOf(reply.httpProxy)
        if (named == null) return Decision.Use(DEFAULT_HTTP_PORT, confirmed = false)
        // ON, and the port it names is no port (its HTTP tunnel is off):
        // whatever listens on 8118 then is not Orbot.
        if (named !in 1..65535) return Decision.NotRunning
        return Decision.Use(named, confirmed = true)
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
    fun ask(ctx: Context, timeoutMs: Long = ASK_TIMEOUT_MS): Reply? {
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
            "confirmed" to ((d as? Decision.Use)?.confirmed == true),
        )
    }
}
