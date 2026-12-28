package com.videotrimmer.local

import android.app.usage.StorageStatsManager
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.os.storage.StorageManager
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterShellArgs
import io.flutter.plugin.common.MethodChannel
import android.os.Handler
import android.os.Looper
import java.io.File
import java.io.RandomAccessFile
import java.security.KeyStore
import java.security.SecureRandom
import java.util.concurrent.Executors
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

class MainActivity : FlutterActivity() {
    companion object {
        /** An activity of the app exists in this process (Stage 4d: an erase ends the process then). */
        @Volatile var alive = false

        /** Debug builds only: see "job" in [onCreate]. */
        private var jobAfterFinish = false
        private const val SECURITY_CHANNEL = "app.media/window"
        private const val KEYS_CHANNEL = "app.media/hw"
        private const val PDF_CHANNEL = "app.media/doc"
        private const val RECORDER_CHANNEL = "app.media/rec"
        private const val CAMERA_CHANNEL = "app.media/camera"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"

        // Neutral alias names: nothing in the keystore says "vault".
        private const val DEVICE_HMAC_ALIAS = "db0"

        // Biometric-bound keys from an earlier version (gesture + fingerprint
        // unlock, since removed). Deleted on startup so old slots are dead.
        private val LEGACY_BIO_ALIASES = listOf("k0", "k1", "k2", "k3")
        private const val GCM_IV_LEN = 12
        private const val GCM_TAG_BITS = 128
    }

