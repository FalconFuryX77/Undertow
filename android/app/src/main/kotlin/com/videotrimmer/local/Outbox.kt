package com.videotrimmer.local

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
import java.util.concurrent.atomic.AtomicInteger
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
 *
 * Stage 4d: a phone the server says is revoked (410) stops for good: the
 * queue and its login are shredded, the job cancelled, and "revoked" kept
 * for the vault to show. A pass that empties the queue says so once
 * (`POST /v1/checkin`), so that a phone being revoked "after it has sent
 * what it holds" is revoked as soon as it has. See [QueuePass].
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
        private val calls = CallOrder(lock)
        private val random = SecureRandom()

        /** For [Eraser]: what is still waiting to set the queue up does not do so after an erase. Waits for nothing. */
        fun eraseBegins() = calls.countStop()

        fun dir(c: Context) = File(c.noBackupFilesDir, "rc")

        /**
         * Through Tor when the vault's switch says so, and always for an
         * onion address: it exists only inside Tor, and sent directly its
         * name would go to the network's own lookup.
         */
        fun viaTor(switch: Boolean, host: String?) = switch || (host ?: "").lowercase().endsWith(".onion")

        /** The check-in when something is still queued: the same size as [QueuePass.EMPTY_REPORT]. */
        val WAITS_REPORT = """{"queue":"waits"}""".toByteArray()

        private fun constraints() = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

        /**
         * The periodic job (every 15 minutes, with a network). Returns once
         * WorkManager has stored it (bounded): WorkManager writes its
         * database on its own thread, and a process that ends right after
         * (the lock's own end, an erase with the app open) would lose it.
         * Never called on the main thread.
         */
        fun scheduleJob(ctx: Context, policy: ExistingPeriodicWorkPolicy = ExistingPeriodicWorkPolicy.KEEP) {
            stored(
                WorkManager.getInstance(ctx).enqueueUniquePeriodicWork(
                    WORK,
                    policy,
                    PeriodicWorkRequestBuilder<OutboxWorker>(15, TimeUnit.MINUTES).setConstraints(constraints()).build(),
                ),
            )
        }

        /**
         * Once, at the first start after the update that moved the app's
         * classes to another package (Stage 5): a job stored before names
         * the worker by its old class, which WorkManager could no longer
         * start, so it is stored again (UPDATE) with this one. Only once:
         * UPDATE on every start would disturb the job's timing. Never on the
         * main thread.
         */
        fun refreshJob(ctx: Context) {
            val prefs = ctx.getSharedPreferences("render_cache", Context.MODE_PRIVATE)
            if (prefs.getBoolean("v2", false)) return
            try {
                val infos = WorkManager.getInstance(ctx).getWorkInfosForUniqueWork(WORK).get(5, TimeUnit.SECONDS)
                if (infos.any { !it.state.isFinished }) scheduleJob(ctx, ExistingPeriodicWorkPolicy.UPDATE)
                prefs.edit().putBoolean("v2", true).apply()
            } catch (_: Exception) {
            }
        }

        /**
         * The job, once, as soon as there is a network; [anyNetwork] false:
         * at once, network or not (finishing an erase needs none).
         * [waitStored]: returns only once WorkManager has stored it
         * (bounded), for a caller that ends the process next.
         */
        fun scheduleNow(ctx: Context, anyNetwork: Boolean = true, waitStored: Boolean = false) {
            val b = OneTimeWorkRequestBuilder<OutboxWorker>()
            if (anyNetwork) b.setConstraints(constraints())
            val op = WorkManager.getInstance(ctx).enqueueUniqueWork("$WORK-now", ExistingWorkPolicy.REPLACE, b.build())
            if (waitStored) stored(op)
        }

        /**
         * The job, once, at [at] (the phone's clock), network or not. For
         * the end of the receipt's window (Stage 4d): the periodic job runs
         * only with a network, and waits longer after each failure, so on a
         * phone kept offline the receipt's file and key would stay for good.
         */
        fun scheduleAt(ctx: Context, at: Long) {
            val b = OneTimeWorkRequestBuilder<OutboxWorker>()
                .setInitialDelay(maxOf(0, at - System.currentTimeMillis()), TimeUnit.MILLISECONDS)
            stored(WorkManager.getInstance(ctx).enqueueUniqueWork("$WORK-end", ExistingWorkPolicy.REPLACE, b.build()))
        }

        private fun stored(op: androidx.work.Operation) {
            try {
                op.result.get(5, TimeUnit.SECONDS)
            } catch (_: Exception) {
                // Not stored in time: the periodic job or the next start finishes.
            }
        }

        /**
         * One request to the server, as the job sends them: pinned, through
         * Tor when that is on (and only through the Orbot seen before), with
         * [token]. For the receipt, after the queue's own state is gone.
         * Throws when there is no answer.
         */
        fun sendOnce(
            ctx: Context,
            server: String,
            pins: List<String>,
            tor: Boolean,
            torSigner: String?,
            token: String,
            path: String,
            body: ByteArray,
        ): Pair<Int, String> {
            val host = try {
                URL(server).host
            } catch (_: Exception) {
                null
            }
            var proxy: Proxy? = null
            if (viaTor(tor, host)) {
                when (val d = TorProxy.decide(TorProxy.signer(ctx), torSigner, TorProxy.ask(ctx))) {
                    is TorProxy.Decision.Use -> proxy = Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", d.port))
                    else -> throw java.io.IOException("Tor is not usable now")
                }
            }
            val headers = mapOf("User-Agent" to USER_AGENT, "Authorization" to "Bearer $token", "Content-Type" to "application/json")
            return OutboxHttp.send(URL(server + path), proxy, "POST", body, headers, pins = Pins.decode(pins))
        }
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
        // Flutter calls this on the main thread: everything runs on the
        // threads of [calls], and all but the first two under [lock].
        val main = android.os.Handler(android.os.Looper.getMainLooper())
        calls.ask(call.method, { out, e ->
            main.post { if (e == null) result.success(out) else result.error("outbox", e.message, null) }
        }) {
            when (call.method) {
                Tx.orbot -> TorProxy.query(ctx, call.argument<String>("signer"))
                // Stage 4d: the open vault was told this phone is revoked:
                // check in now (an order is carried out at once, even with
                // the vault open; this process may end here).
                "checkin" -> listen(force = true).name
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
                        call.argument<Map<String, Any?>>("listen"),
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
            "listening" to s.has("listen"),
            // An order that did not pass the phone's check (Stage 4d).
            "ignoredOrder" to s.optJSONObject("listen")?.optString("ignored", "")?.ifEmpty { null },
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
        listen: Map<String, Any?>?,
    ) {
        val s = load() ?: JSONObject()
        // Stage 4d: what the queue listens for an erase order with (the
        // account and device, the recovery public key, an order-only login,
        // the receipt key's seed, the phone's check-in and retry settings).
        // Sealed with the rest of the state under rc0.
        if (listen != null) s.put("listen", JSONObject(listen)) else s.remove("listen")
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

    /**
     * Debug builds only (tool/remote_erase_test.py): the state as the vault
     * arms it, from [j] (server, pins, token, expires, listen), without
     * starting the job.
     */
    fun armForTest(j: JSONObject) {
        check(ctx.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
        val s = JSONObject()
        s.put("server", j.getString("server"))
        s.put("tor", false)
        s.put("pins", j.getJSONArray("pins"))
        s.put("token", j.optString("token", ""))
        s.put("expires", j.getLong("expires"))
        s.put("arm", "test")
        j.optJSONObject("listen")?.let { s.put("listen", it) }
        entries(s)
        save(s)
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
        calls.stop {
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

    private fun schedule() = scheduleJob(ctx)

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
            UploadGate(File(dir, "l")).runIfFree(Run.RETRY) {
                val sent = uploadQueue()
                val heard = listen(force = false)
                if (sent == Run.RETRY || heard == Run.RETRY) Run.RETRY else Run.DONE
            }
        } catch (_: java.io.IOException) {
            Run.DONE // the queue was wiped meanwhile (the emergency stop, an erase)
        }
    }

    /**
     * Stage 4d part 2: the check-in, when the queue listens for an erase
     * order (its "listen" state, from the vault). At most once per the
     * phone's interval (unless [force]: the server said this phone is
     * revoked, or the open vault asks), only with a network (the job's
     * constraint), also with nothing queued and after the upload login
     * expired, for as long as the order-only login lasts.
     *
     * An order is carried out only once [Orders.check] passes; then the
     * erase starts at once ([startErase]). An order that does not pass
     * (another key, another device, past its day) is ignored and noted for
     * the vault to show; the phone goes on as before.
     */
    fun listen(force: Boolean): Run {
        val (s, l) = synchronized(lock) {
            val s = load() ?: return Run.DONE
            val l = s.optJSONObject("listen") ?: return Run.DONE
            s to l
        }
        val now = System.currentTimeMillis()
        if (l.optLong("expires") < now) return Run.DONE // renewed when the vault is next opened online
        if (!force && now - l.optLong("last", 0) < l.optLong("checkinMinutes", 60).coerceAtLeast(15) * 60_000L) return Run.DONE
        val proxy = try {
            proxyFor(s)
        } catch (_: TorNotUsable) {
            return Run.RETRY
        }
        val body = if (entries(s).length() == 0) QueuePass.EMPTY_REPORT else WAITS_REPORT
        val (code, text) = try {
            sendWith(s, proxy, l.getString("token"), "POST", "/v1/checkin", body, "application/json")
        } catch (e: Exception) {
            OutboxHttp.refusal(e)?.let { refuse(it) }
            return Run.RETRY
        }
        when {
            code == 200 -> {
                val order = try {
                    JSONObject(text).optString("order", "")
                } catch (_: Exception) {
                    ""
                }
                if (order.isNotEmpty()) {
                    val bytes = try {
                        Base64.decode(order, Base64.NO_WRAP)
                    } catch (_: Exception) {
                        ByteArray(0)
                    }
                    val ok = Orders.check(
                        bytes,
                        Base64.decode(l.getString("rpk"), Base64.NO_WRAP),
                        l.getString("account"),
                        l.getString("device"),
                        now / 86_400_000L,
                    )
                    if (ok != null) {
                        // The opt-in notification (OrderNotice), before the
                        // erase takes the state with it.
                        if (OrderNotice.shouldPost(l, ok.orderId)) OrderNotice.post(ctx, OrderNotice.TEXT_DONE)
                        startErase(s, l, ok)
                        return Run.DONE
                    }
                    val post = synchronized(lock) {
                        val s2 = load() ?: return Run.DONE
                        val l2 = s2.optJSONObject("listen") ?: return Run.DONE
                        val post = OrderNotice.recordIgnored(l2, Orders.parse(bytes)?.orderId ?: "unreadable", now)
                        save(s2)
                        post
                    }
                    if (post) OrderNotice.post(ctx, OrderNotice.TEXT_IGNORED)
                    return Run.DONE
                }
                synchronized(lock) {
                    val s2 = load() ?: return Run.DONE
                    s2.optJSONObject("listen")?.put("last", now)
                    save(s2)
                }
                return Run.DONE
            }
            code == 410 -> stopForGood()
            // The order-only login was turned off or has expired: stop
            // listening until the vault arms it again.
            code == 401 || code == 403 -> synchronized(lock) {
                val s2 = load() ?: return Run.DONE
                s2.remove("listen")
                save(s2)
            }
            code >= 500 || code == 408 || code == 429 -> return Run.RETRY
        }
        return Run.DONE
    }

    /**
     * A checked order: the erase, with the receipt. What the receipt needs
     * is taken from this state now (it is sealed under rc0, which the erase
     * deletes). If the app is on screen (a vault may be open), its process
     * ends right after the keys are gone, and the job finishes the rest.
     */
    private fun startErase(s: JSONObject, l: JSONObject, o: Orders.Order) {
        val pins = s.optJSONArray("pins")?.let { a -> (0 until a.length()).map { a.getString(it) } } ?: emptyList()
        val p = Eraser.Pending(
            server = s.getString("server"),
            pins = pins,
            tor = s.optBoolean("tor"),
            torSigner = s.optString("torSigner", "").ifEmpty { null },
            token = l.getString("token"),
            account = o.account,
            device = o.device,
            orderId = o.orderId,
            seed = Base64.decode(l.getString("seed"), Base64.NO_WRAP),
            deadline = System.currentTimeMillis() + l.optLong("retryHours", 720) * 3_600_000L,
        )
        val t = Eraser.OnPhone(ctx)
        // Debug builds only (tool/remote_erase_test.py): the phone switched
        // off right after the keys went.
        val debug = ctx.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0
        val testStop = debug && l.optBoolean("testStopAfterKeys")
        val testStopBeforeFlag = debug && l.optBoolean("testStopBeforeFlag")
        Eraser.startOrder(t, p, beforeFlag = {
            if (testStopBeforeFlag) android.os.Process.killProcess(android.os.Process.myPid())
        }) { step ->
            if (testStop && step == Eraser.Step.KEYS) android.os.Process.killProcess(android.os.Process.myPid())
        }
        if (MainActivity.alive) {
            // A vault may be open in this very process: it ends now, keys
            // already gone. The job finishes the erase: stored before the
            // process ends (WorkManager stores it on its own thread, and it
            // was lost when the process ended first), and with no network
            // needed for the erase itself.
            scheduleNow(ctx, anyNetwork = false, waitStored = true)
            android.os.Process.killProcess(android.os.Process.myPid())
        }
        Eraser(t).run()
    }

    private fun uploadQueue(): Run {
        var proxy: Proxy? = null
        var proxyKnown = false
        var state: JSONObject? = null
        fun proxyOnce(s: JSONObject): Proxy? {
            if (!proxyKnown) {
                proxy = proxyFor(s)
                proxyKnown = true
            }
            return proxy
        }
        return QueuePass(object : QueuePass.Queue {
            override fun first(): QueuePass.Next {
                while (true) {
                    val (s, entry) = synchronized(lock) {
                        val s = load() ?: return QueuePass.Next.Stop
                        state = s
                        val e = entries(s)
                        if (e.length() == 0) return QueuePass.Next.Empty(s.optBoolean("e"))
                        s to e.getJSONObject(0)
                    }
                    if (s.optLong("expires") < System.currentTimeMillis()) return QueuePass.Next.Stop // renewed at the next unlock
                    val name = entry.getString("n")
                    val file = File(qdir, name)
                    if (!file.exists()) {
                        synchronized(lock) { remove(name) }
                        continue
                    }
                    val k = QueuePass.Entry(name, entry.getString("k") == "l", entry.getString("id"), entry.getInt("c"))
                    return QueuePass.Next.Item(k, file.readBytes())
                }
            }

            override fun remove(name: String) = synchronized(lock) { this@Outbox.remove(name) }

            override fun send(e: QueuePass.Entry, data: ByteArray): Pair<Int, String> {
                val s = state!!
                val p = proxyOnce(s)
                return if (!e.log) {
                    send(s, p, "PUT", "/v1/pieces/${e.id}", data, "application/octet-stream", sha256Header(data))
                } else {
                    val json = JSONObject().put("counter", e.counter).put("record", b64(data)).toString()
                    send(s, p, "POST", "/v1/log", json.toByteArray(), "application/json", null)
                }
            }

            override fun reportEmpty(): Pair<Int, String> {
                val s = state!!
                // An expired login: nothing to report with.
                if (s.optLong("expires") < System.currentTimeMillis() || !s.has("token")) return 401 to ""
                return send(s, proxyOnce(s), "POST", "/v1/checkin", QueuePass.EMPTY_REPORT, "application/json", null)
            }

            override fun setReportPending(pending: Boolean) = synchronized(lock) {
                val s = load() ?: return@synchronized
                if (pending) s.put("e", true) else s.remove("e")
                save(s)
            }

            override fun revoked() = this@Outbox.revoked()

            override fun failed(e: Exception): Run {
                if (e is TorNotUsable) return Run.RETRY
                // A certificate refused: nothing was sent (the check is in the
                // handshake). It is noted for the vault to show at its next
                // unlock, and the job tries again later, with WorkManager's
                // backoff, on this network or the next: a Wi-Fi login page
                // answers with its own certificate, and stopping for good
                // there would end uploading from a phone that may never be
                // unlocked again. A later success keeps the note.
                val refusal = OutboxHttp.refusal(e)
                if (refusal != null) refuse(refusal)
                return Run.RETRY // no network, a drop, or Tor not running
            }
        }).run()
    }

    /** Tor is on and can't be used now: nothing is sent, tried again later. */
    private class TorNotUsable : Exception()

    private fun proxyFor(s: JSONObject): Proxy? {
        val host = try {
            URL(s.getString("server")).host
        } catch (_: Exception) {
            null
        }
        if (!viaTor(s.optBoolean("tor"), host)) return null
        return when (val d = TorProxy.decide(TorProxy.signer(ctx), s.optString("torSigner", "").ifEmpty { null }, TorProxy.ask(ctx))) {
            is TorProxy.Decision.Use -> Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", d.port))
            // Nothing goes through it; noted for the vault, tried again later
            // (as a refused certificate).
            TorProxy.Decision.OtherApp -> {
                refuse(Tx.orbot)
                throw TorNotUsable()
            }
            // Not installed or not running: as with no network, later.
            else -> throw TorNotUsable()
        }
    }

    /**
     * The server said this phone is revoked (Stage 4d, a 410): nothing
     * queued can ever be sent. The queue and its login are shredded, the job
     * stops for good, and "revoked" is kept for the vault to show at its
     * next unlock. It can't be armed again: a revoked phone gets no login.
     */
    private fun revoked() {
        // Revoked with an erase order waiting: it is fetched before anything
        // stops (the check-in's own 410 stops it for good if there is none).
        if (synchronized(lock) { load()?.has("listen") == true }) {
            listen(force = true)
            return
        }
        stopForGood()
    }

    private fun stopForGood() {
        synchronized(lock) {
            val wm = WorkManager.getInstance(ctx)
            wm.cancelUniqueWork(WORK)
            wm.cancelUniqueWork("$WORK-now")
            qdir.listFiles()?.forEach { RecordingFormat.shred(it) }
            val s = load() ?: return
            s.remove("token")
            s.remove("e")
            s.put("entries", JSONArray())
            s.put("refused", "revoked")
            save(s)
        }
    }

    private fun refuse(kind: String) {
        synchronized(lock) {
            val s = load() ?: return
            s.put("refused", kind)
            save(s)
        }
    }

    private fun send(s: JSONObject, proxy: Proxy?, method: String, path: String, data: ByteArray, type: String, digest: String?): Pair<Int, String> =
        sendWith(s, proxy, s.getString("token"), method, path, data, type, digest)

    private fun sendWith(
        s: JSONObject,
        proxy: Proxy?,
        token: String,
        method: String,
        path: String,
        data: ByteArray,
        type: String,
        digest: String? = null,
    ): Pair<Int, String> {
        val url = URL(s.getString("server") + path)
        val headers = mutableMapOf(
            // The default would name the phone's model and Android build.
            "User-Agent" to USER_AGENT,
            "Authorization" to "Bearer $token",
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
 * On which thread the calls from Dart run, and in what order, apart from
 * Android, so that it is tested on its own (CallOrderTest).
 *
 * They run on one thread, in the order they are asked for. A check-in waits
 * there for the server, for up to a minute, and after a lock the process
 * ends long before that. So a stop ("stop", and the stop code), which must
 * not be kept waiting, has a thread of its own. It overtakes what was asked
 * for before it, and must still do what it would have done in its turn:
 *
 * - The queue is not set up ("arm") if it was stopped after that was asked
 *   for: it would be there again, with its login.
 * - A code that stopped nothing is tried once more in its turn: the queue it
 *   belongs to may be one that is still waiting to be set up. A "stop" is
 *   not: it has no code that must match, and a second one would keep out an
 *   "arm" asked for after the first.
 *
 * An erase counts as a stop ([countStop]).
 */
class CallOrder(private val lock: Any) {
    private val inTurn = worker()
    private val atOnce = worker()

    /**
     * How often the queue was stopped. Not guarded by [lock]: the main
     * thread reads it when a call is asked for, an erase adds to it, and
     * neither may wait for whoever holds the lock.
     */
    private val stops = AtomicInteger()

    private fun worker() = Executors.newSingleThreadExecutor { r -> Thread(r).apply { isDaemon = true } }

    /** Runs [work] for [call]. [done] gets what it returned, or what it threw, on the thread it ran on. */
    fun ask(call: String, done: (Any?, Exception?) -> Unit, work: () -> Any?) {
        val stopsBefore = stops.get()
        when (call) {
            // Asking Orbot waits up to seconds for its answer, and a check-in
            // for the server's: not under the queue's lock, which the
            // background job and a stop also take.
            Tx.orbot, "checkin" -> inTurn.execute { attempt(done, work) }
            "arm" -> inTurn.execute {
                attempt(done) {
                    synchronized(lock) {
                        if (stops.get() != stopsBefore) throw IllegalStateException("not armed")
                        work()
                    }
                }
            }
            "stopIfMatches" -> atOnce.execute {
                attempt({ out, e ->
                    // Before the answer: what is asked for after that comes after this.
                    if (out != true) inTurn.execute { attempt({ _, _ -> }) { synchronized(lock) { work() } } }
                    done(out, e)
                }) { synchronized(lock) { work() } }
            }
            "stop" -> atOnce.execute { attempt(done) { synchronized(lock) { work() } } }
            else -> inTurn.execute { attempt(done) { synchronized(lock) { work() } } }
        }
    }

    /**
     * Every stop of the queue but an erase, whoever asks for it, on the caller's thread.
     * Counted once it is over: an "arm" asked for meanwhile does nothing either.
     */
    fun stop(work: () -> Unit) {
        synchronized(lock) {
            try {
                work()
            } finally {
                countStop()
            }
        }
    }

    /** By itself for an erase, which destroys the queue in its own way: at once, whoever holds [lock]. */
    fun countStop() {
        stops.incrementAndGet()
    }

    private fun attempt(done: (Any?, Exception?) -> Unit, work: () -> Any?) {
        val out = try {
            work()
        } catch (e: Exception) {
            return done(null, e)
        }
        done(out, null)
    }
}

/**
 * What one pass of the background job does with each answer, apart from
 * Android, so that it is tested on its own (QueuePassTest).
 *
 * - Sent (2xx), or a log record the server already has (409 naming a later
 *   counter): on to the next entry. A 409 that names a gap stops the pass;
 *   the vault sorts it out at its next unlock.
 * - 410: this phone is revoked (Stage 4d). It stops for good ([Queue.revoked]).
 * - 401, 403: the login expired or was turned off: stops until re-armed.
 * - 5xx, 408, 429, or no answer: tried again later.
 * - Once a pass has emptied the queue (Stage 4d), it says so
 *   (`POST /v1/checkin`): a phone being revoked "after it has sent what it
 *   holds" is revoked then. A report that got no answer is kept pending and
 *   sent by the next pass.
 */
class QueuePass(private val q: Queue) {
    data class Entry(val name: String, val log: Boolean, val id: String, val counter: Int)

    sealed class Next {
        class Item(val entry: Entry, val data: ByteArray) : Next()

        /** Nothing queued; [reportPending]: an earlier report got no answer. */
        class Empty(val reportPending: Boolean) : Next()

        /** Not armed, or the login has expired on this phone. */
        object Stop : Next()
    }

    interface Queue {
        fun first(): Next
        fun remove(name: String)

        /** Throws when there is no answer. */
        fun send(e: Entry, data: ByteArray): Pair<Int, String>
        fun reportEmpty(): Pair<Int, String>
        fun setReportPending(pending: Boolean)
        fun revoked()
        fun failed(e: Exception): Outbox.Run
    }

    companion object {
        /** The whole report: small, and the same every time. */
        val EMPTY_REPORT = """{"queue":"empty"}""".toByteArray()
        private val EXPECTED = Regex(""""expected"\s*:\s*(\d+)""")
    }

    fun run(): Outbox.Run {
        var sent = 0
        while (true) {
            val (e, data) = when (val n = q.first()) {
                is Next.Stop -> return Outbox.Run.DONE
                is Next.Empty -> return if (sent > 0 || n.reportPending) report() else Outbox.Run.DONE
                is Next.Item -> n.entry to n.data
            }
            val (code, body) = try {
                q.send(e, data)
            } catch (x: Exception) {
                return q.failed(x)
            }
            when {
                code in 200..299 -> {
                    q.remove(e.name)
                    sent++
                }
                code == 409 && e.log -> {
                    // Already appended (an earlier reply was lost): drop it.
                    // A gap instead means something before it is missing:
                    // leave it for the vault to sort out at its next unlock.
                    val expected = EXPECTED.find(body)?.groupValues?.get(1)?.toIntOrNull()
                    if (expected != null && expected > e.counter) {
                        q.remove(e.name)
                        sent++
                    } else {
                        return Outbox.Run.DONE
                    }
                }
                code == 410 -> {
                    q.revoked()
                    return Outbox.Run.DONE
                }
                code == 401 || code == 403 -> return Outbox.Run.DONE // login expired or turned off
                code >= 500 || code == 408 || code == 429 -> return Outbox.Run.RETRY
                else -> return Outbox.Run.DONE
            }
        }
    }

    private fun report(): Outbox.Run {
        val code = try {
            q.reportEmpty().first
        } catch (x: Exception) {
            q.setReportPending(true)
            return q.failed(x)
        }
        when {
            code == 410 -> q.revoked()
            code >= 500 || code == 408 || code == 429 -> {
                q.setReportPending(true)
                return Outbox.Run.RETRY
            }
            // Taken, or a server without the report (404), or an expired
            // login: nothing more to say.
            else -> q.setReportPending(false)
        }
        return Outbox.Run.DONE
    }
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
    override fun doWork(): Result {
        // An erase that was interrupted (Stage 4d) is finished first, and
        // nothing is sent: everything queued is being destroyed.
        val target = Eraser.OnPhone(applicationContext)
        if (Eraser.pending(target)) {
            return try {
                Eraser(target).run()
                Result.success()
            } catch (_: Exception) {
                Result.retry()
            }
        }
        // After an erase by an order: the receipt not sent yet (Stage 4d).
        if (Eraser.receiptPending(target)) {
            if (!Eraser.retryReceipt(target)) return Result.retry()
            target.cancelWork() // nothing left to do on this phone
            return Result.success()
        }
        return when (Outbox(applicationContext).upload()) {
            Outbox.Run.DONE -> Result.success()
            Outbox.Run.RETRY -> Result.retry()
        }
    }
}

/**
 * Certificate pinning for the background job (Stage 4b, N3): the same pins,
 * in the same form, as the vault's own connections (sync_core net.dart).
 */
object Pins {
    /** The server's key is not one of the pins. */
    class Mismatch : CertificateException(Tx.theServerKeyIsNotThe)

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
