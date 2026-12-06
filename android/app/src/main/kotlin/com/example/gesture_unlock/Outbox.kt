package com.example.gesture_unlock

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.URL
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLPeerUnverifiedException
import javax.net.ssl.X509TrustManager

/**
 * Uploading while the vault is locked (SYNC_DESIGN §9, option B).
 *
 * While a vault is open and can't reach its server, backup seals what it
 * would have sent (pieces and log records, already encrypted under the
 * vault's keys) into this queue. A background job then sends them whenever
 * a network appears, holding only an upload-only token: it can add pieces
 * and log records to the account, and read, list or delete nothing. It has
 * no vault key, file name or anything readable.
 *
 * On disk: `no_backup/rc/` with a state file (server, token, the queue's
 * order) sealed under a hardware-keystore key that needs no unlock (it has
 * to work while locked), and one file per queued item.
 *
 * The emergency stop ([stop]: "Clear cache" in the cover app, or the stop
 * code on the lock screen) shreds the queue, the state and the key, and
 * cancels the job. It touches nothing in the vault or on the server.
 */
class Outbox(context: Context) {
    companion object {
        private const val KEY_ALIAS = "rc0"
        // Must stay equal to SyncApi.userAgent (packages/sync_core/lib/src/api.dart).
        private const val USER_AGENT = "okhttp/4.12.0"
        const val WORK = "render-cache"
        /** The queue may use at most this, or a tenth of the free space. */
        const val MAX_BYTES = 1L shl 30
        /** And always leaves this much free on the phone. */
        const val MIN_FREE = 2L shl 30
        val lock = Any()
        private val calls = Executors.newSingleThreadExecutor()
        private val random = SecureRandom()

        fun dir(c: Context) = File(c.noBackupFilesDir, "rc")

        /**
         * Through Tor when the vault's switch says so, and always for an
         * onion address: it exists only inside Tor, and sent directly its
         * name would go to the network's own lookup.
         */
        fun viaTor(switch: Boolean, host: String?) = switch || (host ?: "").lowercase().endsWith(".onion")
    }

    private val ctx = context.applicationContext
    private val dir = dir(ctx)
    private val qdir = File(dir, "q")
    private val stateFile = File(dir, "s")

    // ── State, sealed under the keystore key ──

    private fun key(create: Boolean): SecretKey? {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        if (!create) return null
        val g = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        g.init(
            KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return g.generateKey()
    }

    private fun load(): JSONObject? {
        if (!stateFile.exists()) return null
        val k = key(false) ?: return null
        return try {
            val raw = stateFile.readBytes()
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, k, GCMParameterSpec(128, raw, 0, 12))
            JSONObject(String(c.doFinal(raw, 12, raw.size - 12), Charsets.UTF_8))
        } catch (e: Exception) {
            null
        }
    }