    private val keyStore: KeyStore by lazy { KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) } }

    // Bulk crypto and file filling run off the platform thread; results are
    // posted back to it, as MethodChannel requires.
    private val worker = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val random = SecureRandom()

    private fun inBackground(result: MethodChannel.Result, block: () -> Any?) {
        worker.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (e: ChunkAuthException) {
                mainHandler.post { result.error("auth", e.index.toString(), null) }
            } catch (e: Throwable) {
                // Throwable, not Exception: an OutOfMemoryError here would
                // otherwise kill the app.
                mainHandler.post { result.error("bulk", e.message, null) }
            }
        }
    }

    private class ChunkAuthException(val index: Int) : Exception()

    // The hardware key chain (HardwareKey) on a thread of its own: a PIN
    // check never waits behind bulk crypto, nor holds up the platform thread.
    private val keyWorker = Executors.newSingleThreadExecutor()

    private fun onKeyThread(result: MethodChannel.Result, block: () -> Any?) {
        keyWorker.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (e: Throwable) {
                mainHandler.post { result.error("keystore", e.javaClass.simpleName, null) }
            }
        }
    }

    private val pdfSandbox by lazy { PdfSandbox(this) }
    private val previews by lazy { PreviewMaker(applicationContext, pdfSandbox) }
    private val outbox by lazy { Outbox(applicationContext) }
    private var camera: VaultCamera? = null
    private val mover by lazy { FileMover(this) }
    private val exportWriter by lazy { ExportWriter(this) }
    private val trimmer by lazy { VideoTrimmer(this) }
    private val gallery by lazy { Gallery(this) }

    @Deprecated("Deprecated in Android")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: android.content.Intent?) {
        if (mover.onActivityResult(requestCode, resultCode, data)) return
        if (exportWriter.onActivityResult(requestCode, resultCode, data)) return
        if (trimmer.onActivityResult(requestCode, resultCode, data)) return
        if (gallery.onActivityResult(requestCode, resultCode)) return
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        if (gallery.onRequestPermissionsResult(requestCode)) return
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    /** Whether vault text was copied since the clipboard was last cleared. */
    private var copiedSensitive = false

    /** Videos being streamed into the vault, by handle. */
    private val exports = HashMap<Int, StagedExport>()
    private var nextExport = 1

    // ─── Ending the process on lock ─────────────────────────────────
    //
    // This process holds the keys of an open vault. Dart wipes the ones it
    // can when the vault locks, but copies it can't reach (strings, freed
    // memory not yet reused) would stay until the process ends, and the app
    // process otherwise lives on for hours. So every lock ends it. The
    // hidden recorder and the upload queue don't need it: the recorder runs
    // in a process of its own, and the queue's worker starts a fresh, empty
    // one when it runs.

    /** To Dart, for what [onStart] has to say. */
    private var security: MethodChannel? = null

    /**
     * When the app was left, by a clock that counts sleep and can't be set.
     * Null once it is in front again. Not already in onStart: under the
     * phone's lock screen, say, Android can start and stop the activity
     * without ever resuming it, and the time goes on from the first stop.
     */
    private var leftAt: Long? = null

    /** Between onStart and onStop: the app is on screen. */
    private var visible = false

    /** The vault was locked: end the process as soon as it is safe to. */
    private var ending = false

    override fun onStart() {
        // How long the app was away: Dart's timers stood still if the phone
        // slept, and the vault may have to lock (UnlockProvider). Before
        // super.onStart(), and so before Flutter tells Dart that the app is
        // coming back (onResume) and draws anything.
        leftAt?.let { security?.invokeMethod("away", android.os.SystemClock.elapsedRealtime() - it) }
        super.onStart()
        visible = true
    }

    override fun onResume() {
        super.onResume()
        leftAt = null
    }

    override fun onStop() {
        if (leftAt == null) leftAt = android.os.SystemClock.elapsedRealtime()
        super.onStop()
        visible = false
        // A skin chosen in the vault shows once the app is left locked (Skins).
        if (ending) Skins.applyPending(applicationContext)
        // Android saves this screen's state just after onStop returns; only
        // then can the process end without the app being dropped.
        if (ending) mainHandler.postDelayed(::die, 300)
    }

    /**
     * Called by Dart once the vault is locked and the cover is drawn. Off
     * screen (app switched away, screen off) the process ends at once; the
     * app starts afresh at the cover when it is next opened. On screen it
     * opens [ReopenActivity] over itself and ends once that has hidden it.
     */
    private fun endProcess() {
        if (ending) return
        ending = true
        if (!visible) {
            // Left with Home, say: onStop came before the lock, so a chosen
            // skin is applied here.
            applySkinAndDie()
            return
        }
        try {
            startActivity(
                android.content.Intent(this, ReopenActivity::class.java)
                    .putExtra(ReopenRule.SINCE, android.os.SystemClock.elapsedRealtime()),
            )
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        } catch (_: Exception) {
            die()
            return
        }
        // Should onStop never come, the process ends anyway: a locked vault
        // matters more than how the app looks. onStop would have applied a
        // chosen skin.
        mainHandler.postDelayed(::applySkinAndDie, ReopenRule.LIMIT_MS)
    }

    /** The process ends whatever happens to the skin. */
    private fun applySkinAndDie() {
        try {
            Skins.applyPending(applicationContext)
        } finally {
            die()
        }
    }

    /** Dart asked for the PIN screen, not the cover, once the app is back. */
    private var comeBackAt = false

    /** This process is the one that was asked for. */
    private var cameBackAt = false

    override fun onSaveInstanceState(outState: android.os.Bundle) {
        super.onSaveInstanceState(outState)
        // Kept by the system in memory, not on disk. The time: only for the
        // start that follows at once, not one hours later (left with Home
        // while ReopenActivity was showing).
        if (ending && comeBackAt) outState.putLong("at", android.os.SystemClock.elapsedRealtime())
    }

    private fun die() {
        android.os.Process.killProcess(android.os.Process.myPid())
    }

    override fun onDestroy() {
        alive = false
        // tool/remote_erase_test.py: the job, with no activity left (as on a
        // locked phone whose app is in the background).
        if (jobAfterFinish) Outbox.scheduleNow(applicationContext)
        camera?.shutdown()
        synchronized(exports) {
            exports.values.forEach { it.close() }
            exports.clear()
        }
        super.onDestroy()
        // Dart has ended with this screen, but the service would keep the
        // process, and what was in its memory.
        if (SyncService.wanted && !isChangingConfigurations) SyncService.endProcess(applicationContext)
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        // An erase that was interrupted (Stage 4d) is finished before
        // Flutter starts: the keys go now, before Dart could open the
        // container; the rest (overwriting it) carries on in the background.
        // tool/erase_kill_test.sh hooks, debug builds only (run-as needs a debug
        // build anyway): set up a phone to erase, or stop an erase right after the
        // keys and end the process, as a phone switched off at that moment.
        if (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0) {
            when (intent?.getStringExtra(Tx.erasetest)) {
                "prepare" -> prepareEraseTest()
                "stopAfterKeys" -> {
                    Eraser(Eraser.OnPhone(applicationContext)).runThroughKeys()
                    android.os.Process.killProcess(android.os.Process.myPid())
                }
                // tool/remote_erase_test.py: the locked queue's state, as the
                // vault would leave it (base64 JSON in "state"); the process
                // ends before anything else runs (no check-in yet).
                "arm" -> {
                    Outbox(applicationContext).armForTest(
                        org.json.JSONObject(String(android.util.Base64.decode(intent.getStringExtra("state"), 0))),
                    )
                    android.os.Process.killProcess(android.os.Process.myPid())
                }
                // The job runs once the activity is gone.
                "job" -> jobAfterFinish = true
                // The open app checks in now (the open-vault path).
                "checkinNow" -> Thread { Outbox(applicationContext).listen(force = true) }.start()
                // The emergency stop (what the stop code and a decoy's unlock do to the queue).
                "stopQueue" -> Outbox(applicationContext).stop()
            }
            if (intent?.getStringExtra(Tx.shellstest) == "probe") Thread { probeShells() }.start()
        }
        Eraser.resumeAtStart(Eraser.OnPhone(applicationContext), erasing)
        // A locked-upload job stored before the classes moved package.
        Thread { Outbox.refreshJob(applicationContext) }.start()
        super.onCreate(savedInstanceState)
        val at = savedInstanceState?.getLong("at", 0L) ?: 0L
        cameBackAt = at > 0 && android.os.SystemClock.elapsedRealtime() - at in 0..10_000
        alive = true
        if (jobAfterFinish) finish()
    }

    /**
     * Debug builds only (tool/erase_kill_test.sh): the hardware keys made, a
     * container-sized file, a waiting recording, a preview, a queue, an old
     * export and a file nobody names in the cache, so an erase has
     * something of each kind to remove. Not a real vault: the eraser does
     * not read what it erases.
     */
    private fun prepareEraseTest() {
        deviceHmac(ByteArray(32))
        HardwareKey.key(keyStore)
        val c = java.io.File(filesDir, Eraser.CONTAINER)
        java.io.RandomAccessFile(c, "rw").use { raf ->
            val block = ByteArray(1 shl 20) { (it * 31).toByte() }
            raf.setLength(0)
            repeat(16) { raf.write(block) }
        }
        java.io.File(noBackupFilesDir, "media_cache").apply { mkdirs() }.resolve("rec-test").writeBytes(ByteArray(5000))
        java.io.File(noBackupFilesDir, "pv").apply { mkdirs() }.resolve("p.bin").writeBytes(ByteArray(500))
        java.io.File(noBackupFilesDir, "rc/q").apply { mkdirs() }.resolve("e1").writeBytes(ByteArray(400))
        java.io.File(noBackupFilesDir, "rc").resolve("s").writeBytes(ByteArray(40))
        getExternalFilesDir(android.os.Environment.DIRECTORY_DOWNLOADS)?.apply { mkdirs() }
            ?.resolve("Interview notes.pdf")?.writeBytes(ByteArray(4096) { 7 })
        cacheDir.resolve("unknown-future-file").writeText(Tx.erasedByRule)
    }

    private val shells by lazy { Shells(applicationContext) }

    /**
     * Debug builds only (tool/shells_test.sh, first check): every usable
     * shell is opened through its provider, written and read back; the
     * outcome goes to files/shells_probe.txt.
     */
    private fun probeShells() {
        val out = StringBuilder()
        for (slot in Shells.SUFFIXES.indices) {
            val pkg = shells.packageOf(slot)
            val usable = shells.usable(slot)
            var line = "$pkg usable=$usable"
            if (usable) {
                line += try {
                    shells.open(slot)!!.use { pfd ->
                        val fd = pfd.fileDescriptor
                        val data = "probe-$slot".toByteArray()
                        android.system.Os.pwrite(fd, data, 0, data.size, 0)
                        android.system.Os.fsync(fd)
                        val back = ByteArray(data.size)
                        android.system.Os.pread(fd, back, 0, back.size, 0)
                        " readBack=${String(back)} size=${android.system.Os.fstat(fd).st_size}"
                    }
                } catch (e: Exception) {
                    " error=${e.javaClass.simpleName}:${e.message}"
                }
            }
            out.append(line).append("\n")
        }
        java.io.File(filesDir, Tx.shellsProbeTxt).writeText(out.toString())
    }

    /** Erasing (Stage 4d): one at a time, off the platform thread. */
    private val erasing = Executors.newSingleThreadExecutor()

    // By default Flutter reads engine switches from the launching intent,
    // which any app on the phone can send. Some of them make the engine
    // write what it draws to disk. Take none.
    override fun getFlutterShellArgs(): FlutterShellArgs = FlutterShellArgs(arrayOf())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        // No field in this app is offered to the phone's autofill or
        // password service: they would be told which app and which field.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            window.decorView.importantForAutofill = android.view.View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
        }
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        // FLAG_SECURE is applied only inside the vault; the cover app
        // must behave normally (screenshots allowed).
        security = MethodChannel(messenger, SECURITY_CHANNEL)
        security?.setMethodCallHandler { call, result ->
            when (call.method) {
                "setSecureFlag" -> {
                    val enable = call.argument<Boolean>("enable") ?: true
                    if (enable) {
                        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    } else {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    }
                    // Wherever screenshots are blocked, other apps' floating
                    // windows are hidden too, so none can sit over the PIN
                    // field or the vault and pass for part of it.
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        window.setHideOverlayWindows(enable)
                    }
                    result.success(true)
                }
                // What the window is set to, so a device test can check it.
                "windowState" -> result.success(
                    mapOf(
                        "autofill" to if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            window.decorView.importantForAutofill
                        } else {
                            -1
                        },
                    ),
                )
                // For lockouts: time since boot can't be moved from Settings
                // the way the wall clock can.
                "clock" -> result.success(
                    mapOf(
                        "elapsed" to android.os.SystemClock.elapsedRealtime(),
                        "boot" to android.provider.Settings.Global.getInt(
                            contentResolver,
                            android.provider.Settings.Global.BOOT_COUNT,
                            -1,
                        ),
                    ),
                )
                // Answers once what flutter_secure_storage has written is on
                // disk. It writes with apply(), which Android puts there up
                // to 100 ms later: a process that ends before that takes it
                // along (AuthService). A commit without a change writes what
                // is left of that, and waits for it. On a thread of its own:
                // a disk or a key that hangs holds up nothing else.
                "settingsOnDisk" -> Thread {
                    val done = try {
                        applicationContext.getSharedPreferences("FlutterSecureStorage", MODE_PRIVATE).edit().commit()
                    } catch (_: Exception) {
                        false
                    }
                    mainHandler.post { result.success(done) }
                }.start()
                "copySensitive" -> {
                    // Marked sensitive: keyboards keep it out of their
                    // clipboard history, and Android hides its preview.
                    val cm = getSystemService(android.content.ClipboardManager::class.java)
                    val clip = android.content.ClipData.newPlainText("", call.argument<String>("text") ?: "")
                    clip.description.extras = android.os.PersistableBundle().apply {
                        putBoolean("android.content.extra.IS_SENSITIVE", true)
                    }
                    cm.setPrimaryClip(clip)
                    copiedSensitive = true
                    result.success(true)
                }
                "clearSensitive" -> {
                    if (copiedSensitive) {
                        val cm = getSystemService(android.content.ClipboardManager::class.java)
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                cm.clearPrimaryClip()
                            } else {
                                cm.setPrimaryClip(android.content.ClipData.newPlainText("", ""))
                            }
                        } catch (_: Exception) {
                        }
                        copiedSensitive = false
                    }
                    result.success(true)
                }
                // The "This phone" panel: read now, from the system, nothing
                // stored and nothing sent anywhere.
                "phoneInfo" -> onKeyThread(result) { PhoneInfo.read(this, keyStore) }
                // The opt-in notification about erase orders (OrderNotice):
                // Android 13+ asks the user once.
                "askNotifications" -> {
                    if (Build.VERSION.SDK_INT >= 33 &&
                        checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != android.content.pm.PackageManager.PERMISSION_GRANTED
                    ) {
                        requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 4407)
                    }
                    result.success(true)
                }
                "comeBackAt" -> {
                    comeBackAt = true
                    result.success(null)
                }
                "cameBackAt" -> {
                    result.success(cameBackAt)
                    cameBackAt = false
                }
                "leave" -> result.success(moveTaskToBack(true))
                "endProcess" -> {
                    result.success(true)
                    // After the reply has gone out, so Dart isn't left waiting.
                    mainHandler.post(::endProcess)
                }
                "setKeepScreenOn" -> {
                    if (call.argument<Boolean>("on") == true) {
                        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    } else {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    }
                    result.success(true)
                }
                // Real storage totals for the cover file manager, the same
                // figures the system's own Settings shows.
                "storageStats" -> {
                    try {
                        val totals = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            val ssm = getSystemService(StorageStatsManager::class.java)
                            ssm.getTotalBytes(StorageManager.UUID_DEFAULT) to
                                ssm.getFreeBytes(StorageManager.UUID_DEFAULT)
                        } else {
                            val fs = StatFs(Environment.getDataDirectory().path)
                            fs.totalBytes to fs.availableBytes
                        }
                        val usable = PhoneStorage.free(filesDir) { RecorderService.stagingDir(this) }
                        result.success(mapOf("total" to totals.first, "free" to totals.second, "usable" to usable))
                    } catch (e: Exception) {
                        result.error("storage", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        val run = MethodChannel(messenger, "app.media/run")
        run.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> SyncService.start(applicationContext, { run.invokeMethod("ended", null) }) { result.success(it) }
                "stop" -> {
                    SyncService.stop(applicationContext)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(messenger, PDF_CHANNEL).setMethodCallHandler { call, result ->
            pdfSandbox.handle(call, result)
        }

        // Uploading while the vault is locked (see Outbox).
        MethodChannel(messenger, "app.media/sync").setMethodCallHandler { call, result ->
            outbox.handle(call, result)
        }

        // Backup previews (see PreviewMaker), and whether the network costs
        // money (originals can wait for Wi-Fi).
        MethodChannel(messenger, "app.media/thumbs").setMethodCallHandler { call, result ->
            if (call.method == "unmetered") {
                val cm = getSystemService(android.net.ConnectivityManager::class.java)
                val caps = cm?.getNetworkCapabilities(cm.activeNetwork)
                result.success(caps?.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_NOT_METERED) == true)
            } else {
                previews.handle(call, result)
            }
        }
        // Made now, not at its first use: it shreds what a killed app left.
        previews

        MethodChannel(messenger, RECORDER_CHANNEL).setMethodCallHandler { call, result ->
            handleRecorder(call, result)
        }

        // Network availability, for automatic backup (a pocket of signal
        // starts a backup at once).
        io.flutter.plugin.common.EventChannel(messenger, "app.media/net").setStreamHandler(
            object : io.flutter.plugin.common.EventChannel.StreamHandler {
                private var callback: android.net.ConnectivityManager.NetworkCallback? = null

                override fun onListen(arguments: Any?, events: io.flutter.plugin.common.EventChannel.EventSink) {
                    val cm = getSystemService(android.net.ConnectivityManager::class.java)
                    fun send() {
                        val caps = cm.getNetworkCapabilities(cm.activeNetwork)
                        val online = caps?.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET) == true
                        val unmetered = caps?.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_NOT_METERED) == true
                        mainHandler.post { events.success(mapOf("online" to online, "unmetered" to unmetered)) }
                    }
                    val cb = object : android.net.ConnectivityManager.NetworkCallback() {
                        override fun onAvailable(network: android.net.Network) = send()
                        override fun onLost(network: android.net.Network) = send()
                        override fun onCapabilitiesChanged(network: android.net.Network, c: android.net.NetworkCapabilities) = send()
                    }
                    callback = cb
                    try {
                        cm.registerDefaultNetworkCallback(cb)
                    } catch (_: Exception) {
                    }
                    send()
                }

                override fun onCancel(arguments: Any?) {
                    val cb = callback ?: return
                    callback = null
                    try {
                        getSystemService(android.net.ConnectivityManager::class.java).unregisterNetworkCallback(cb)
                    } catch (_: Exception) {
                    }
                }
            },
        )

        MethodChannel(messenger, "app.media/copy").setMethodCallHandler { call, result ->
            mover.handle(call, result)
        }
        MethodChannel(messenger, "app.media/out").setMethodCallHandler { call, result ->
            exportWriter.handle(call, result)
        }
        MethodChannel(messenger, "app.trim/video").setMethodCallHandler { call, result ->
            trimmer.handle(call, result)
        }
        MethodChannel(messenger, "app.trim/gallery").setMethodCallHandler { call, result ->
            gallery.handle(call, result)
        }

        val cam = VaultCamera(this, flutterEngine.renderer, gallery)
        camera = cam
        MethodChannel(messenger, CAMERA_CHANNEL).setMethodCallHandler { call, result ->
            cam.handle(call, result)
        }

        worker.execute {
            try {
                LEGACY_BIO_ALIASES.forEach { if (keyStore.containsAlias(it)) keyStore.deleteEntry(it) }
            } catch (_: Exception) {
                // Best effort; nothing depends on these keys any more.
            }
        }

        // Stage 4d: erases everything (see Eraser). Answers once the keys are
        // gone (after that nothing can be read); the rest goes on behind.
        MethodChannel(messenger, "app.media/clean").setMethodCallHandler { call, result ->
            when (call.method) {
                Tx.erase -> erasing.execute {
                    val target = Eraser.OnPhone(applicationContext)
                    try {
                        Eraser(target).runThroughKeys()
                        mainHandler.post { result.success(true) }
                    } catch (e: Throwable) {
                        mainHandler.post { result.error(Tx.erase, e.javaClass.simpleName, null) }
                        return@execute
                    }
                    try {
                        Eraser(target).run()
                    } catch (_: Throwable) {
                        // Finished at the next start (the flag stays).
                    }
                }
                // Device tests: whether an erase is still unfinished.
                "pending" -> result.success(Eraser.pending(Eraser.OnPhone(applicationContext)))
                // Device tests, debug builds only: an erase stopped right
                // after the keys are gone (as if the phone went off then),
                // and what the next start does about it (the same code as
                // onCreate).
                Tx.erasethroughkeys, "resumeAsAtStart" -> {
                    if (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE == 0) {
                        result.notImplemented()
                    } else {
                        val target = Eraser.OnPhone(applicationContext)
                        if (call.method == Tx.erasethroughkeys) {
                            Eraser(target).runThroughKeys()
                        } else {
                            Eraser.resumeAtStart(target, erasing)
                        }
                        result.success(true)
                    }
                }
                else -> result.notImplemented()
            }
        }

        // Stage 4e: the storage shells (Shells.kt, docs/SHELLS_DESIGN.md).
        MethodChannel(messenger, "app.media/packs").setMethodCallHandler { call, result ->
            if (call.method == "testPhase") {
                // tool/shells_test.sh, debug builds only: which phase to run.
                val debug = applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0
                result.success(if (debug) intent?.getStringExtra(Tx.shellstest) else null)
            } else {
                shells.handle(this, call, result)
            }
        }

        MethodChannel(messenger, KEYS_CHANNEL).setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "deviceHmac" -> result.success(deviceHmac(call.argument<ByteArray>("data")!!))
                    // About a second of work: off the platform thread.
                    "hwChain" -> onKeyThread(result) {
                        HardwareKey.chain(keyStore, call.argument<ByteArray>("data")!!, call.argument<Int>("rounds")!!)
                    }
                    "hwMeasure" -> onKeyThread(result) { HardwareKey.measureRoundNanos(keyStore) }
                    // Whether the hardware keys a vault needs exist (Stage
                    // 4d: a container without them is an erased one). Makes
                    // no key.
                    "keysPresent" -> onKeyThread(result) {
                        keyStore.containsAlias(DEVICE_HMAC_ALIAS) || keyStore.containsAlias(HardwareKey.ALIAS)
                    }
                    "gcmSealChunks" -> inBackground(result) {
                        gcmSealChunks(
                            call.argument<ByteArray>("key")!!,
                            call.argument<List<ByteArray>>("plains")!!,
                            call.argument<List<ByteArray>>("aads")!!,
                            call.argument<Int>("chunkSize")!!,
                        )
                    }
                    "gcmOpenChunks" -> inBackground(result) {
                        gcmOpenChunks(
                            call.argument<ByteArray>("key")!!,
                            call.argument<List<ByteArray>>(Tx.sealed)!!,
                            call.argument<List<ByteArray>>("aads")!!,
                        )
                    }
                    "fillRandom" -> inBackground(result) {
                        fillRandom(
                            call.argument<String>("path")!!,
                            (call.argument<Number>("offset")!!).toLong(),
                            (call.argument<Number>("length")!!).toLong(),
                        )
                        true
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("keystore", e.message, null)
            }
        }
    }

    // ─── Recorder ───────────────────────────────────────────────────
    //
    // See RecorderService and RecordingFormat. The vault's private key only
    // passes through here to open finished recordings, in memory.

    private fun recorderIntent(action: String) =
        android.content.Intent(this, RecorderService::class.java).setAction(action)

    private fun startRecorderService(intent: android.content.Intent) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent) else startService(intent)
    }

    private fun handleRecorder(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "keyPair" -> {
                    val (pub, priv) = RecordingFormat.newVaultKeyPair()
                    result.success(mapOf("pub" to pub, "priv" to priv))
                }
                // The recorder runs in a process of its own (see RecorderState).
                "status" -> onRecorderThread(result) { RecorderState.toStatusMap(RecorderState.query(this)) }
                "arm" -> {
                    startRecorderService(
                        recorderIntent(RecorderService.ACTION_ARM)
                            .putExtra(RecorderService.EXTRA_KEY, call.argument<ByteArray>("key")!!)
                            .putExtra(RecorderService.EXTRA_VIBRATE, call.argument<Boolean>("vibrate") ?: true)
                            .putExtra(RecorderService.EXTRA_ALWAYS_LISTEN, call.argument<Boolean>("alwaysListen") ?: false)
                            .putExtra(RecorderService.EXTRA_BUTTON, call.argument<Int>("button") ?: -1)
                            .putExtra(RecorderService.EXTRA_PRESSES, call.argument<Int>("presses") ?: 3)
                            .putExtra(RecorderService.EXTRA_ASSIST, call.argument<Boolean>("assist") ?: false)
                            .putExtra(RecorderService.EXTRA_CAPTURE, call.argument<Boolean>("capture") ?: false)
                            .let { Quality.from(call).putInto(it) },
                    )
                    result.success(true)
                }
                "assistState" -> result.success(
                    mapOf(
                        "enabled" to AssistTriggerActivity.isEnabled(this),
                        "holder" to AssistTriggerActivity.isAssistant(this),
                    ),
                )
                "setAssistEnabled" -> {
                    AssistTriggerActivity.setEnabled(this, call.argument<Boolean>("on") == true)
                    result.success(true)
                }
                "openAssistSettings" -> result.success(AssistTriggerActivity.openSettings(this))
                "disarm" -> onRecorderThread(result) {
                    if (RecorderState.query(this).getBoolean("running")) {
                        mainHandler.post { startService(recorderIntent(RecorderService.ACTION_DISARM)) }
                    }
                    true
                }
                "record" -> {
                    startRecorderService(
                        recorderIntent(RecorderService.ACTION_RECORD)
                            .putExtra(RecorderService.EXTRA_KEY, call.argument<ByteArray>("key")!!)
                            .putExtra(
                                RecorderService.EXTRA_ROTATE_FRAMES,
                                call.argument<Int>("rotateFrames") ?: RecorderThread.FRAMES_PER_FILE,
                            )
                            .putExtra(RecorderService.EXTRA_LEGACY_V1, call.argument<Boolean>("legacyV1") ?: false),
                    )
                    result.success(true)
                }
                "stop" -> onRecorderThread(result) {
                    if (RecorderState.query(this).getBoolean("running")) {
                        mainHandler.post { startService(recorderIntent(RecorderService.ACTION_STOP)) }
                    }
                    true
                }
                "pending" -> onRecorderThread(result) {
                    // List first, then read the active files: read the other
                    // way round, a rotation in between would offer the part
                    // that was just started.
                    val listed = RecorderService.stagingDir(this).listFiles()
                    val active = activePaths()
                    val files = listed
                        ?.filter { it.isFile && it.name.endsWith(".bin") && it.absolutePath !in active }
                        ?.sortedBy { it.lastModified() }
                        ?: emptyList()
                    files.map { mapOf("id" to it.name, "size" to it.length(), "modified" to it.lastModified()) }
                }
                "open" -> inBackground(result) {
                    val file = stagedFile(call.argument<String>("id")!!)
                    val key = call.argument<ByteArray>("key")!!
                    val pub = call.argument<ByteArray>("pub")
                    try {
                        // Never open a file that is still being written.
                        val usable = file.exists() && !isActive(file)
                        val kind = if (usable) RecordingReader.probe(file, pub, key) else null
                        val rec = if (kind == RecordingReader.Kind.AUDIO || kind == RecordingReader.Kind.EMPTY) {
                            RecordingReader.open(file, pub, key)
                        } else {
                            null
                        }
                        if (kind == RecordingReader.Kind.VIDEO || kind == RecordingReader.Kind.RAW) {
                            mapOf("video" to true) // too large for memory: "videoOpen"
                        } else if (kind == RecordingReader.Kind.PHOTO) {
                            // Not whole (the phone died as it was written): nothing to keep.
                            val photo = RecordingReader.openPhoto(file, pub, key)
                            if (photo == null) {
                                mapOf("empty" to true)
                            } else {
                                mapOf("photo" to true, "data" to photo.second, "startedAt" to photo.first)
                            }
                        } else if (rec == null) {
                            null
                        } else if (rec.frames.isEmpty() || rec.sampleRate == 0) {
                            mapOf("empty" to true)
                        } else {
                            val (data, ext) = RecordingPacker.pack(rec)
                            rec.wipe()
                            mapOf(
                                "data" to data,
                                "ext" to ext,
                                "startedAt" to rec.startedAtMs,
                                "durationMs" to rec.durationMs,
                                "complete" to rec.complete,
                                "soundMissingMs" to rec.missingUs / 1000,
                            )
                        }
                    } finally {
                        key.fill(0)
                    }
                }
                // Which of a vault's key pairs a staged file is sealed to,
                // from the public keys alone (see SegmentReader.owner): the
                // private key then crosses over only for the file's owner.
                "owner" -> inBackground(result) {
                    val file = stagedFile(call.argument<String>("id")!!)
                    if (!file.exists() || isActive(file)) {
                        SegmentReader.OWNER_UNKNOWN
                    } else {
                        SegmentReader.owner(file, call.argument<List<ByteArray>>("pubs")!!)
                    }
                }
                "discard" -> inBackground(result) {
                    val f = stagedFile(call.argument<String>("id")!!)
                    if (f.exists() && !isActive(f)) RecordingFormat.shred(f)
                    true
                }
                "keepPhoto" -> inBackground(result) {
                    // The vault has no room for it: it waits, as the capture keys' photos do.
                    val file = RecordingFormat.newFile(RecorderService.stagingDir(this))
                    val writing = VaultCamera.inUse.writer()
                    writing(listOf(file))
                    try {
                        StagedPhoto.write(
                            file,
                            call.argument<ByteArray>("key")!!,
                            call.argument<ByteArray>("jpeg")!!,
                            call.argument<Number>("at")!!.toLong(),
                        )
                    } finally {
                        writing(emptyList())
                    }
                    file.name
                }
                "videoOpen" -> inBackground(result) {
                    val file = stagedFile(call.argument<String>("id")!!)
                    val key = call.argument<ByteArray>("key")!!
                    val pub = call.argument<ByteArray>("pub")
                    try {
                        val usable = file.exists() && !isActive(file)
                        if (usable && RecordingReader.probe(file, pub, key) == RecordingReader.Kind.RAW) {
                            // Not whole (the phone died as it was written): nothing to keep.
                            val raw = RawExporter.open(file, pub, key) ?: return@inBackground mapOf("empty" to true)
                            return@inBackground mapOf(
                                "handle" to synchronized(exports) { (nextExport++).also { exports[it] = raw } },
                                "length" to raw.length,
                                "startedAt" to raw.takenAtMs,
                                "durationMs" to 0L,
                                "complete" to true,
                                "raw" to true,
                            )
                        }
                        val ex = if (usable) Mp4Exporter.open(file, pub, key) else null
                        if (ex == null) {
                            null
                        } else if (ex.scan.count == 0) {
                            ex.close()
                            mapOf("empty" to true)
                        } else {
                            val handle = synchronized(exports) { (nextExport++).also { exports[it] = ex } }
                            val v = ex.scan.tracks.firstOrNull { it.isVideo }
                            mapOf(
                                "handle" to handle,
                                "length" to ex.length,
                                "startedAt" to ex.scan.startedAtMs,
                                "durationMs" to ex.scan.durationMs,
                                "complete" to ex.scan.complete,
                                "soundMissingMs" to ex.scan.missingUs / 1000,
                                "part" to ex.scan.part,
                                "width" to (v?.a ?: 0),
                                "height" to (v?.b ?: 0),
                                "rotation" to (v?.rotation ?: 0),
                            )
                        }
                    } finally {
                        key.fill(0)
                    }
                }
                "videoRead" -> inBackground(result) {
                    val ex = synchronized(exports) { exports[call.argument<Int>("handle")!!] }
                        ?: throw IllegalStateException("no such export")
                    ex.read(call.argument<Int>("max") ?: (1 shl 20))
                }
                "videoClose" -> {
                    val ex = synchronized(exports) { exports.remove(call.argument<Int>("handle")!!) }
                    worker.execute { ex?.close() }
                    result.success(true)
                }
                "probeMedia" -> inBackground(result) {
                    // Debug builds only: what Android's own parser makes of an
                    // MP4 (tests check the vault's MP4 writer with it).
                    check(applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
                    probeMedia(call.argument<ByteArray>("data")!!)
                }
                "stagingPath" -> result.success(RecorderService.stagingDir(this).absolutePath)
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("recorder", e.message, null)
        }
    }

    /**
     * Staged files still being written: the in-vault camera's (this
     * process) and the hidden recorder's (its own process).
     */
    private fun activePaths(): Set<String> =
        RecorderState.activePaths(RecorderState.query(this)) + VaultCamera.inUse.files.map { it.absolutePath }

    private fun isActive(f: File) = f.absolutePath in activePaths()

    // Asking the recorder's process is a cross-process call (and may start
    // that process): kept off the platform thread, and apart from the bulk
    // crypto worker so a long decryption doesn't hold up a status check.
    private val recorderWorker = Executors.newSingleThreadExecutor()

    private fun onRecorderThread(result: MethodChannel.Result, block: () -> Any?) {
        recorderWorker.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (e: Throwable) {
                mainHandler.post { result.error("recorder", e.message, null) }
            }
        }
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.R)
    private fun probeMedia(data: ByteArray): Map<String, Any?> {
        val fd = android.system.Os.memfd_create("probe", 0)
        try {
            var off = 0
            while (off < data.size) off += android.system.Os.write(fd, data, off, data.size - off)
            android.system.Os.lseek(fd, 0, android.system.OsConstants.SEEK_SET)
            val ex = android.media.MediaExtractor()
            ex.setDataSource(fd)
            val tracks = (0 until ex.trackCount).map { i ->
                val f = ex.getTrackFormat(i)
                mapOf(
                    "mime" to f.getString(android.media.MediaFormat.KEY_MIME),
                    "durationUs" to (if (f.containsKey(android.media.MediaFormat.KEY_DURATION)) f.getLong(android.media.MediaFormat.KEY_DURATION) else -1L),
                    "width" to (if (f.containsKey(android.media.MediaFormat.KEY_WIDTH)) f.getInteger(android.media.MediaFormat.KEY_WIDTH) else 0),
                    "height" to (if (f.containsKey(android.media.MediaFormat.KEY_HEIGHT)) f.getInteger(android.media.MediaFormat.KEY_HEIGHT) else 0),
                    "channels" to (if (f.containsKey(android.media.MediaFormat.KEY_CHANNEL_COUNT)) f.getInteger(android.media.MediaFormat.KEY_CHANNEL_COUNT) else 0),
                    "rate" to (if (f.containsKey(android.media.MediaFormat.KEY_SAMPLE_RATE)) f.getInteger(android.media.MediaFormat.KEY_SAMPLE_RATE) else 0),
                )
            }
            var samples = 0
            var syncs = 0
            for (i in 0 until ex.trackCount) ex.selectTrack(i)
            while (ex.sampleTime >= 0) {
                samples++
                if (ex.sampleFlags and android.media.MediaExtractor.SAMPLE_FLAG_SYNC != 0) syncs++
                ex.advance()
            }
            ex.release()
            val r = android.media.MediaMetadataRetriever()
            r.setDataSource(fd)
            val rotation = r.extractMetadata(android.media.MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
            val duration = r.extractMetadata(android.media.MediaMetadataRetriever.METADATA_KEY_DURATION)
            val frame = r.getFrameAtTime(500_000)
            val frameSize = frame?.let { listOf(it.width, it.height) }
            frame?.recycle()
            r.release()
            return mapOf(
                "tracks" to tracks,
                "samples" to samples,
                "syncs" to syncs,
                "rotation" to rotation,
                "durationMs" to duration,
                "frame" to frameSize,
            )
        } finally {
            android.system.Os.close(fd)
        }
    }

    /** A staged recording by name, refusing anything outside its folder. */
    private fun stagedFile(id: String): File {
        require(STAGED_NAME.matches(id)) { "bad id" }
        return File(RecorderService.stagingDir(this), id)
    }

    private val STAGED_NAME = Regex("^[0-9a-f]{24}[.]bin$")

    // ─── Bulk chunk crypto ──────────────────────────────────────────
    //
    // Same format as the Dart implementation (lib/vault/bulk_crypto.dart):
    // nonce(12) ‖ AES-256-GCM ciphertext ‖ tag(16) ‖ random padding.

    private fun gcmSealChunks(
        key: ByteArray,
        plains: List<ByteArray>,
        aads: List<ByteArray>,
        chunkSize: Int,
    ): List<ByteArray> {
        val k = SecretKeySpec(key, "AES")
        key.fill(0) // SecretKeySpec keeps its own copy
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        return plains.mapIndexed { i, plain ->
            val out = ByteArray(chunkSize)
            val nonce = ByteArray(GCM_IV_LEN).also { random.nextBytes(it) }
            cipher.init(Cipher.ENCRYPT_MODE, k, GCMParameterSpec(GCM_TAG_BITS, nonce))
            cipher.updateAAD(aads[i])
            val sealed = cipher.doFinal(plain)
            val used = GCM_IV_LEN + sealed.size
            require(used <= chunkSize) { "chunk overflow" }
            System.arraycopy(nonce, 0, out, 0, GCM_IV_LEN)
            System.arraycopy(sealed, 0, out, GCM_IV_LEN, sealed.size)
            if (used < chunkSize) {
                val pad = ByteArray(chunkSize - used).also { random.nextBytes(it) }
                System.arraycopy(pad, 0, out, used, pad.size)
            }
            out
        }
    }

    private fun gcmOpenChunks(key: ByteArray, sealed: List<ByteArray>, aads: List<ByteArray>): List<ByteArray> {
        val k = SecretKeySpec(key, "AES")
        key.fill(0) // SecretKeySpec keeps its own copy
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        return sealed.mapIndexed { i, s ->
            if (s.size < GCM_IV_LEN + GCM_TAG_BITS / 8) throw ChunkAuthException(i)
            cipher.init(Cipher.DECRYPT_MODE, k, GCMParameterSpec(GCM_TAG_BITS, s, 0, GCM_IV_LEN))
            cipher.updateAAD(aads[i])
            try {
                cipher.doFinal(s, GCM_IV_LEN, s.size - GCM_IV_LEN)
            } catch (e: AEADBadTagException) {
                throw ChunkAuthException(i)
            }
        }
    }

    /// AES-CTR keystream under a throwaway random key: indistinguishable from
    /// ciphertext, and written straight to disk so it never crosses the channel.
    private fun fillRandom(path: String, offset: Long, length: Long) {
        val key = ByteArray(32).also { random.nextBytes(it) }
        val iv = ByteArray(16).also { random.nextBytes(it) }
        val ctr = Cipher.getInstance("AES/CTR/NoPadding")
        ctr.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv))
        val zeros = ByteArray(1 shl 20)
        RandomAccessFile(File(path), "rw").use { f ->
            f.seek(offset)
            var left = length
            while (left > 0) {
                val n = minOf(left, zeros.size.toLong()).toInt()
                ctr.update(zeros, 0, n)?.let { f.write(it) }
                left -= n
            }
            // A provider may hold back a partial block until doFinal.
            ctr.doFinal().let { if (it.isNotEmpty()) f.write(it) }
            f.fd.sync()
        }
        key.fill(0)
    }

    // ─── Device binding ─────────────────────────────────────────────
    //
    // HMAC-SHA256 under a non-exportable hardware key. Every PIN / gesture
    // guess has to pass through here, so the container can't be attacked
    // offline on another machine.

    private fun deviceHmac(data: ByteArray): ByteArray {
        // Made only if there is none: an existing db0 that can't be read is
        // an error, never replaced (that would lose every vault it binds).
        val key = KeyGuard.existingOrNew(
            DEVICE_HMAC_ALIAS,
            { keyStore.containsAlias(DEVICE_HMAC_ALIAS) },
            { keyStore.getKey(DEVICE_HMAC_ALIAS, null) as? SecretKey },
            ::generateHmacKey,
        )
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(key)
        return mac.doFinal(data)
    }

    private fun generateHmacKey(): SecretKey {
        fun spec(strongBox: Boolean): KeyGenParameterSpec {
            val b = KeyGenParameterSpec.Builder(DEVICE_HMAC_ALIAS, KeyProperties.PURPOSE_SIGN)
                .setDigests(KeyProperties.DIGEST_SHA256)
            if (strongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) b.setIsStrongBoxBacked(true)
            return b.build()
        }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, ANDROID_KEYSTORE)
        return try {
            gen.init(spec(strongBox = true))
            gen.generateKey()
        } catch (e: Exception) {
            // No StrongBox chip (StrongBoxUnavailableException) or it refused
            // the key: the TEE-backed keystore is still hardware-isolated.
            gen.init(spec(strongBox = false))
            gen.generateKey()
        }
    }
}
