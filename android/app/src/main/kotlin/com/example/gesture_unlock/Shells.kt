package com.example.gesture_unlock

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.FileOutputStream
import java.nio.channels.FileChannel

/**
 * The storage shells (docs/SHELLS_DESIGN.md §6): finding them, opening
 * their file for the vault, installing them through Android's installer,
 * and wiping them for the eraser.
 *
 * A shell counts only if it is installed **and** signed with this app's
 * key, and its provider belongs to it: an app installed under a shell's
 * name by anyone else is treated as missing.
 */
class Shells(private val ctx: Context) {
    companion object {
        /** In shell-number order; the same list as android/shell/build.gradle.kts and shell_apps.dart. */
        val SUFFIXES = listOf("fx", "codecs", "filters", "fonts", "stickers", "transitions", "music", "titles", "overlays", "presets")

        private const val ACTION_INSTALLED = "pack.store.INSTALLED"
    }

    fun packageOf(slot: Int) = "${ctx.packageName}.${SUFFIXES[slot]}"

    private fun authority(slot: Int) = "${packageOf(slot)}.store"

    /** Installed, signed with our key, and its provider is its own. */
    fun usable(slot: Int): Boolean {
        val pm = ctx.packageManager
        val pkg = packageOf(slot)
        return try {
            pm.getPackageInfo(pkg, 0)
            if (pm.checkSignatures(ctx.packageName, pkg) != PackageManager.SIGNATURE_MATCH) return false
            pm.resolveContentProvider(authority(slot), 0)?.packageName == pkg
        } catch (_: PackageManager.NameNotFoundException) {
            false
        }
    }

    fun installed(): List<Int> = SUFFIXES.indices.filter { usable(it) }

    /** The shell's file, read-write (made empty if new); null if the shell can't be used. */
    fun open(slot: Int): ParcelFileDescriptor? {
        if (!usable(slot)) return null
        return ctx.contentResolver.openFileDescriptor(Uri.parse("content://${authority(slot)}/piece"), "rw")
    }

    /**
     * Every usable shell (for the eraser), each as a channel on its file.
     * A shell that fails to open is skipped: it is not ours, or not there.
     */
    fun eraseHandles(): List<Eraser.ShellFile> = SUFFIXES.indices.filter { usable(it) }.map { slot ->
        object : Eraser.ShellFile {
            override val name = packageOf(slot)
            override fun <T> use(block: (FileChannel) -> T): T {
                val pfd = open(slot) ?: throw java.io.FileNotFoundException(name)
                pfd.use { p -> FileOutputStream(p.fileDescriptor).use { return block(it.channel) } }
            }
        }
    }

    // ─── Installing (one tap each, in Android's own dialog) ──────────

    private var pending: MethodChannel.Result? = null
    private var receiver: BroadcastReceiver? = null

    fun handle(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "installed" -> result.success(installed())
            "open" -> {
                // The descriptor is handed to Dart as a number it owns (and
                // closes): dart:ffi reads and writes it directly.
                Thread {
                    try {
                        val pfd = open(call.argument<Int>("slot")!!)
                        val fd = pfd?.detachFd() ?: -1
                        activity.runOnUiThread { result.success(fd) }
                    } catch (e: Exception) {
                        activity.runOnUiThread { result.success(-1) }
                    }
                }.start()
            }
            "canInstall" -> result.success(
                Build.VERSION.SDK_INT < Build.VERSION_CODES.O || ctx.packageManager.canRequestPackageInstalls(),
            )
            "allowInstalls" -> {
                // Android's own switch for this app ("Install unknown apps").
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    activity.startActivity(
                        Intent(android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${ctx.packageName}")),
                    )
                }
                result.success(null)
            }
            "install" -> install(activity, call.argument<Int>("slot")!!, result)
            else -> result.notImplemented()
        }
    }

    /**
     * Hands the bundled APK of shell [slot] to Android's installer. Android
     * asks the user (one tap); the result is "installed", "cancelled" or
     * "failed: …".
     */
    private fun install(activity: Activity, slot: Int, result: MethodChannel.Result) {
        if (pending != null) {
            result.error("busy", "an install is already waiting", null)
            return
        }
        pending = result
        try {
            val pi = ctx.packageManager.packageInstaller
            val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
            params.setAppPackageName(packageOf(slot))
            val id = pi.createSession(params)
            pi.openSession(id).use { s ->
                ctx.assets.open(Tx.shellsSXApk(slot)).use { input ->
                    s.openWrite(Tx.shellApk, 0, -1).use { out ->
                        input.copyTo(out)
                        s.fsync(out)
                    }
                }
                val r = object : BroadcastReceiver() {
                    override fun onReceive(c: Context, i: Intent) {
                        when (val st = i.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
                            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                                @Suppress("DEPRECATION")
                                val confirm = i.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
                                if (confirm != null) activity.startActivity(confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                            }
                            else -> finish(
                                when (st) {
                                    PackageInstaller.STATUS_SUCCESS -> "installed"
                                    PackageInstaller.STATUS_FAILURE_ABORTED -> "cancelled"
                                    else -> "failed: ${i.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)}"
                                },
                            )
                        }
                    }
                }
                receiver = r
                val filter = IntentFilter(ACTION_INSTALLED)
                if (Build.VERSION.SDK_INT >= 33) {
                    ctx.registerReceiver(r, filter, Context.RECEIVER_NOT_EXPORTED)
                } else {
                    ctx.registerReceiver(r, filter)
                }
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
                val status = PendingIntent.getBroadcast(ctx, slot, Intent(ACTION_INSTALLED).setPackage(ctx.packageName), flags)
                s.commit(status.intentSender)
            }
        } catch (e: Exception) {
            finish("failed: ${e.javaClass.simpleName}")
        }
    }

    private fun finish(outcome: String) {
        receiver?.let {
            try {
                ctx.unregisterReceiver(it)
            } catch (_: Exception) {
            }
        }
        receiver = null
        val r = pending
        pending = null
        r?.success(outcome)
    }
}
