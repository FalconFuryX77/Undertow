package com.example.gesture_unlock

import android.Manifest
import android.app.Activity
import android.content.ContentUris
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.Settings
import android.util.Size
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

/**
 * The cover gallery (channel `app.trim/gallery`): the phone's photos and
 * videos from MediaStore, newest first; thumbnails and upright pictures;
 * share; delete with Android's own confirmation (Android 11+); photos from
 * the cover's camera saved to DCIM/Camera; the launcher skins ([Skins]).
 *
 * Access is asked for with Android's own prompt: READ_MEDIA_IMAGES and
 * READ_MEDIA_VIDEO (Android 13+, with "only the ones I pick" on 14+), or
 * storage access before that.
 */
class Gallery(private val activity: Activity) {
    companion object {
        const val REQUEST_ACCESS = 0x7102
        const val REQUEST_DELETE = 0x7103
    }

    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val thumbs = Executors.newFixedThreadPool(3)
    private var pendingAccess: MethodChannel.Result? = null
    private var pendingDelete: MethodChannel.Result? = null
    private var deleteQueue: ArrayDeque<Uri> = ArrayDeque()
    private var deletedAny = false

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "access" -> result.success(access(afterAsking = false))
            "askAccess" -> askAccess(result)
            "openSettings" -> {
                try {
                    activity.startActivity(
                        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", activity.packageName, null)),
                    )
                } catch (_: Exception) {
                }
                result.success(true)
            }
            "page" -> run(worker, result) { page(call.argument<Int>("offset") ?: 0, call.argument<Int>("limit") ?: 200) }
            "thumb" -> run(thumbs, result) {
                thumb(Uri.parse(call.argument<String>("uri")!!), (call.argument<Number>("id") ?: 0).toLong(),
                    call.argument<Boolean>("video") == true, call.argument<Int>("size") ?: 256)
            }
            "image" -> run(worker, result) { image(Uri.parse(call.argument<String>("uri")!!), call.argument<Int>("maxSide") ?: 2560) }
            "share" -> {
                share(call.argument<List<String>>("uris").orEmpty(), call.argument<List<String>>("mimes").orEmpty())
                result.success(true)
            }
            "delete" -> delete(call.argument<List<String>>("uris").orEmpty().map(Uri::parse), result)
            "systemConfirmsDelete" -> result.success(Build.VERSION.SDK_INT >= 30)
            "savePhoto" -> run(worker, result) { savePhoto(call.argument<ByteArray>("data")!!) }
            "skin" -> result.success(mapOf("current" to Skins.current(activity), "pending" to Skins.pending(activity)))
            "chooseSkin" -> {
                Skins.choose(activity, call.argument<String>("id")!!)
                result.success(true)
            }
            "skinIcon" -> run(thumbs, result) { Skins.icon(activity, call.argument<String>("id")!!, call.argument<Int>("size") ?: 144) }
            "applySkin" -> {
                Skins.applyPending(activity)
                result.success(Skins.current(activity))
            }
            else -> result.notImplemented()
        }
    }

    private fun run(pool: java.util.concurrent.Executor, result: MethodChannel.Result, block: () -> Any?) {
        pool.execute {
            try {
                val v = block()
                main.post { result.success(v) }
            } catch (e: Throwable) {
                main.post { result.error("gallery", e.message ?: e.toString(), null) }
            }
        }
    }

    // ─── Access ────────────────────────────────────────────────────

    private fun wanted(): Array<String> = when {
        Build.VERSION.SDK_INT >= 34 -> arrayOf(
            Manifest.permission.READ_MEDIA_IMAGES,
            Manifest.permission.READ_MEDIA_VIDEO,
            Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
        )
        Build.VERSION.SDK_INT >= 33 -> arrayOf(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO)
        Build.VERSION.SDK_INT >= 29 -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
        else -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE)
    }

    private fun granted(p: String) = activity.checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED

    private fun access(afterAsking: Boolean): String {
        if (Build.VERSION.SDK_INT >= 33) {
            if (granted(Manifest.permission.READ_MEDIA_IMAGES) && granted(Manifest.permission.READ_MEDIA_VIDEO)) return "all"
            if (Build.VERSION.SDK_INT >= 34 && granted(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)) return "some"
            if (afterAsking && !activity.shouldShowRequestPermissionRationale(Manifest.permission.READ_MEDIA_IMAGES)) return "blocked"
            return "none"
        }
        if (granted(Manifest.permission.READ_EXTERNAL_STORAGE)) return "all"
        if (afterAsking && !activity.shouldShowRequestPermissionRationale(Manifest.permission.READ_EXTERNAL_STORAGE)) return "blocked"
        return "none"
    }

    private fun askAccess(result: MethodChannel.Result) {
        val now = access(afterAsking = false)
        if (now == "all") {
            result.success(now)
            return
        }
        pendingAccess?.success(access(afterAsking = false))
        pendingAccess = result
        activity.requestPermissions(wanted(), REQUEST_ACCESS)
    }

    fun onRequestPermissionsResult(requestCode: Int): Boolean {
        if (requestCode != REQUEST_ACCESS) return false
        val r = pendingAccess ?: return true
        pendingAccess = null
        r.success(access(afterAsking = true))
        return true
    }

    // ─── Listing ───────────────────────────────────────────────────

    private fun page(offset: Int, limit: Int): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        val files = MediaStore.Files.getContentUri("external")
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val videos = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        val cols = arrayOf(
            MediaStore.Files.FileColumns._ID,
            MediaStore.Files.FileColumns.MEDIA_TYPE,
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.MIME_TYPE,
            MediaStore.MediaColumns.DATE_ADDED,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.WIDTH,
            MediaStore.MediaColumns.HEIGHT,
            MediaStore.Video.VideoColumns.DURATION,
        )
        val selection = "${MediaStore.Files.FileColumns.MEDIA_TYPE} IN (?, ?)"
        val args = arrayOf(
            MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE.toString(),
            MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO.toString(),
        )
        val sort = "${MediaStore.MediaColumns.DATE_ADDED} DESC, ${MediaStore.Files.FileColumns._ID} DESC"
        activity.contentResolver.query(files, cols, selection, args, sort)?.use { c ->
            if (!c.moveToPosition(offset)) return out
            do {
                val id = c.getLong(0)
                val video = c.getInt(1) == MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO
                out.add(
                    mapOf(
                        "id" to id,
                        "uri" to ContentUris.withAppendedId(if (video) videos else images, id).toString(),
                        "video" to video,
                        "name" to c.getString(2),
                        "mime" to c.getString(3),
                        "added" to c.getLong(4) * 1000,
                        "size" to c.getLong(5),
                        "width" to c.getInt(6),
                        "height" to c.getInt(7),
                        "durationMs" to (if (video) c.getLong(8) else 0L),
                    ),
                )
            } while (out.size < limit && c.moveToNext())
        }
        return out
    }

    // ─── Pictures ──────────────────────────────────────────────────

    private fun jpeg(bmp: Bitmap, quality: Int): ByteArray {
        val out = ByteArrayOutputStream()
        bmp.compress(Bitmap.CompressFormat.JPEG, quality, out)
        return out.toByteArray()
    }

    private fun thumb(uri: Uri, id: Long, video: Boolean, size: Int): ByteArray? {
        val bmp: Bitmap? = if (Build.VERSION.SDK_INT >= 29) {
            try {
                activity.contentResolver.loadThumbnail(uri, Size(size, size), null)
            } catch (_: Exception) {
                null
            }
        } else {
            @Suppress("DEPRECATION")
            if (video) {
                MediaStore.Video.Thumbnails.getThumbnail(activity.contentResolver, id, MediaStore.Video.Thumbnails.MINI_KIND, null)
            } else {
                MediaStore.Images.Thumbnails.getThumbnail(activity.contentResolver, id, MediaStore.Images.Thumbnails.MINI_KIND, null)
            }
        }
        bmp ?: return null
        return try {
            jpeg(bmp, 80)
        } finally {
            bmp.recycle()
        }
    }

    /** Upright, at most [maxSide] pixels a side. */
    private fun image(uri: Uri, maxSide: Int): ByteArray? {
        val bmp: Bitmap = if (Build.VERSION.SDK_INT >= 28) {
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(activity.contentResolver, uri)) { d, info, _ ->
                d.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                val w = info.size.width
                val h = info.size.height
                val scale = maxSide.toDouble() / maxOf(w, h)
                if (scale < 1) d.setTargetSize(maxOf(1, (w * scale).toInt()), maxOf(1, (h * scale).toInt()))
            }
        } else {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            activity.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
            var sample = 1
            while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= maxSide) sample *= 2
            val raw = activity.contentResolver.openInputStream(uri)?.use {
                BitmapFactory.decodeStream(it, null, BitmapFactory.Options().apply { inSampleSize = sample })
            } ?: return null
            val turn = activity.contentResolver.openInputStream(uri)?.use {
                when (android.media.ExifInterface(it).getAttributeInt(android.media.ExifInterface.TAG_ORIENTATION, 1)) {
                    android.media.ExifInterface.ORIENTATION_ROTATE_90 -> 90f
                    android.media.ExifInterface.ORIENTATION_ROTATE_180 -> 180f
                    android.media.ExifInterface.ORIENTATION_ROTATE_270 -> 270f
                    else -> 0f
                }
            } ?: 0f
            if (turn == 0f) raw else Bitmap.createBitmap(raw, 0, 0, raw.width, raw.height, Matrix().apply { postRotate(turn) }, true)
        }
        return try {
            jpeg(bmp, 90)
        } finally {
            bmp.recycle()
        }
    }

    // ─── Share and delete ──────────────────────────────────────────

    private fun share(uris: List<String>, mimes: List<String>) {
        if (uris.isEmpty()) return
        val type = when {
            mimes.isNotEmpty() && mimes.all { it.startsWith("image/") } -> "image/*"
            mimes.isNotEmpty() && mimes.all { it.startsWith("video/") } -> "video/*"
            else -> "*/*"
        }
        val send = if (uris.size == 1) {
            Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, Uri.parse(uris[0]))
        } else {
            Intent(Intent.ACTION_SEND_MULTIPLE).putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(uris.map(Uri::parse)))
        }.setType(type).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        try {
            activity.startActivity(Intent.createChooser(send, null))
        } catch (_: Exception) {
        }
    }

    private fun delete(uris: List<Uri>, result: MethodChannel.Result) {
        if (uris.isEmpty()) {
            result.success(false)
            return
        }
        pendingDelete?.success(false)
        pendingDelete = result
        if (Build.VERSION.SDK_INT >= 30) {
            try {
                val req = MediaStore.createDeleteRequest(activity.contentResolver, uris)
                @Suppress("DEPRECATION")
                activity.startIntentSenderForResult(req.intentSender, REQUEST_DELETE, null, 0, 0, 0)
            } catch (_: Exception) {
                finishDelete(false)
            }
            return
        }
        deleteQueue = ArrayDeque(uris)
        deletedAny = false
        deleteNext()
    }

    /** Before Android 11: one at a time; Android 10 asks for files of other apps. */
    private fun deleteNext() {
        while (deleteQueue.isNotEmpty()) {
            val u = deleteQueue.first()
            try {
                if (activity.contentResolver.delete(u, null, null) > 0) deletedAny = true
                deleteQueue.removeFirst()
            } catch (e: SecurityException) {
                if (Build.VERSION.SDK_INT >= 29 && e is android.app.RecoverableSecurityException) {
                    try {
                        @Suppress("DEPRECATION")
                        activity.startIntentSenderForResult(e.userAction.actionIntent.intentSender, REQUEST_DELETE, null, 0, 0, 0)
                        return
                    } catch (_: Exception) {
                    }
                }
                deleteQueue.removeFirst()
            }
        }
        finishDelete(deletedAny)
    }

    private fun finishDelete(done: Boolean) {
        val r = pendingDelete ?: return
        pendingDelete = null
        deleteQueue.clear()
        r.success(done)
    }

    fun onActivityResult(requestCode: Int, resultCode: Int): Boolean {
        if (requestCode != REQUEST_DELETE) return false
        if (Build.VERSION.SDK_INT >= 30) {
            finishDelete(resultCode == Activity.RESULT_OK)
        } else if (resultCode == Activity.RESULT_OK) {
            deleteNext()
        } else {
            finishDelete(deletedAny)
        }
        return true
    }

    // ─── The cover's camera ────────────────────────────────────────

    /** A new item in DCIM/Camera: its uri, and on Android 9 and older the file. */
    fun newCameraItem(video: Boolean): Pair<Uri, File?> {
        val stamp = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
        val name = if (video) "VID_$stamp.mp4" else "IMG_$stamp.jpg"
        val mime = if (video) "video/mp4" else "image/jpeg"
        val resolver = activity.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
        }
        val collection = if (video) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        if (Build.VERSION.SDK_INT >= 29) {
            values.put(MediaStore.MediaColumns.RELATIVE_PATH, "DCIM/Camera")
            values.put(MediaStore.MediaColumns.IS_PENDING, 1)
            return (resolver.insert(collection, values) ?: throw IllegalStateException("can't save")) to null
        }
        @Suppress("DEPRECATION")
        val dir = File(android.os.Environment.getExternalStoragePublicDirectory(android.os.Environment.DIRECTORY_DCIM), "Camera")
        dir.mkdirs()
        val f = File(dir, name)
        @Suppress("DEPRECATION")
        values.put(MediaStore.MediaColumns.DATA, f.absolutePath)
        return (resolver.insert(collection, values) ?: throw IllegalStateException("can't save")) to f
    }

    fun publish(uri: Uri) {
        if (Build.VERSION.SDK_INT >= 29) {
            activity.contentResolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
        }
    }

    private fun savePhoto(data: ByteArray): String {
        val (uri, _) = newCameraItem(video = false)
        try {
            activity.contentResolver.openOutputStream(uri)!!.use { it.write(data) }
            publish(uri)
        } catch (e: Throwable) {
            activity.contentResolver.delete(uri, null, null)
            throw e
        }
        return uri.toString()
    }
}
