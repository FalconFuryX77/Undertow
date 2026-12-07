package com.example.gesture_unlock

import android.accessibilityservice.AccessibilityServiceInfo
import android.app.KeyguardManager
import android.content.ComponentName
import android.content.Context
import android.content.pm.ApplicationInfo
import android.os.Build
import android.provider.Settings
import android.view.accessibility.AccessibilityManager
import android.view.inputmethod.InputMethodManager
import java.security.KeyStore

/**
 * What the "This phone" panel shows (lib/screens/phone_screen.dart). Read
 * from the system each time the panel opens; nothing is stored, nothing is
 * sent, and reading it changes nothing (the hardware key is never created
 * here).
 */
object PhoneInfo {
    fun read(ctx: Context, ks: KeyStore): Map<String, Any?> {
        val keyguard = ctx.getSystemService(KeyguardManager::class.java)
        return mapOf(
            "screenLock" to keyguard.isDeviceSecure,
            "keyLevel" to try {
                HardwareKey.level(ks)
            } catch (_: Exception) {
                "unknown"
            },
            // Set on keys made on Android 15 or later (see HardwareKey).
            Tx.unlockedonly to (Build.VERSION.SDK_INT >= 35),
            "accessibility" to accessibility(ctx),
            "keyboard" to keyboard(ctx),
            "release" to Build.VERSION.RELEASE,
            "sdk" to Build.VERSION.SDK_INT,
            "patch" to (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) Build.VERSION.SECURITY_PATCH else ""),
        )
    }

    /** Names of the accessibility services that are switched on. */
    private fun accessibility(ctx: Context): List<String> {
        val am = ctx.getSystemService(AccessibilityManager::class.java)
        val pm = ctx.packageManager
        val names = am.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK).map { info ->
            try {
                info.resolveInfo.loadLabel(pm).toString()
            } catch (_: Exception) {
                info.id ?: "?"
            }
        }.toMutableList()
        // Services the list above can't show (another app hidden from this
        // one by Android's package visibility rules) are still named here.
        val enabled = Settings.Secure.getString(ctx.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES) ?: ""
        val shown = am.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK).mapNotNull { it.id }.toSet()
        for (id in enabled.split(':').filter { it.isNotBlank() }) {
            val cn = ComponentName.unflattenFromString(id) ?: continue
            if (cn.flattenToShortString() !in shown && id !in shown) names.add(cn.packageName)
        }
        return names.distinct()
    }

    /** The keyboard in use: its name, and whether it came with the phone. */
    private fun keyboard(ctx: Context): Map<String, Any?> {
        val id = Settings.Secure.getString(ctx.contentResolver, Settings.Secure.DEFAULT_INPUT_METHOD) ?: return mapOf("name" to null)
        val cn = ComponentName.unflattenFromString(id)
        val imm = ctx.getSystemService(InputMethodManager::class.java)
        val info = imm.inputMethodList.firstOrNull { it.id == id || it.component == cn }
        val pm = ctx.packageManager
        val name = try {
            info?.loadLabel(pm)?.toString()
        } catch (_: Exception) {
            null
        } ?: cn?.packageName ?: id
        val system = try {
            val ai = info?.serviceInfo?.applicationInfo ?: pm.getApplicationInfo(cn!!.packageName, 0)
            (ai.flags and (ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP)) != 0
        } catch (_: Exception) {
            null // can't tell
        }
        return mapOf("name" to name, "system" to system, "package" to cn?.packageName)
    }
}
