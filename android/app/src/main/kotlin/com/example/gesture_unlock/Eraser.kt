package com.example.gesture_unlock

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
    enum class Step { FLAG, PROCESSES, KEYS, CONTAINER, FILES, WORK, DONE }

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
        fun stopOtherProcesses()
        fun deleteAllKeys()
        fun cancelWork()
    }

    companion object {
        /** Under [Target.noBackup]: the last step done. */
        const val FLAG = "tc"

        /** The keys the vault, the rollback state and the queue depend on. */
        val VAULT_KEYS = listOf("db0", "db1", "rc0")

        const val CONTAINER = "thumbnails.cache"

        /** WorkManager's database, in the no-backup folder: open in this process. */
        const val WORK_DB = "androidx.work.workdb"

        private val random = SecureRandom()

        /** One erase at a time in this process. */
        private val running = Any()

        fun pending(t: Target) = File(t.noBackup, FLAG).exists()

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
            Step.FILES -> t.roots.forEach { sweep(it) }
            Step.WORK -> t.cancelWork()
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
                    Root(ctx.noBackupFilesDir, keep = setOf(FLAG, "$FLAG.t"), keepPrefix = listOf(WORK_DB)),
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

        override fun deleteAllKeys() {
            val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            // Every key this app holds: db0, db1, rc0, the legacy ones, and
            // flutter_secure_storage's. An app sees only its own keys.
            for (alias in ks.aliases().toList()) {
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
