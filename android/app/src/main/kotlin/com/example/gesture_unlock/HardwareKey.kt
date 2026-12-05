package com.example.gesture_unlock

import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import java.security.KeyStore
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory

/**
 * The second hardware key, `db1`: what makes every PIN guess slow on the
 * phone itself (lib/vault/platform_keys.dart, DeviceBinding.chain).
 *
 * A guess runs a chain of HMAC-SHA256 operations under this key, each on
 * the output of the one before, so they can't run side by side, and each is
 * a separate operation inside the Keystore's secure hardware (TEE, or the
 * StrongBox chip). The key can't be exported, so the chain can't be run
 * anywhere but this phone, at the speed of this phone's hardware.
 *
 * - Android 15 and later: the key works only while the phone is unlocked
 *   (setUnlockedDeviceRequired). Not set on older versions: Android's own
 *   documentation lists bugs in Android 12 to 14 where removing the screen
 *   lock deleted such keys, and with this key goes every vault on the
 *   phone. Nothing that runs while the vault is locked uses this key (the
 *   upload queue has its own key, the hidden recorder holds only a public
 *   key).
 * - StrongBox where the phone has it, else the TEE. A StrongBox key that
 *   turns out too slow for a chain (one operation over [STRONGBOX_MAX_NANOS])
 *   is replaced by a TEE key at once, before anything depends on it.
 * - Never user-authentication-bound: that would be invalidated, by design,
 *   when the screen lock changes.
 */
object HardwareKey {
    const val ALIAS = "db1"

    /** A StrongBox operation slower than this makes the TEE the better place. */
    private const val STRONGBOX_MAX_NANOS = 250_000_000L

    private const val MAX_ROUNDS = 1_000_000

    /** The key; made only if there is none (see [KeyGuard]). */
    @Synchronized
    fun key(ks: KeyStore): SecretKey =
        KeyGuard.existingOrNew(ALIAS, { ks.containsAlias(ALIAS) }, { ks.getKey(ALIAS, null) as? SecretKey }) { create(ks) }

    private fun create(ks: KeyStore): SecretKey {
        val strong = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) generate(strongBox = true) else null
        } catch (_: Exception) {
            null // StrongBoxUnavailableException, or the chip refused the key
        }
        if (strong != null) {
            val ok = try {
                once(strong) // first use may include loading the key
                val t0 = System.nanoTime()
                once(strong)
                System.nanoTime() - t0 <= STRONGBOX_MAX_NANOS
            } catch (_: Exception) {
                false
            }
            if (ok) return strong
            // Brand new and never used for anything: safe to replace.
            ks.deleteEntry(ALIAS)
        }
        return generate(strongBox = false)
    }

    private fun generate(strongBox: Boolean): SecretKey {
        val b = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
            .setDigests(KeyProperties.DIGEST_SHA256)
        if (Build.VERSION.SDK_INT >= 35) b.setUnlockedDeviceRequired(true)
        if (strongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) b.setIsStrongBoxBacked(true)
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, "AndroidKeyStore")
        gen.init(b.build())
        return gen.generateKey()
    }

    private fun once(k: SecretKey): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(k)
        return mac.doFinal(ByteArray(32))
    }

    /** [rounds] HMACs in a row, each on the previous output. Wipes [data]. */
    fun chain(ks: KeyStore, data: ByteArray, rounds: Int): ByteArray {
        require(rounds in 1..MAX_ROUNDS) { "rounds" }
        val k = key(ks)
        val mac = Mac.getInstance("HmacSHA256")
        var x = data
        try {
            for (i in 0 until rounds) {
                mac.init(k)
                val y = mac.doFinal(x)
                if (x !== data) x.fill(0)
                x = y
            }
            return x
        } finally {
            data.fill(0)
        }
    }

    /** The average cost of one round, in nanoseconds, measured now. */
    fun measureRoundNanos(ks: KeyStore): Long {
        val k = key(ks)
        once(k) // warm up
        var n = 0
        val t0 = System.nanoTime()
        var elapsed = 0L
        var x = ByteArray(32)
        val mac = Mac.getInstance("HmacSHA256")
        while (n < 3 || (elapsed < 300_000_000L && n < 400)) {
            mac.init(k)
            x = mac.doFinal(x)
            n++
            elapsed = System.nanoTime() - t0
        }
        return maxOf(1L, elapsed / n)
    }

    /**
     * Where the key lives, for the "This phone" panel: "strongbox", "tee",
     * "software", "secure" (secure hardware of unknown kind) or "unknown";
     * "none" if it doesn't exist yet. Reading it never creates it.
     */
    fun level(ks: KeyStore): String {
        val k = ks.getKey(ALIAS, null) as? SecretKey ?: return "none"
        val info = SecretKeyFactory.getInstance(k.algorithm, "AndroidKeyStore").getKeySpec(k, KeyInfo::class.java) as KeyInfo
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            return when (info.securityLevel) {
                KeyProperties.SECURITY_LEVEL_STRONGBOX -> "strongbox"
                KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT -> "tee"
                KeyProperties.SECURITY_LEVEL_SOFTWARE -> "software"
                KeyProperties.SECURITY_LEVEL_UNKNOWN_SECURE -> "secure"
                else -> "unknown"
            }
        }
        @Suppress("DEPRECATION")
        return if (info.isInsideSecureHardware) "secure" else "software"
    }
}
