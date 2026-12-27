package com.videotrimmer.local

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import androidx.work.WorkManager
import java.io.File
import java.io.RandomAccessFile
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Erases everything this app keeps on the phone (Stage 4d): every vault in
 * the container (the real one and every decoy), the hardware keys, and
 * every other file the app has written. Run by the duress PIN, by "Erase
 * everything on this phone" inside a vault, and (Stage 4d part 2) by a
 * signed order.
 *
 * **By rule, not by name.** Every folder the app can write to ([Target.roots]:
 * its files, no-backup, cache, Flutter's documents, preferences and
 * databases folders, and its folders on shared storage) is emptied, except
 * an explicit keep-list: the container (overwritten, kept), this eraser's
 * own flag, and what the system or the cover needs and holds nothing of the
 * vault (Flutter's own assets in a debug build; WorkManager's database,
 * open in this process, which is pruned instead). A file a future version
 * writes anywhere there is erased by default. Among what that catches:
 * decrypted exports made before v3.4 into the app's own folder on shared
 * storage (`Android/data/…/files/Download`, or Flutter's documents folder),
 * a vault copy being moved in (`thumbnails.cache.move`, which its transfer
 * code opens without this phone's keys), file-picker copies (cache).
 *
 * What protects what (each checked in the code, not assumed):
 *  - The container: every PIN slot opens only with a key made by the
 *    hardware key `db1` (PIN slots since v3.4, and the hardware-cost slot)
 *    or `db0` (older PIN slots); see CONTAINER_FORMAT §4 and
 *    VaultCrypto.derive. With both deleted no PIN opens anything again,
 *    on any phone.
 *  - The rollback guard's state (`thumbnails.idx`): sealed under a key
 *    from `db0` (RollbackGuard._key).
 *  - Waiting recordings and photos (`media_cache`): sealed to a vault's
 *    public key (RecordingFormat); the private key is inside the vault.
 *  - Preview staging (`pv`): sealed to a key pair that lived only in the
 *    process that made it (PreviewMaker).
 *  - The upload queue (`rc`): its state sealed under `rc0`; its entries
 *    sealed under the vault's sync keys, inside the vault.
 *  - flutter_secure_storage (shared_prefs): sealed under its own key.
 *  - Not protected by any key: exports made before v3.4, and file-picker
 *    copies left by an import that was killed. Only the overwrite and the
 *    deletion reach those, with the limits below.
 *
 * So the point of no return is deleting the keys: after it, nothing that
 * was sealed can be read on any phone. Everything after it is a second
 * layer: overwriting in place does not reach blocks the flash storage has
 * already moved, and the file system may write the new bytes elsewhere.
 * Files exported or shared out of the app's own folders, and copies of the
 * phone made before, are out of reach.
 *
 * The container is overwritten with random bytes and kept at the same
 * size: the app then looks set up, at the cover, but no PIN opens anything
 * and the hidden entrance does nothing (VaultState.erased: a container with
 * no hardware keys). Clearing the app's data, or reinstalling it, gives a
 * fresh app.
 *
 * **After an erase order (Stage 4d part 2)** the phone sends a signed
 * receipt, after the irreversible steps and before the last clean-up. What
 * it needs for that (the server address and pins, Tor, the order-only
 * login, the account, device and order ids, the receipt key's seed, how
 * long to keep trying) is written, before anything is destroyed, into one
 * small file, [PENDING], sealed under a keystore key of its own, [PENDING_KEY],
 * which the key step leaves alone and nothing else uses. The receipt is
 * signed only at [Step.RECEIPT], once the keys, the container and every
 * other file are gone. If it can't be sent then (no network), the file and
 * its key stay, and the upload job tries again ([retryReceipt]) until it is
 * sent or the retry window ends; then both go (a second job, which needs no
 * network, sees to that). To someone who copies the
 * phone's files meanwhile, it is one small file of random-looking bytes;
 * to someone who can run code as the app on this phone, it says that an
 * erase was ordered and done, and gives the server address and the
 * order-only login, which can do nothing but this receipt.
 *
 * Interrupted at any step (the process ended, the phone turned off), it
 * finishes when started again: [FLAG] says which step was last done; it is
 * written before anything is destroyed and removed after the last step.
 * MainActivity.onCreate finishes it before Flutter can open the container,
 * and so does the upload job, if one is scheduled. One erase runs at a time
 * in a process (the upload job and the start-up can both find it pending);
 * every step is safe to run again.
 */
class Eraser(private val t: Target, private val after: (Step) -> Unit = {}) {
    /** In order. A later stage adds the order check before [FLAG] and the receipt before [WORK]. */
    enum class Step { FLAG, PROCESSES, KEYS, CONTAINER, SHELLS, FILES, RECEIPT, WORK, DONE }

    /**
     * A storage shell's file (docs/SHELLS_DESIGN.md §7), opened through the
     * shell for the length of [use].
     */
    interface ShellFile {
        val name: String
        fun <T> use(block: (java.nio.channels.FileChannel) -> T): T
    }

    /** What the receipt needs once the keys are gone (see [PENDING]). */
    class Pending(
        val server: String,
        val pins: List<String>,
        val tor: Boolean,
        val torSigner: String?,
        val token: String,
        val account: String,
        val device: String,
        val orderId: String,
        val seed: ByteArray,
        /** Until when to keep trying (ms since 1970). */
        val deadline: Long,
    ) {
        fun encode(): ByteArray {
            val b = java.io.ByteArrayOutputStream()
            java.io.DataOutputStream(b).use { o ->
                o.writeInt(1)
                o.writeUTF(server)
                o.writeInt(pins.size)
                pins.forEach { o.writeUTF(it) }
                o.writeBoolean(tor)
                o.writeUTF(torSigner ?: "")
                o.writeUTF(token)
                o.writeUTF(account)
                o.writeUTF(device)
                o.writeUTF(orderId)
                o.writeInt(seed.size)
                o.write(seed)
                o.writeLong(deadline)
            }
            return b.toByteArray()
        }

        /** The receipt: signed now, over everything it says. */
        fun receipt(steps: Int): ByteArray {
            val body = hex(account) + hex(device) + hex(orderId) + byteArrayOf(steps.toByte())
            return body + Ed25519.sign(seed, RECEIPT_TAG + body)
        }

        companion object {
            fun decode(b: ByteArray): Pending = java.io.DataInputStream(b.inputStream()).use { i ->
                require(i.readInt() == 1)
                val server = i.readUTF()
                val pins = List(i.readInt()) { i.readUTF() }
                val tor = i.readBoolean()
                val signer = i.readUTF().ifEmpty { null }
                val token = i.readUTF()
                val account = i.readUTF()
                val device = i.readUTF()
                val order = i.readUTF()
                val seed = ByteArray(i.readInt()).also { i.readFully(it) }
                Pending(server, pins, tor, signer, token, account, device, order, seed, i.readLong())
            }

            private fun hex(h: String): ByteArray = ByteArray(h.length / 2) { h.substring(2 * it, 2 * it + 2).toInt(16).toByte() }
        }
    }

    /** A folder to empty, but for the top-level names in [keep] (or starting with one of [keepPrefix]). */
    class Root(val dir: File, val keep: Set<String> = emptySet(), val keepPrefix: List<String> = emptyList()) {
        fun kept(name: String) = name in keep || keepPrefix.any { name.startsWith(it) }
    }

    /** Where it works, and the operations Android does for it (a stand-in in the JVM tests). */
    interface Target {
        /** Flutter's application-support folder: the container. */
        val files: File
        val noBackup: File
        /** Every folder the app can write to, with what each keeps. */
        val roots: List<Root>

        /**
         * Before the first step, each time an erase starts or goes on: the
         * upload queue hears of it, so that what is still waiting to set it
         * up in this process does not do so after the erase. It is no step,
         * and must neither throw nor wait for anything.
         */
        fun begins() {}
        fun stopOtherProcesses()

        /** Every key the app holds but [PENDING_KEY]. */
        fun deleteAllKeys()
        fun cancelWork()

        /** Seals [plain] under [PENDING_KEY] (made if missing). */
        fun sealPending(plain: ByteArray): ByteArray
        fun openPending(sealed: ByteArray): ByteArray?
        fun deletePendingKey()

        /** Sends [receipt] for [p]: the HTTP status; throws when there is no answer. */
        fun sendReceipt(p: Pending, receipt: ByteArray): Int

        /**
         * Makes the upload job (WorkManager) try the receipt again whenever
         * there is a network, and at [until], network or not, end it.
         */
        fun scheduleRetry(until: Long)
        fun now(): Long = System.currentTimeMillis()

        /** Whether any of [VAULT_KEYS] is still there: the key step has not run (or they came back). */
        fun keysPresent(): Boolean

        /**
         * Every storage shell installed and signed with this app's key
         * (Stage 4e), whether or not the vault used it: the piece table
         * can't be read once the keys are gone.
         */
        fun shells(): List<ShellFile> = emptyList()
    }

    companion object {
        /** Under [Target.noBackup]: the last step done. */
        const val FLAG = "tc"

        /** Under [Target.noBackup]: what the receipt needs (see the class comment). */
        const val PENDING = "tr"

        /** The keystore key [PENDING] is sealed under; the only one the key step keeps. */
        const val PENDING_KEY = "rc2"

        /** Domain separation, as packages/sync_core/lib/src/orders.dart. */
        val RECEIPT_TAG = Tx.undertowEraseReceiptV.toByteArray()

        /** What the receipt reports done (EraseSteps in sync_core). */
        const val STEPS_ALL = 1 or 2 or 4 or 8

        /** The keys the vault, the rollback state and the queue depend on. */
        val VAULT_KEYS = listOf("db0", "db1", "rc0")

        const val CONTAINER = "thumbnails.cache"

        /** WorkManager's database, in the no-backup folder: open in this process. */
        const val WORK_DB = "androidx.work.workdb"

        private val random = SecureRandom()

        /** One erase at a time in this process. */
        private val running = Any()

        /**
         * An erase is unfinished: the flag is there, or an order's file is
         * there while the vault's keys still are (the process ended after
         * the order was checked and its file written, before the flag: the
         * order is carried out from the start).
         */
        fun pending(t: Target) = File(t.noBackup, FLAG).exists() || (receiptPending(t) && t.keysPresent())

        /** A receipt is waiting to be sent (after an erase by an order). */
        fun receiptPending(t: Target) = File(t.noBackup, PENDING).exists()

        /**
         * Starts the erase for an order the caller has checked: writes what
         * the receipt will need ([PENDING], sealed under [PENDING_KEY]), then
         * the steps through the keys. The rest: [Eraser.run].
         */
        fun startOrder(t: Target, p: Pending, beforeFlag: () -> Unit = {}, after: (Step) -> Unit = {}) = synchronized(running) {
            if (!pending(t)) {
                t.noBackup.mkdirs()
                writeAtomically(File(t.noBackup, PENDING), t.sealPending(p.encode()))
            }
            beforeFlag() // tests: the process ends here
            Eraser(t, after).runThroughKeys()
        }

        /**
         * The upload job, after the erase: tries the receipt again. Gone
         * (file and key) once sent, refused for good, or past its window.
         */
        fun retryReceipt(t: Target): Boolean = synchronized(running) {
            if (!receiptPending(t)) return@synchronized true
            // Never a receipt for an erase that has not happened: an
            // unfinished one is carried out first (its receipt step sends).
            if (pending(t)) {
                Eraser(t).run()
                return@synchronized !receiptPending(t)
            }
            Eraser(t).sendReceipt()
        }

        private fun writeAtomically(f: File, bytes: ByteArray) {
            val tmp = File(f.parentFile, f.name + ".t")
            RandomAccessFile(tmp, "rw").use {
                it.setLength(0)
                it.write(bytes)
                it.fd.sync()
            }
            if (!tmp.renameTo(f)) {
                f.delete()
                tmp.renameTo(f)
            }
        }

        /**
         * At every start, before Flutter (MainActivity.onCreate): an erase
         * that was interrupted is finished. The steps through the keys run
         * now, before anything could open the container; the rest goes on
         * [behind], off the platform thread.
         */
        fun resumeAtStart(t: Target, behind: java.util.concurrent.Executor) {
            if (!pending(t)) return
            try {
                Eraser(t).runThroughKeys()
            } catch (_: Exception) {
            }
            behind.execute {
                try {
                    Eraser(t).run()
                } catch (_: Exception) {
                }
            }
        }

        /** Overwrites [file] in place with random bytes, the same length, and syncs it. */
        fun overwrite(file: File) {
            if (!file.exists()) return
            val key = ByteArray(32).also { random.nextBytes(it) }
            val iv = ByteArray(16).also { random.nextBytes(it) }
            // A keystream from a throwaway key: as random to anyone as fresh
            // random bytes, and fast enough for a container of gigabytes.
            val ctr = Cipher.getInstance("AES/CTR/NoPadding").apply {
                init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv))
            }
            key.fill(0)
            RandomAccessFile(file, "rw").use { raf ->
                val zeros = ByteArray(1 shl 20)
                var left = raf.length()
                raf.seek(0)
                while (left > 0) {
                    val n = minOf(left, zeros.size.toLong()).toInt()
                    val out = ctr.update(zeros, 0, n)
                    if (out != null) raf.write(out)
                    left -= n
                }
                ctr.doFinal().let { if (it.isNotEmpty()) raf.write(it) }
                raf.fd.sync()
            }
        }

        /**
         * Overwrites a shell's whole file in place with random bytes, the
         * same length, and syncs it (Stage 4e).
         */
        fun overwrite(ch: java.nio.channels.FileChannel) {
            val key = ByteArray(32).also { random.nextBytes(it) }
            val iv = ByteArray(16).also { random.nextBytes(it) }
            val ctr = Cipher.getInstance("AES/CTR/NoPadding").apply {
                init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv))
            }
            key.fill(0)
            val zeros = ByteArray(1 shl 20)
            val size = ch.size()
            var at = 0L
            while (at < size) {
                val n = minOf(size - at, zeros.size.toLong()).toInt()
                val out = ctr.update(zeros, 0, n) ?: ByteArray(0)
                val buf = java.nio.ByteBuffer.wrap(out)
                var pos = at
                while (buf.hasRemaining()) pos += ch.write(buf, pos)
                at += out.size
                if (out.isEmpty()) break
            }
            ch.force(true)
        }

        /** Overwrites then deletes every file under [f] (or [f] itself), and the folders. */
        fun shredTree(f: File) {
            if (!f.exists()) return
            if (f.isDirectory && !isLink(f)) {
                f.listFiles()?.forEach { shredTree(it) }
                f.delete()
            } else {
                if (!isLink(f)) {
                    try {
                        overwrite(f)
                    } catch (_: Exception) {
                    }
                }
                f.delete()
            }
        }

        /** A link is deleted, never followed: its target is not this app's. */
        private fun isLink(f: File) = try {
            java.nio.file.Files.isSymbolicLink(f.toPath())
        } catch (_: Throwable) {
            f.canonicalFile != f.absoluteFile
        }

        /** Empties [root] but for what it keeps. */
        fun sweep(root: Root) {
            root.dir.listFiles()?.forEach { if (!root.kept(it.name)) shredTree(it) }
        }
    }

    private val flag = File(t.noBackup, FLAG)

    /** What the waiting receipt needs; null if it can't be read. */
    private fun waiting(): Pending? = try {
        t.openPending(File(t.noBackup, PENDING).readBytes())?.let { Pending.decode(it) }
    } catch (_: Exception) {
        null
    }

    /**
     * Signs and sends the receipt. True when it is done with (sent,
     * refused for good, unreadable, or past its window: [PENDING] and its key
     * are gone); false to try again later.
     */
    private fun sendReceipt(): Boolean {
        // A second guard: nothing is signed while the vault's keys exist.
        // Kept for later; the job then finds the erase unfinished and runs it.
        if (t.keysPresent()) return false
        val file = File(t.noBackup, PENDING)
        val p = waiting()
        if (p != null && t.now() <= p.deadline) {
            val code = try {
                t.sendReceipt(p, p.receipt(STEPS_ALL))
            } catch (_: Exception) {
                return false // no answer: later
            }
            if (code >= 500 || code == 408 || code == 429) return false
        }
        // Sent (2xx), refused for good (4xx: the order is gone), unreadable,
        // or too late: nothing more to do.
        shredTree(file)
        shredTree(File(t.noBackup, "$PENDING.t"))
        t.deletePendingKey()
        return true
    }

    private fun lastDone(): Int = try {
        flag.readText().trim().toInt()
    } catch (_: Exception) {
        -1
    }

    private fun mark(step: Step) {
        t.noBackup.mkdirs()
        val tmp = File(t.noBackup, "$FLAG.t")
        tmp.writeText(step.ordinal.toString())
        RandomAccessFile(tmp, "rw").use { it.fd.sync() }
        if (!tmp.renameTo(flag)) {
            flag.delete()
            tmp.renameTo(flag)
        }
    }

    /** Runs every step not yet done; from the start if none is. */
    fun run() = synchronized(running) {
        t.begins()
        val done = if (flag.exists()) lastDone() else -1
        for (step in Step.values()) {
            if (step.ordinal <= done) continue
            perform(step)
            if (step == Step.DONE) break
            mark(step)
            after(step)
        }
    }

    /** The steps up to and including [Step.KEYS]: quick, and after them nothing can be read. */
    fun runThroughKeys() = synchronized(running) {
        t.begins()
        val done = if (flag.exists()) lastDone() else -1
        for (step in Step.values()) {
            if (step.ordinal > Step.KEYS.ordinal) break
            if (step.ordinal <= done) continue
            perform(step)
            mark(step)
            after(step)
        }
    }

    private fun perform(step: Step) {
        when (step) {
            Step.FLAG -> Unit // written by mark(): before anything is destroyed
            Step.PROCESSES -> t.stopOtherProcesses()
            Step.KEYS -> t.deleteAllKeys()
            Step.CONTAINER -> overwrite(File(t.files, CONTAINER))
            // Every shell. One that can't be opened or written is skipped,
            // so it can't hold up the rest of the erase; after the key
            // step nothing in it can be read anyway (SHELLS_DESIGN §7).
            Step.SHELLS -> t.shells().forEach { s ->
                try {
                    s.use { overwrite(it) }
                } catch (_: Exception) {
                }
            }
            Step.FILES -> t.roots.forEach { sweep(it) }
            Step.RECEIPT -> if (receiptPending(t)) sendReceipt()
            Step.WORK -> {
                t.cancelWork()
                if (receiptPending(t)) t.scheduleRetry(waiting()?.deadline ?: t.now())
            }
            Step.DONE -> {
                flag.delete()
                File(t.noBackup, "$FLAG.t").delete()
            }
        }
    }

    /** The app on the phone. */
    class OnPhone(private val ctx: Context) : Target {
        override val files: File get() = ctx.filesDir
        override val noBackup: File get() = ctx.noBackupFilesDir

        override val roots: List<Root>
            get() {
                val data = File(ctx.applicationInfo.dataDir)
                val out = mutableListOf(
                    Root(ctx.filesDir, keep = setOf(CONTAINER)),
                    Root(ctx.noBackupFilesDir, keep = setOf(FLAG, "$FLAG.t", PENDING), keepPrefix = listOf(WORK_DB)),
                    Root(ctx.cacheDir),
                    // Flutter's documents folder: decrypted exports before
                    // v3.4 fell back to it. Its engine assets (debug builds)
                    // are the app's own code.
                    Root(File(data, "app_flutter"), keep = setOf("flutter_assets"), keepPrefix = listOf("res_timestamp-")),
                    Root(File(data, "shared_prefs")),
                    Root(File(data, "databases"), keepPrefix = listOf(WORK_DB)),
                )
                // On shared storage (Android/data/<app>/…), on every volume:
                // decrypted exports before v3.4 went to files/Download.
                ctx.getExternalFilesDirs(null).filterNotNull().forEach { out += Root(it) }
                ctx.externalCacheDirs.filterNotNull().forEach { out += Root(it) }
                return out
            }

        override fun begins() = Outbox.eraseBegins()

        override fun stopOtherProcesses() {
            // The recorder first, the polite way (it ends its current file,
            // sealed to the vault's public key like the rest), then every
            // other process of this app.
            for (action in listOf(RecorderService.ACTION_STOP, RecorderService.ACTION_DISARM)) {
                try {
                    ctx.startService(Intent(ctx, RecorderService::class.java).setAction(action))
                } catch (_: Exception) {
                }
            }
            try {
                ctx.stopService(Intent(ctx, RecorderService::class.java))
            } catch (_: Exception) {
            }
            val me = android.os.Process.myPid()
            val am = ctx.getSystemService(ActivityManager::class.java)
            am?.runningAppProcesses?.forEach { p ->
                if (p.pid != me && p.processName.startsWith(ctx.packageName)) {
                    android.os.Process.killProcess(p.pid)
                }
            }
        }

        override fun keysPresent(): Boolean {
            val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            return VAULT_KEYS.any { ks.containsAlias(it) }
        }

        override fun deleteAllKeys() {
            val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            // Every key this app holds: db0, db1, rc0, the legacy ones, and
            // flutter_secure_storage's. An app sees only its own keys.
            for (alias in ks.aliases().toList()) {
                if (alias == PENDING_KEY) continue
                try {
                    ks.deleteEntry(alias)
                } catch (_: Exception) {
                }
            }
            // The ones everything depends on must be gone. (Another may be
            // made again meanwhile, by flutter_secure_storage reading its
            // settings: it protects none of this, and its file goes too.)
            val ks2 = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            val left = VAULT_KEYS.filter { ks2.containsAlias(it) }
            if (left.isNotEmpty()) throw IllegalStateException("keys left: $left")
        }

        private fun pendingKey(create: Boolean): javax.crypto.SecretKey? {
            val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            (ks.getKey(PENDING_KEY, null) as? javax.crypto.SecretKey)?.let { return it }
            if (!create) return null
            val g = javax.crypto.KeyGenerator.getInstance(android.security.keystore.KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            g.init(
                android.security.keystore.KeyGenParameterSpec.Builder(
                    PENDING_KEY,
                    android.security.keystore.KeyProperties.PURPOSE_ENCRYPT or android.security.keystore.KeyProperties.PURPOSE_DECRYPT,
                )
                    .setBlockModes(android.security.keystore.KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(android.security.keystore.KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build(),
            )
            return g.generateKey()
        }

        override fun sealPending(plain: ByteArray): ByteArray {
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.ENCRYPT_MODE, pendingKey(true))
            return c.iv + c.doFinal(plain)
        }

        override fun openPending(sealed: ByteArray): ByteArray? {
            val k = pendingKey(false) ?: return null
            return try {
                val c = Cipher.getInstance("AES/GCM/NoPadding")
                c.init(Cipher.DECRYPT_MODE, k, javax.crypto.spec.GCMParameterSpec(128, sealed, 0, 12))
                c.doFinal(sealed, 12, sealed.size - 12)
            } catch (_: Exception) {
                null
            }
        }

        override fun deletePendingKey() {
            try {
                KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(PENDING_KEY)
            } catch (_: Exception) {
            }
        }

        override fun sendReceipt(p: Pending, receipt: ByteArray): Int {
            val body = org.json.JSONObject().put("receipt", android.util.Base64.encodeToString(receipt, android.util.Base64.NO_WRAP)).toString()
            return Outbox.sendOnce(ctx, p.server, p.pins, p.tor, p.torSigner, p.token, "/v1/orders/${p.orderId}/receipt", body.toByteArray()).first
        }

        override fun scheduleRetry(until: Long) {
            Outbox.scheduleJob(ctx)
            Outbox.scheduleAt(ctx, until + 60_000)
        }

        override fun shells(): List<ShellFile> = Shells(ctx).eraseHandles()

        override fun cancelWork() {
            // Cancelled and pruned: no job, finished or not, is left in its
            // database. The database itself stays (it is open in this process
            // and WorkManager would only make it again).
            val wm = WorkManager.getInstance(ctx)
            wm.cancelAllWork().result.get()
            wm.pruneWork().result.get()
        }
    }
}
