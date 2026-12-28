package com.videotrimmer.local

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.concurrent.Executors

/**
 * Channel `app.media/out`: decrypted copies the user exports, written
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
 * Several items go into one folder the user picks ("pickFolder"). There the
 * lasting permission is for the folder: Android allows an app only so many
 * of them, and one export can be hundreds of files. The vault says when
 * none of its copies is left in a folder ("releaseFolder").
 *
 * `file://` destinations are accepted only so device tests can run without
 * the picker.
 */
class ExportWriter(private val activity: Activity) {
    companion object {
        const val REQUEST_CREATE = 0x5603
        const val REQUEST_FOLDER = 0x5605

        /** Keeps a file's name as it is: for any other type, Android's storage may add an ending. */
        private const val ANY_TYPE = "application/octet-stream"

        /** Onto the storage this often: a flush can't be stopped, and one of a whole large file takes seconds. */
        private const val SYNC_EVERY = 8L * 1024 * 1024
    }

    /** What was handed over for a copy that is checked at its end ("closeChecked"). */
    private class Tally {
        val hash: MessageDigest = MessageDigest.getInstance("SHA-256")
        var size = 0L
        var synced = 0L
    }

    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private var pending: MethodChannel.Result? = null
    private val open = HashMap<Int, OutputStream>()
    private val tallies = HashMap<Int, Tally>()
    private var next = 1

    /** Set to end the reading back of a copy at once: its worker is busy with it. */
    @Volatile private var stopCheck = false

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
            "pickFolder" -> {
                pending?.success(null)
                pending = result
                try {
                    val i = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                    val at = call.argument<String>("initial")
                    if (at != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        i.putExtra(DocumentsContract.EXTRA_INITIAL_URI, Uri.parse(at))
                    }
                    @Suppress("DEPRECATION")
                    activity.startActivityForResult(i, REQUEST_FOLDER)
                } catch (e: Exception) {
                    pending = null
                    result.error("export", "no folder picker", null)
                }
            }
            "names" -> background(result) { names(Uri.parse(call.argument<String>("folder")!!)) }
            "createIn" -> background(result) {
                val made = createIn(Uri.parse(call.argument<String>("folder")!!), call.argument<String>("name")!!)
                mapOf("uri" to made.toString(), "name" to (nameOf(made) ?: call.argument<String>("name")!!))
            }
            "releaseFolder" -> background(result) {
                val uri = Uri.parse(call.argument<String>("folder")!!)
                if (uri.scheme != "file") release(uri)
                true
            }
            // Whether the lasting permission is held (tests). What came with
            // the picker's answer lasts until the app is closed besides.
            "holdsFolder" -> background(result) {
                activity.contentResolver.persistedUriPermissions.any { it.uri == Uri.parse(call.argument<String>("folder")!!) }
            }
            // Not on the worker: that is where the check is running.
            "stopCheck" -> {
                stopCheck = true
                result.success(true)
            }
            "open" -> background(result) {
                stopCheck = false
                val uri = Uri.parse(call.argument<String>("uri")!!)
                val out = if (uri.scheme == "file") {
                    FileOutputStream(File(uri.path!!))
                } else {
                    activity.contentResolver.openOutputStream(uri, "wt") ?: throw IllegalStateException("can't write there")
                }
                synchronized(open) {
                    (next++).also {
                        open[it] = out
                        if (call.argument<Boolean>("tally") == true) tallies[it] = Tally()
                    }
                }
            }
            "write" -> background(result) {
                val out = synchronized(open) { open[call.argument<Int>("handle")!!] } ?: throw IllegalStateException("not open")
                val data = call.argument<ByteArray>("data")!!
                val tally = synchronized(open) { tallies[call.argument<Int>("handle")!!] }
                tally?.hash?.update(data)
                out.write(data)
                if (tally != null) {
                    tally.size += data.size
                    if (tally.size - tally.synced >= SYNC_EVERY) {
                        tally.synced = tally.size
                        (out as? FileOutputStream)?.fd?.sync()
                    }
                }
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
            // Completes a copy opened with "tally", then reads it back: true
            // if it has the size and the hash of what was handed over.
            "closeChecked" -> background(result) {
                val h = call.argument<Int>("handle")!!
                val (out, tally) = synchronized(open) { open.remove(h) to tallies.remove(h) }
                checkNotNull(out) { "not open" }
                checkNotNull(tally) { "not tallied" }
                out.use {
                    it.flush()
                    if (it is FileOutputStream) it.fd.sync()
                }
                same(Uri.parse(call.argument<String>("uri")!!), tally)
            }
            // A copy that didn't finish (the vault locked, or it failed):
            // closed and deleted, and the permission given back.
            "discard" -> background(result) {
                val h = call.argument<Int>("handle")
                if (h != null) {
                    try {
                        synchronized(open) {
                            tallies.remove(h)
                            open.remove(h)
                        }?.close()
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
        if (requestCode != REQUEST_CREATE && requestCode != REQUEST_FOLDER) return false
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

    /** Whether the document at [uri], read back, is what [t] counted. */
    private fun same(uri: Uri, t: Tally): Boolean {
        val hash = MessageDigest.getInstance("SHA-256")
        var size = 0L
        val inp = if (uri.scheme == "file") {
            FileInputStream(File(uri.path!!))
        } else {
            activity.contentResolver.openInputStream(uri) ?: throw IllegalStateException("can't be read back")
        }
        inp.use {
            val buf = ByteArray(256 * 1024)
            while (true) {
                check(!stopCheck) { "stopped" }
                val n = it.read(buf)
                if (n < 0) break
                hash.update(buf, 0, n)
                size += n
            }
            buf.fill(0)
        }
        return size == t.size && MessageDigest.isEqual(hash.digest(), t.hash.digest())
    }

    /** The names of what is in a picked folder. */
    private fun names(folder: Uri): List<String> {
        if (folder.scheme == "file") return File(folder.path!!).list()?.toList() ?: emptyList()
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(folder, DocumentsContract.getTreeDocumentId(folder))
        val out = ArrayList<String>()
        activity.contentResolver.query(children, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)?.use { c ->
            while (c.moveToNext()) c.getString(0)?.let { out.add(it) }
        }
        return out
    }

    /** A new, empty document in a picked folder; never one that is there already. */
    private fun createIn(folder: Uri, name: String): Uri {
        if (folder.scheme == "file") {
            val f = File(folder.path!!, name)
            check(f.createNewFile()) { "already there" }
            return Uri.fromFile(f)
        }
        val parent = DocumentsContract.buildDocumentUriUsingTree(folder, DocumentsContract.getTreeDocumentId(folder))
        return DocumentsContract.createDocument(activity.contentResolver, parent, ANY_TYPE, name)
            ?: throw IllegalStateException("can't write there")
    }

    private fun nameOf(uri: Uri): String? {
        if (uri.scheme == "file") return File(uri.path!!).name
        return try {
            activity.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null }
        } catch (_: Exception) {
            null
        }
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
