package com.videotrimmer.local

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager

/**
 * Skins: the name and icon the launcher shows for the app. Each is an
 * `activity-alias` of MainActivity in AndroidManifest.xml with its own label
 * and icon; exactly one is enabled. Only the launcher entry changes: the
 * app's own name (Settings, permission prompts) is the application label.
 *
 * A choice is kept as "pending" and applied when it is safe to: when the
 * app has left the screen, the vault is locked and the process is about to
 * end (MainActivity: onStop after a lock, endProcess when the lock came
 * after). Switching the alias the app was started from while it is open can
 * make Android close it.
 */
object Skins {
    const val PKG = "com.videotrimmer.local"

    /**
     * Skin id → alias class name. The first is the manifest's default.
     * Written by tool/skins.py from lib/cover/skins.dart.
     */
    val ALIASES = linkedMapOf(
        "pictures" to "$PKG.Pictures",
        "album" to "$PKG.PhotoAlbum",
        "snapshots" to "$PKG.Snapshots",
        "camera" to "$PKG.MyCamera",
        "images" to "$PKG.Images",
        "pic_viewer" to "$PKG.PicViewer",
        "my_photos" to "$PKG.MyPhotos",
        "albums" to "$PKG.Albums",
        "big_album" to "$PKG.BigAlbum",
        "photo_files" to "$PKG.PhotoFiles",
        "photo_shelf" to "$PKG.PhotoShelf",
        "my_frames" to "$PKG.MyFrames",
        "picture_wall" to "$PKG.PictureWall",
        "media_view" to "$PKG.MediaView",
        "pics_and_clips" to "$PKG.PicsAndClips",
        "pocket_pics" to "$PKG.PocketPics",
        "film_slides" to "$PKG.FilmSlides",
        "pic_cards" to "$PKG.PicCards",
        "photo_view" to "$PKG.PhotoView",
        "old_photos" to "$PKG.OldPhotos",
        "photo_list" to "$PKG.PhotoList",
        "phone_pics" to "$PKG.PhonePics",
        "day_album" to "$PKG.DayAlbum",
        "pic_gallery" to "$PKG.PicGallery",
        "media_grid" to "$PKG.MediaGrid",
        "fast_pics" to "$PKG.FastPics",
        "paper_pics" to "$PKG.PaperPics",
        "rapid_cam" to "$PKG.RapidCam",
        "travel_cam" to "$PKG.TravelCam",
        "close_ups" to "$PKG.CloseUps",
        "photo_cam" to "$PKG.PhotoCam",
        "sunny_cam" to "$PKG.SunnyCam",
        "basic_cam" to "$PKG.BasicCam",
        "fun_photos" to "$PKG.FunPhotos",
        "old_camera" to "$PKG.OldCamera",
        "clip_album" to "$PKG.ClipAlbum",
        "video_shelf" to "$PKG.VideoShelf",
        "clip_cutter" to "$PKG.ClipCutter",
        "short_clips" to "$PKG.ShortClips",
        "home_clips" to "$PKG.HomeClips",
        "film_reel" to "$PKG.FilmReel",
        "video_snips" to "$PKG.VideoSnips",
    )
    const val DEFAULT = "pictures"
    private const val PREFS = "gallery_view"
    private const val KEY = "pending"

    /**
     * The changes that show [chosen]: enable it first, then disable every
     * other, so the launcher never has no entry for the app. Pure, for
     * SkinsTest.
     */
    fun plan(chosen: String): List<Pair<String, Boolean>> {
        val target = ALIASES[chosen] ?: throw IllegalArgumentException("no skin $chosen")
        return listOf(target to true) + ALIASES.values.filter { it != target }.map { it to false }
    }

    /**
     * Which skin shows, from the enabled states: [enabled] says, for an
     * alias, whether it is enabled now (the manifest default included).
     * Pure, for SkinsTest.
     */
    fun current(enabled: (String) -> Boolean): String =
        ALIASES.entries.firstOrNull { enabled(it.value) }?.key ?: DEFAULT

    fun current(ctx: Context): String {
        val pm = ctx.packageManager
        return current { alias -> isEnabled(pm, ctx.packageName, alias) }
    }

    private fun isEnabled(pm: PackageManager, pkg: String, alias: String): Boolean =
        when (pm.getComponentEnabledSetting(ComponentName(pkg, alias))) {
            PackageManager.COMPONENT_ENABLED_STATE_ENABLED -> true
            PackageManager.COMPONENT_ENABLED_STATE_DEFAULT -> alias == ALIASES[DEFAULT]
            else -> false
        }

    fun pending(ctx: Context): String? =
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY, null)?.takeIf { it in ALIASES }

    fun choose(ctx: Context, id: String) {
        require(id in ALIASES) { "no skin $id" }
        val prefs = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
        if (id == current(ctx)) prefs.remove(KEY) else prefs.putString(KEY, id)
        prefs.commit()
    }

    /** Shows the pending skin, if any. */
    fun applyPending(ctx: Context) {
        val id = pending(ctx) ?: return
        try {
            val pm = ctx.packageManager
            for ((alias, on) in plan(id)) {
                // With dozens of skins, only the two that change: the process may be about to end.
                if (isEnabled(pm, ctx.packageName, alias) == on) continue
                pm.setComponentEnabledSetting(
                    ComponentName(ctx.packageName, alias),
                    if (on) PackageManager.COMPONENT_ENABLED_STATE_ENABLED else PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                    PackageManager.DONT_KILL_APP,
                )
            }
        } finally {
            ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().remove(KEY).commit()
        }
    }

    /** The skin's launcher icon as Android draws it, as a PNG. */
    fun icon(ctx: Context, id: String, size: Int): ByteArray? {
        val alias = ALIASES[id] ?: return null
        return try {
            // Disabled aliases too (only one is enabled).
            val pm = ctx.packageManager
            @Suppress("DEPRECATION")
            val d = pm.getActivityInfo(ComponentName(ctx.packageName, alias), PackageManager.MATCH_DISABLED_COMPONENTS).loadIcon(pm)
            val bmp = android.graphics.Bitmap.createBitmap(size, size, android.graphics.Bitmap.Config.ARGB_8888)
            val canvas = android.graphics.Canvas(bmp)
            d.setBounds(0, 0, size, size)
            d.draw(canvas)
            val out = java.io.ByteArrayOutputStream()
            bmp.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, out)
            bmp.recycle()
            out.toByteArray()
        } catch (_: Exception) {
            null
        }
    }
}