    private fun save(s: JSONObject) {
        dir.mkdirs()
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, key(true))
        val sealed = c.iv + c.doFinal(s.toString().toByteArray(Charsets.UTF_8))
        val tmp = File(dir, "s.tmp")
        tmp.writeBytes(sealed)
        if (!tmp.renameTo(stateFile)) {
            stateFile.delete()
            tmp.renameTo(stateFile)
        }
    }

    private fun entries(s: JSONObject): JSONArray = s.optJSONArray("entries") ?: JSONArray().also { s.put("entries", it) }

    private fun pendingBytes(s: JSONObject): Long {
        val e = entries(s)
        var n = 0L
        for (i in 0 until e.length()) n += e.getJSONObject(i).getLong("s")
        return n
    }

    private fun cap(): Long = minOf(MAX_BYTES, dir.apply { mkdirs() }.usableSpace / 10)

    // ── Calls from the vault ──

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        // Flutter calls this on the main thread: everything runs on [calls].
        calls.execute {
            try {
                // Asking Orbot waits up to seconds for its answer: not under
                // the queue's lock, which the background job also takes.
                val out: Any? = if (call.method == "orbot") TorProxy.query(ctx, call.argument<String>("signer")) else synchronized(lock) {
                    when (call.method) {
                        "status" -> status()
                        "arm" -> {
                            arm(
                                call.argument<String>("server")!!,
                                call.argument<Boolean>("tor") == true,
                                call.argument<String>("token")!!,
                                (call.argument<Number>("expires")!!).toLong(),
                                call.argument<String>("arm")!!,
                                call.argument<ByteArray>("stop"),
                                call.argument<List<String>>("pins") ?: emptyList(),
                                call.argument<String>("torSigner"),
                            )
                            null
                        }
                        "enqueue" -> enqueue(
                            call.argument<Boolean>("log") == true,
                            call.argument<String>("id"),
                            (call.argument<Number>("counter") ?: 0).toInt(),
                            call.argument<ByteArray>("data")!!,
                        )
                        "entries" -> listEntries()
                        "read" -> File(qdir, call.argument<String>("name")!!).readBytes()
                        "remove" -> {
                            remove(call.argument<String>("name")!!)
                            null
                        }
                        "setStop" -> {
                            val s = load() ?: throw IllegalStateException("not armed")
                            val tag = call.argument<ByteArray>("tag")
                            if (tag == null) s.remove("stop") else s.put("stop", b64(tag))
                            save(s)
                            null
                        }
                        "setTor" -> {
                            val s = load() ?: throw IllegalStateException("not armed")
                            s.put("tor", call.argument<Boolean>("tor") == true)
                            call.argument<String>("torSigner")?.let { s.put("torSigner", it) }
                            save(s)
                            null
                        }
                        "stopIfMatches" -> stopIfMatches(call.argument<ByteArray>("tag")!!)
                        "stop" -> {
                            stop()
                            null
                        }
                        // How a request to this host would be sent (device tests).
                        "viaTor" -> viaTor(call.argument<Boolean>("tor") == true, call.argument<String>("host"))
                        "kick" -> {
                            kick()
                            null
                        }
                        else -> throw UnsupportedOperationException(call.method)
                    }
                }
                android.os.Handler(android.os.Looper.getMainLooper()).post { result.success(out) }
            } catch (e: Exception) {
                android.os.Handler(android.os.Looper.getMainLooper()).post { result.error("outbox", e.message, null) }
            }
        }
    }

    private fun status(): Map<String, Any?> {
        val s = load() ?: return mapOf("armed" to false)
        return mapOf(
            "armed" to true,
            "arm" to s.optString("arm"),
            "expires" to s.optLong("expires"),
            "count" to entries(s).length(),
            "bytes" to pendingBytes(s),
            "cap" to cap(),
            "stop" to s.has("stop"),
            "tor" to s.optBoolean("tor"),
            // A refusal the background job met, for the vault to show: "pin"
            // (the server's key is not the pinned one), "cert" (a certificate
            // it refused), "orbot" (not the Orbot seen before). Kept until the
            // vault re-arms the queue (after showing it); the job goes on
            // trying meanwhile.
            "refused" to s.optString("refused", "").ifEmpty { null },
        )
    }

    private fun arm(
        server: String,
        tor: Boolean,
        token: String,
        expires: Long,
        arm: String,
        stop: ByteArray?,
        pins: List<String>,
        torSigner: String?,
    ) {
        val s = load() ?: JSONObject()
        s.put("server", server.substringBefore('#').trimEnd('/'))
        s.put("tor", tor)
        s.put("pins", JSONArray(pins))
        if (torSigner != null) s.put("torSigner", torSigner) else s.remove("torSigner")
        s.remove("refused")
        s.put("token", token)
        s.put("expires", expires)
        s.put("arm", arm)
        if (stop != null) s.put("stop", b64(stop))
        entries(s)
        save(s)
        schedule()
    }

    /** False if the queue is full (see [MAX_BYTES], [MIN_FREE]). */
    private fun enqueue(log: Boolean, id: String?, counter: Int, data: ByteArray): Boolean {
        val s = load() ?: throw IllegalStateException("not armed")
        if (pendingBytes(s) + data.size > cap() || dir.usableSpace - data.size < MIN_FREE) return false
        qdir.mkdirs()
        val name = ByteArray(12).also { random.nextBytes(it) }.joinToString("") { "%02x".format(it) }
        File(qdir, name).writeBytes(data)
        entries(s).put(
            JSONObject().put("n", name).put("k", if (log) "l" else "p").put("id", id ?: "").put("c", counter).put("s", data.size.toLong()),
        )
        save(s)
        return true
    }

    private fun listEntries(): List<Map<String, Any>> {
        val s = load() ?: return emptyList()
        val e = entries(s)
        return (0 until e.length()).map {
            val o = e.getJSONObject(it)
            mapOf("name" to o.getString("n"), "log" to (o.getString("k") == "l"), "id" to o.getString("id"), "counter" to o.getInt("c"), "size" to o.getLong("s"))
        }
    }

    private fun remove(name: String) {
        val s = load() ?: return
        val e = entries(s)
        val kept = JSONArray()
        for (i in 0 until e.length()) if (e.getJSONObject(i).getString("n") != name) kept.put(e.getJSONObject(i))
        s.put("entries", kept)
        save(s)
        File(qdir, name).delete()
    }

    private fun stopIfMatches(tag: ByteArray): Boolean {
        val s = load() ?: return false
        val stored = s.optString("stop", "")
        if (stored.isEmpty()) return false
        if (!MessageDigest.isEqual(Base64.decode(stored, Base64.NO_WRAP), tag)) return false
        stop()
        return true
    }

    /** The emergency stop: queue, state and key gone, job cancelled. */
    fun stop() {
        synchronized(lock) {
            val wm = WorkManager.getInstance(ctx)
            wm.cancelUniqueWork(WORK)
            wm.cancelUniqueWork("$WORK-now")
            wm.pruneWork()
            qdir.listFiles()?.forEach { RecordingFormat.shred(it) }
            if (stateFile.exists()) RecordingFormat.shred(stateFile)
            dir.deleteRecursively()
            try {
                KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(KEY_ALIAS)
            } catch (_: Exception) {
            }
        }
    }

    private fun constraints() = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

    private fun schedule() {
        WorkManager.getInstance(ctx).enqueueUniquePeriodicWork(
            WORK,
            ExistingPeriodicWorkPolicy.KEEP,
            PeriodicWorkRequestBuilder<OutboxWorker>(15, TimeUnit.MINUTES).setConstraints(constraints()).build(),
        )
    }

    /** Send what's queued as soon as there's a network. */
    fun kick() {
        if (!stateFile.exists()) return
        WorkManager.getInstance(ctx).enqueueUniqueWork(
            "$WORK-now",
            ExistingWorkPolicy.REPLACE,
            OneTimeWorkRequestBuilder<OutboxWorker>().setConstraints(constraints()).build(),
        )
    }

    // ── The background job ──

    enum class Run { DONE, RETRY }

    /**
     * Sends the queue in order. Never reads anything back from the server.
     *
     * One pass at a time: the one-off job ([kick]) and the periodic one can
     * be started together, and before this both sent the same pieces (each
     * piece twice, seen on the emulator). A job that finds another pass
     * running retries later, by when that pass has emptied the queue or
     * stopped. The gate is a file lock, so it holds across processes too.
     */
    fun upload(): Run {
        if (!stateFile.exists()) return Run.DONE
        return try {
            UploadGate(File(dir, "l")).runIfFree(Run.RETRY) { uploadQueue() }
        } catch (_: java.io.IOException) {
            Run.DONE // the queue was wiped meanwhile (the emergency stop)
        }
    }

    private fun uploadQueue(): Run {
        var proxy: Proxy? = null
        var proxyKnown = false
        while (true) {
            val (s, entry) = synchronized(lock) {
                val s = load() ?: return Run.DONE
                val e = entries(s)
                if (e.length() == 0) return Run.DONE
                s to e.getJSONObject(0)
            }
            if (s.optLong("expires") < System.currentTimeMillis()) return Run.DONE // renewed at the next unlock
            if (!proxyKnown) {
                val host = try {
                    URL(s.getString("server")).host
                } catch (_: Exception) {
                    null
                }
                if (viaTor(s.optBoolean("tor"), host)) {
                    when (val d = TorProxy.decide(TorProxy.signer(ctx), s.optString("torSigner", "").ifEmpty { null }, TorProxy.ask(ctx))) {
                        is TorProxy.Decision.Use -> proxy = Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", d.port))
                        // Nothing goes through it; noted for the vault, tried
                        // again later (as a refused certificate, below).
                        TorProxy.Decision.OtherApp -> {
                            refuse("orbot")
                            return Run.RETRY
                        }
                        // Not installed or not running: as with no network, later.
                        else -> return Run.RETRY
                    }
                }
                proxyKnown = true
            }
            val name = entry.getString("n")
            val file = File(qdir, name)
            if (!file.exists()) {
                synchronized(lock) { remove(name) }
                continue
            }
            val data = file.readBytes()
            val code: Int
            val body: String
            try {
                val (c, b) = if (entry.getString("k") == "p") {
                    send(s, proxy, "PUT", "/v1/pieces/${entry.getString("id")}", data, "application/octet-stream", sha256Header(data))
                } else {
                    val json = JSONObject().put("counter", entry.getInt("c")).put("record", b64(data)).toString()
                    send(s, proxy, "POST", "/v1/log", json.toByteArray(), "application/json", null)
                }
                code = c
                body = b
            } catch (e: Exception) {
                // A certificate refused: nothing was sent (the check is in the
                // handshake). It is noted for the vault to show at its next
                // unlock, and the job tries again later, with WorkManager's
                // backoff, on this network or the next: a Wi-Fi login page
                // answers with its own certificate, and stopping for good
                // there would end uploading from a phone that may never be
                // unlocked again. A later success keeps the note.
                val refusal = OutboxHttp.refusal(e)
                if (refusal != null) {
                    refuse(refusal)
                    return Run.RETRY
                }
                return Run.RETRY // no network, a drop, or Tor not running
            }
            when {
                code in 200..299 -> synchronized(lock) { remove(name) }
                code == 409 && entry.getString("k") == "l" -> {
                    // Already appended (an earlier reply was lost): drop it.
                    // A gap instead means something before it is missing:
                    // leave it for the vault to sort out at its next unlock.
                    val expected = Regex("\"expected\"\\s*:\\s*(\\d+)").find(body)?.groupValues?.get(1)?.toIntOrNull()
                    if (expected != null && expected > entry.getInt("c")) synchronized(lock) { remove(name) } else return Run.DONE
                }
                code == 401 || code == 403 -> return Run.DONE // token revoked or expired
                code >= 500 || code == 408 || code == 429 -> return Run.RETRY
                else -> return Run.DONE
            }
        }
    }

    private fun refuse(kind: String) {
        synchronized(lock) {
            val s = load() ?: return
            s.put("refused", kind)
            save(s)
        }
    }

    private fun send(s: JSONObject, proxy: Proxy?, method: String, path: String, data: ByteArray, type: String, digest: String?): Pair<Int, String> {
        val url = URL(s.getString("server") + path)
        val headers = mutableMapOf(
            // The default would name the phone's model and Android build.
            "User-Agent" to USER_AGENT,
            "Authorization" to "Bearer ${s.getString("token")}",
            "Content-Type" to type,
        )
        if (digest != null) headers["Content-Digest"] = digest
        val pins = s.optJSONArray("pins")?.let { a -> (0 until a.length()).map { a.getString(it) } } ?: emptyList()
        return OutboxHttp.send(url, proxy, method, data, headers, pins = Pins.decode(pins))
    }

    private fun sha256Header(data: ByteArray) = "sha-256=:${b64(MessageDigest.getInstance("SHA-256").digest(data))}:"

    private fun b64(b: ByteArray) = Base64.encodeToString(b, Base64.NO_WRAP)
}

