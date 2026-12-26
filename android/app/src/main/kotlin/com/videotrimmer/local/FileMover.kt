package com.videotrimmer.local

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

/**
 * Channel `app.media/copy`: copies the (encrypted) vault file to and from a
 * place the user picks with Android's document picker, for moving a vault
 * to another phone or app. Streams in 1 MiB blocks, so any size works, and
 * reports progress for a progress bar.
 */
class FileMover(private val activity: Activity) {
    companion object {
        const val REQUEST_CREATE = 0x5601
        const val REQUEST_OPEN = 0x5602
    }

    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private var pending: MethodChannel.Result? = null
    private val done = AtomicLong(0)
    private val total = AtomicLong(0)

    /** Parts of a move being written (Stage 4e), by handle. */
    private val parts = HashMap<Int, java.io.OutputStream>()
    private var nextPart = 1

    /** Set when the vault locks during a copy out: the copy stops at its next block. */
    private val cancelled = java.util.concurrent.atomic.AtomicBoolean(false)

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "create" -> pick(result, REQUEST_CREATE) {
                Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                    .setType("application/octet-stream")
                    .putExtra(Intent.EXTRA_TITLE, call.argument<String>("name") ?: "file.bin")
            }
            "open" -> pick(result, REQUEST_OPEN) {
                Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
            }
            "copyOut" -> {
                // Here, in call order, not on the worker: a "cancel" sent
                // right after this call must not be undone by it.
                cancelled.set(false)
                background(result) { copyOutCall(call) }
            }
            "copyIn" -> background(result) {
                copyIn(Uri.parse(call.argument<String>("uri")!!), File(call.argument<String>("path")!!))
                true
            }
            // The vault is locking: stop a copy out now rather than at its end.
            "cancel" -> {
                cancelled.set(true)
                result.success(true)
            }
            "progress" -> result.success(mapOf("done" to done.get(), "total" to total.get()))
            // Stage 4e: a vault spread over storage pieces moves in parts,
            // each a document the user picked, written here as Dart reads
            // the vault through its pieces (none over the cap).
            "openOut" -> background(result) {
                val uri = Uri.parse(call.argument<String>("uri")!!)
                val out = if (uri.scheme == "file") {
                    FileOutputStream(File(uri.path!!))
                } else {
                    activity.contentResolver.openOutputStream(uri, "wt") ?: throw IllegalStateException("can't write there")
                }
                synchronized(parts) { (nextPart++).also { parts[it] = out } }
            }
            "writeOut" -> background(result) {
                val out = synchronized(parts) { parts[call.argument<Int>("handle")!!] } ?: throw IllegalStateException("not open")
                val data = call.argument<ByteArray>("data")!!
                out.write(data)
                data.fill(0)
                true
            }
            "closeOut" -> background(result) {
                val out = synchronized(parts) { parts.remove(call.argument<Int>("handle")!!) } ?: throw IllegalStateException("not open")
                out.flush()
                if (out is FileOutputStream) out.fd.sync()
                out.close()
                true
            }
            // A part of a move that failed: closed and deleted.
            "discardOut" -> background(result) {
                call.argument<Int>("handle")?.let { h ->
                    try {
                        synchronized(parts) { parts.remove(h) }?.close()
                    } catch (_: Exception) {
                    }
                }
                val uri = Uri.parse(call.argument<String>("uri")!!)
                try {
                    if (uri.scheme == "file") {
                        File(uri.path!!).delete()
                    } else {
                        android.provider.DocumentsContract.deleteDocument(activity.contentResolver, uri)
                    }
                } catch (_: Exception) {
                    false
                }
            }
            "delete" -> background(result) {
                try {
                    android.provider.DocumentsContract.deleteDocument(activity.contentResolver, Uri.parse(call.argument<String>("uri")!!))
                } catch (_: Exception) {
                    false
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun pick(result: MethodChannel.Result, code: Int, intent: () -> Intent) {
        pending?.success(null)
        pending = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent(), code)
        } catch (e: Exception) {
            pending = null
            result.error("move", "no document picker", null)
        }
    }

    /** From MainActivity.onActivityResult. True if it was ours. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CREATE && requestCode != REQUEST_OPEN) return false
        val r = pending ?: return true
        pending = null
        r.success(if (resultCode == Activity.RESULT_OK) data?.data?.toString() else null)
        return true
    }

    private fun background(result: MethodChannel.Result, block: () -> Any?) {
        worker.execute {
            try {
                val v = block()
                main.post { result.success(v) }
            } catch (e: Throwable) {
                main.post { result.error("move", e.message ?: e.toString(), null) }
            }
        }
    }

    private fun copyOutCall(call: MethodCall): Boolean {
        copyOut(
            File(call.argument<String>("path")!!),
            Uri.parse(call.argument<String>("uri")!!),
            call.argument<Int>("patchOffset") ?: -1,
            call.argument<ByteArray>("patch") ?: ByteArray(0),
        )
        return true
    }

    private fun copyOut(src: File, dest: Uri, patchOffset: Int, patch: ByteArray) {
        val size = src.length()
        done.set(0)
        total.set(size)
        val out = activity.contentResolver.openOutputStream(dest, "wt") ?: throw IllegalStateException("can't write there")
        try {
            copyOutTo(out, src, patchOffset, patch)
            if (done.get() != size) throw IllegalStateException("the copy is incomplete")
        } catch (e: Throwable) {
            // Half a copy is of no use (and its transfer code is never
            // shown): don't leave it where the user put it.
            try {
                if (dest.scheme == "file") {
                    // Only the device test writes to a plain file.
                    dest.path?.let { File(it).delete() }
                } else {
                    android.provider.DocumentsContract.deleteDocument(activity.contentResolver, dest)
                }
            } catch (_: Exception) {
            }
            throw e
        } finally {
            patch.fill(0)
        }
    }

    private fun copyOutTo(out: java.io.OutputStream, src: File, patchOffset: Int, patch: ByteArray) {
        out.use { o ->
            FileInputStream(src).use { inp ->
                val buf = ByteArray(1 shl 20)
                var pos = 0L
                while (true) {
                    if (cancelled.get()) throw IllegalStateException(Tx.cancelledTheVaultWasLocked)
                    val n = inp.read(buf)
                    if (n < 0) break
                    // Put the patch in the copy only, where it falls in this block.
                    if (patchOffset >= 0) {
                        val from = maxOf(pos, patchOffset.toLong())
                        val to = minOf(pos + n, patchOffset.toLong() + patch.size)
                        for (k in from until to) buf[(k - pos).toInt()] = patch[(k - patchOffset).toInt()]
                    }
                    o.write(buf, 0, n)
                    pos += n
                    done.set(pos)
                }
                buf.fill(0)
            }
            o.flush()
        }
    }

    private fun copyIn(src: Uri, dest: File) {
        done.set(0)
        total.set(try {
            activity.contentResolver.openFileDescriptor(src, "r")?.use { it.statSize } ?: -1
        } catch (_: Exception) {
            -1
        })
        dest.parentFile?.mkdirs()
        val inp = activity.contentResolver.openInputStream(src) ?: throw IllegalStateException("can't read that file")
        inp.use { i ->
            FileOutputStream(dest).use { o ->
                val buf = ByteArray(1 shl 20)
                var pos = 0L
                while (true) {
                    val n = i.read(buf)
                    if (n < 0) break
                    o.write(buf, 0, n)
                    pos += n
                    done.set(pos)
                }
                o.fd.sync()
            }
        }
    }
}
