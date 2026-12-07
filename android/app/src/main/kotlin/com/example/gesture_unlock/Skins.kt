package com.example.gesture_unlock

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager

/**
 * Skins: the name and icon the launcher shows for the app. Each is an
 * `activity-alias` of MainActivity in AndroidManifest.xml with its own label
 * and icon; exactly one is enabled. Only the launcher entry changes: the
 * app's own name (Settings, permission prompts) is the application label.
 *
 * A choice is kept as "pending" and applied when it is safe to: before
 * Flutter starts ([applyPending] from MainActivity.onCreate), or when the
 * app leaves the screen after a lock (MainActivity.onStop with the process
 * about to end). Switching the alias the app was started from while it is
 * open can make Android close it.
 */
object Skins {
    const val PKG = "com.example.gesture_unlock"

    /** Skin id → alias class name. The first is the manifest's default. */
    val ALIASES = linkedMapOf(
        "pictures" to "$PKG.Pictures",
        "album" to "$PKG.PhotoAlbum",
        "snapshots" to "$PKG.Snapshots",
        "camera" to "$PKG.MyCamera",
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