/**
 * One request of the background job, with a deadline on the whole of it.
 *
 * A socket write has no timeout of its own, and the read timeout only starts
 * once the request is sent. Before this, a connection that went quiet
 * mid-upload (the other end gone without the phone being told, as happens
 * on mobile networks) could hold the job indefinitely: on the emulator,
 * after a lock ended the process mid-upload, the restarted job sent part of
 * the queue and then sent nothing for over six minutes while WorkManager
 * still counted it as running, with a half-closed connection open (most
 * likely blocked in a write; not confirmed with a stack dump). Now the job
 * gives the request up at its deadline and is retried. Connections are not
 * kept for reuse, so a request never starts on one the other end has
 * already dropped.
 */
object OutboxHttp {
    /** Every request gets this long, plus [MS_PER_KIB] per KiB sent. */
    const val BASE_DEADLINE_MS = 60_000L
    /** 8 ms per KiB: the deadline allows for at least 128 KB/s. */
    const val MS_PER_KIB = 8L

    // The request runs on a thread of its own and the job waits for it with
    // a deadline: a blocked socket write can't be interrupted, and whether
    // closing the connection from another thread unblocks it depends on
    // the HTTP stack (on a desktop JVM it does not).
    private val requests = Executors.newCachedThreadPool { r -> Thread(r, "outbox-request").apply { isDaemon = true } }

