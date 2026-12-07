package com.example.gesture_unlock

/**
 * Fetching a keystore key the vault depends on (`db0`, `db1`): a new key is
 * made only when the alias is free. Generating over an alias that exists
 * replaces the key, and every vault sealed under it could never be opened
 * again; so a key that is there but can't be read right now (the keystore
 * refused, or answered with something else) is an error, never a reason to
 * make a new one.
 */
object KeyGuard {
    class KeyUnreadableException(alias: String, cause: Throwable?) :
        IllegalStateException("$alias exists but could not be read", cause)

    fun <K : Any> existingOrNew(alias: String, contains: () -> Boolean, get: () -> K?, create: () -> K): K {
        val k = try {
            get()
        } catch (e: Exception) {
            // contains() throwing too also ends here, without creating.
            if (contains()) throw KeyUnreadableException(alias, e)
            null
        }
        if (k != null) return k
        if (contains()) throw KeyUnreadableException(alias, null)
        return create()
    }
}
