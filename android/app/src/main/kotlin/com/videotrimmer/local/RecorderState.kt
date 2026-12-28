package com.videotrimmer.local

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.os.Binder
import android.os.Bundle
import android.os.Process
import java.io.File

/**
 * The hidden recorder's state, asked for from the app's main process.
 *
 * The recorder ([RecorderService], [HiddenCamera], [AssistTriggerActivity])
 * runs in a process of its own (":media" in the manifest), so that it keeps
 * working after the main process ends, which it does on every lock. That
 * process never holds a vault key: it is only ever given a vault's *public*
 * key. Its state lives in [RecorderService]'s fields there, which the main
 * process can't read directly; this provider, declared in the same process,
 * hands a copy across.
 *
 * Not exported: only this app can call it.
 */
class RecorderState : ContentProvider() {
    companion object {
        private const val STATUS = "status"

        private fun uri(ctx: Context): Uri = Uri.parse("content://${ctx.packageName}.state")

        /**
         * The recorder's state, from the recorder's process (started if it
         * isn't running: its fields are then at their defaults).
         */
        fun query(ctx: Context): Bundle = ctx.contentResolver.call(uri(ctx), STATUS, null, null) ?: Bundle()

        /** Staged files that are still being written, by absolute path. */
        fun activePaths(state: Bundle): Set<String> = state.getStringArrayList("active")?.toSet() ?: emptySet()

        /** The state as the Dart side reads it (see lib/recorder/vault_recorder.dart). */
        fun toStatusMap(state: Bundle): Map<String, Any?> = mapOf(
            "armed" to state.getBoolean("armed"),
            "recording" to state.getBoolean("recording"),
            "startedAt" to state.getLong("startedAt"),
            "error" to state.getString("error"),
            "triggers" to state.getInt("triggers"),
            "armedKey" to state.getString("armedKey"),
            "recordingKey" to state.getString("recordingKey"),
            "capture" to state.getBoolean("capture"),
            "video" to state.getBoolean("video"),
            "photos" to state.getInt("photos"),
        )

        /** In the recorder's process: what [query] returns. */
        internal fun snapshot(): Bundle = Bundle().apply {
            putBoolean("running", RecorderService.running)
            putBoolean("armed", RecorderService.armed)
            putBoolean("recording", RecorderService.recording)
            putLong("startedAt", RecorderService.startedAtMs)
            putString("error", RecorderService.lastError)
            putInt("triggers", RecorderService.triggers)
            putString("armedKey", RecorderService.armedKeyId)
            putString("recordingKey", RecorderService.recordingKeyId)
            putBoolean("capture", RecorderService.captureMode)
            putBoolean("video", RecorderService.video)
            putInt("photos", RecorderService.photos)
            putBoolean("assist", RecorderService.assistEnabled)
            putStringArrayList(
                "active",
                ArrayList(
                    (listOfNotNull(RecorderService.activeFile, HiddenCamera.activeFile) + HiddenCamera.videosInUse.files)
                        .map(File::getAbsolutePath),
                ),
            )
            putInt("pid", Process.myPid())
        }
    }

    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle? {
        // Not exported, so only this app's own processes get here; checked
        // again in case that ever changes.
        if (Binder.getCallingUid() != Process.myUid()) return null
        return if (method == STATUS) snapshot() else null
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
}