    fun deadlineFor(bytes: Int, base: Long = BASE_DEADLINE_MS) = base + (bytes / 1024L) * MS_PER_KIB

    /**
     * Whether [e] is a certificate being refused, and which kind: "pin" (the
     * server's key is not one of the pins), "cert" (a certificate the phone
     * doesn't trust, or not for this name), or null (anything else: a
     * network problem).
     */
    fun refusal(e: Throwable): String? {
        var c: Throwable? = e
        var cert = false
        var depth = 0
        while (c != null && depth++ < 12) {
            if (c is Pins.Mismatch) return "pin"
            if (c is CertificateException || c is java.security.cert.CertPathValidatorException ||
                c is java.security.cert.CertPathBuilderException || c is SSLPeerUnverifiedException
            ) cert = true
            c = c.cause
        }
        return if (cert) "cert" else null
    }

    /**
     * [pins]: SHA-256s of the server's public key (see [Pins]). With any,
     * an https connection is accepted only from a server presenting one of
     * them, checked during the handshake, before a byte of the request
     * (headers, login) is written; a certificate the phone doesn't
     * otherwise trust is fine then (the pin is the stronger check).
     */
    fun send(
        url: URL,
        proxy: Proxy?,
        method: String,
        data: ByteArray,
        headers: Map<String, String>,
        deadlineMs: Long = deadlineFor(data.size),
        pins: List<ByteArray> = emptyList(),
    ): Pair<Int, String> {
        val conn = (if (proxy != null) url.openConnection(proxy) else url.openConnection()) as HttpURLConnection
        if (pins.isNotEmpty()) {
            val tls = conn as? HttpsURLConnection ?: throw java.io.IOException("a pinned address must be https")
            tls.sslSocketFactory = Pins.socketFactory(pins)
            tls.hostnameVerifier = javax.net.ssl.HostnameVerifier { _, _ -> true }
        }
        val call = requests.submit(
            java.util.concurrent.Callable {
                conn.requestMethod = method
                conn.connectTimeout = 30_000
                conn.readTimeout = 60_000
                conn.doOutput = true
                conn.setFixedLengthStreamingMode(data.size)
                conn.setRequestProperty("Connection", "close")
                for ((k, v) in headers) conn.setRequestProperty(k, v)
                conn.outputStream.use { it.write(data) }
                val code = conn.responseCode
                val body = (if (code >= 400) conn.errorStream else conn.inputStream)?.use { String(it.readBytes()) } ?: ""
                code to body
            },
        )
        try {
            return call.get(deadlineMs, TimeUnit.MILLISECONDS)
        } catch (e: java.util.concurrent.TimeoutException) {
            throw java.io.IOException("no answer within $deadlineMs ms")
        } catch (e: java.util.concurrent.ExecutionException) {
            throw (e.cause as? Exception) ?: java.io.IOException(e.cause)
        } finally {
            call.cancel(true)
            try {
                conn.disconnect()
            } catch (_: Exception) {
            }
        }
    }
}

