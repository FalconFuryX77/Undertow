package com.example.gesture_unlock

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.OutputStream
import java.util.concurrent.Executors

/**
 * Channel `app.vault/export`: decrypted copies the user exports, written
 * where the user chooses with Android's "save as" picker (the storage
 * access framework), and deleted again from the vault's "What I exported"
 * list.
 *
 * The app keeps a lasting permission for each document it wrote
 * (takePersistableUriPermission), because the app's process ends at every
 * lock and a one-off permission would end with it: without it the copy
 * could not be deleted later. The permission is given back when the copy is
 * deleted. Android keeps the list of such permissions; it names documents
 * the user exported, like the documents themselves do.
 *
 * `file://` destinations are accepted only so device tests can run without
 * the picker.
 */
class ExportWriter(private val activity: Activity) {
    companion object {
        const val REQUEST_CREATE = 0x5603
    }

    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private var pending: MethodChannel.Result? = null
    private val open = HashMap<Int, OutputStream>()
    private var next = 1

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pick" -> {
                pending?.success(null)
                pending = result
                try {
                    @Suppress("DEPRECATION")
                    activity.startActivityForResult(
                        Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                            .setType(call.argument<String>("mime") ?: "application/octet-stream")
                            .putExtra(Intent.EXTRA_TITLE, call.argument<String>("name") ?: "file"),
                        REQUEST_CREATE,
                    )
                } catch (e: Exception) {
                    pending = null
                    result.error("export", "no document picker", null)
                }
            }
            "open" -> background(result) {
                val uri = Uri.parse(call.argument<String>("uri")!!)
                val out = if (uri.scheme == "file") {
                    FileOutputStream(File(uri.path!!))
                } else {
                    activity.contentResolver.openOutputStream(uri, "wt") ?: throw IllegalStateException("can't write there")
                }
                synchronized(open) { (next++).also { open[it] = out } }
            }
            "write" -> background(result) {
                val out = synchronized(open) { open[call.argument<Int>("handle")!!] } ?: throw IllegalStateException("not open")
                val data = call.argument<ByteArray>("data")!!
                out.write(data)
                data.fill(0)
                true
            }
            "close" -> background(result) {
                val out = synchronized(open) { open.remove(call.argument<Int>("handle")!!) } ?: throw IllegalStateException("not open")
                out.flush()
                if (out is FileOutputStream) out.fd.sync()
                out.close()
                true
            }
            // A copy that didn't finish (the vault locked, or it failed):
            // closed and deleted, and the permission given back.
            "discard" -> background(result) {
                val h = call.argument<Int>("handle")
                if (h != null) {
                    try {
                        synchronized(open) { open.remove(h) }?.close()
                    } catch (_: Exception) {
                    }
                }
                delete(Uri.parse(call.argument<String>("uri")!!)) == "deleted"
            }
            "delete" -> background(result) { delete(Uri.parse(call.argument<String>("uri")!!)) }
            "exists" -> background(result) { exists(Uri.parse(call.argument<String>("uri")!!)) }
            else -> result.notImplemented()
        }
    }

    /** From MainActivity.onActivityResult. True if it was ours. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CREATE) return false
        val r = pending ?: return true
        pending = null
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri != null) {
            try {
                val flags = data!!.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                activity.contentResolver.takePersistableUriPermission(uri, flags)
            } catch (_: Exception) {
                // Not offered by this provider: the copy can be deleted only
                // until the app's process ends (the list will say so later).
            }
        }
        r.success(uri?.toString())
        return true
    }

    /** "deleted", "gone" (not there, or no longer reachable from here) or "failed". */
    private fun delete(uri: Uri): String {
        if (uri.scheme == "file") {
            val f = File(uri.path!!)
            return if (!f.exists()) "gone" else if (f.delete()) "deleted" else "failed"
        }
        val outcome = try {
            if (DocumentsContract.deleteDocument(activity.contentResolver, uri)) "deleted" else "failed"
        } catch (_: FileNotFoundException) {
            "gone"
        } catch (_: SecurityException) {
            "gone" // the permission is gone (or never lasted): out of reach
        } catch (e: Exception) {
            if (exists(uri)) "failed" else "gone"
        }
        if (outcome != "failed") release(uri)
        return outcome
    }

    private fun release(uri: Uri) {
        try {
            activity.contentResolver.releasePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        } catch (_: Exception) {
        }
    }

    private fun exists(uri: Uri): Boolean {
        if (uri.scheme == "file") return File(uri.path!!).exists()
        return try {
            activity.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { it.moveToFirst() } ?: false
        } catch (_: Exception) {
            false
        }
    }

    private fun background(result: MethodChannel.Result, block: () -> Any?) {
        worker.execute {
            try {
                val v = block()
                main.post { result.success(v) }
            } catch (e: Throwable) {
                main.post { result.error("export", e.message ?: e.toString(), null) }
            }
        }
    }
}