/**
 * Lets one upload pass run at a time. A lock on [file]: held by another
 * process, or by another job in this one (OverlappingFileLockException),
 * the pass doesn't run and [busy] is returned. The file is never created
 * where its folder is gone (the queue was wiped): that is an IOException.
 */
class UploadGate(private val file: File) {
    fun <T> runIfFree(busy: T, block: () -> T): T {
        java.io.RandomAccessFile(file, "rw").use { raf ->
            val held = try {
                raf.channel.tryLock()
            } catch (_: java.nio.channels.OverlappingFileLockException) {
                null
            } ?: return busy
            try {
                return block()
            } finally {
                try {
                    held.release()
                } catch (_: Exception) {
                }
            }
        }
    }
}

/** WorkManager's entry point for [Outbox.upload]. */
class OutboxWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result = when (Outbox(applicationContext).upload()) {
        Outbox.Run.DONE -> Result.success()
        Outbox.Run.RETRY -> Result.retry()
    }
}

/**
 * Certificate pinning for the background job (Stage 4b, N3): the same pins,
 * in the same form, as the vault's own connections (sync_core net.dart).
 */
object Pins {
    /** The server's key is not one of the pins. */
    class Mismatch : CertificateException("the server key is not the one this vault was given")

    /** base64 or base64url, padding optional; anything else is dropped. */
    fun decode(pins: List<String>): List<ByteArray> = pins.mapNotNull { p ->
        val b = base64(p.trim().replace('-', '+').replace('_', '/').trimEnd('='))
        if (b != null && b.size == 32) b else null
    }

    private const val ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

    /** Unpadded standard base64; null if it isn't. (java.util.Base64 needs Android 8.) */
    fun base64(t: String): ByteArray? {
        if (t.length % 4 == 1) return null
        val out = java.io.ByteArrayOutputStream()
        var acc = 0
        var bits = 0
        for (ch in t) {
            val v = ALPHABET.indexOf(ch)
            if (v < 0) return null
            acc = (acc shl 6) or v
            bits += 6
            if (bits >= 8) {
                bits -= 8
                out.write((acc shr bits) and 0xff)
            }
        }
        return out.toByteArray()
    }

    /** SHA-256 of the certificate's SubjectPublicKeyInfo. */
    fun of(cert: X509Certificate): ByteArray = MessageDigest.getInstance("SHA-256").digest(cert.publicKey.encoded)

    fun trustManager(pins: List<ByteArray>) = object : X509TrustManager {
        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
            val leaf = chain?.firstOrNull() ?: throw Mismatch()
            val h = of(leaf)
            if (pins.none { MessageDigest.isEqual(it, h) }) throw Mismatch()
        }

        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) =
            throw CertificateException("not a server")

        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
    }

    fun socketFactory(pins: List<ByteArray>): javax.net.ssl.SSLSocketFactory =
        SSLContext.getInstance("TLS").apply { init(null, arrayOf(trustManager(pins)), null) }.socketFactory
}
