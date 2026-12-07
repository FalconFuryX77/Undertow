package com.example.gesture_unlock

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.fail
import org.junit.Test

/** A vault key is made only when its alias is free, never over one that exists. */
class KeyGuardTest {
    private var created = false
    private fun make(): String {
        created = true
        return "new"
    }

    @Test
    fun anExistingKeyIsReturned() {
        assertEquals("old", KeyGuard.existingOrNew("db1", { true }, { "old" }, ::make))
        assertFalse(created)
    }

    @Test
    fun aFreeAliasGetsANewKey() {
        assertEquals("new", KeyGuard.existingOrNew("db1", { false }, { null }, ::make))
    }

    @Test
    fun anAliasThatExistsButReadsAsNothingIsNeverReplaced() {
        try {
            KeyGuard.existingOrNew("db1", { true }, { null }, ::make)
            fail("must not make a key over an existing alias")
        } catch (_: KeyGuard.KeyUnreadableException) {
        }
        assertFalse(created)
    }

    @Test
    fun aKeystoreThatThrowsOnReadIsNeverAReasonToMakeANewKey() {
        try {
            KeyGuard.existingOrNew<String>("db0", { true }, { throw RuntimeException("keystore refused") }, ::make)
            fail("must not make a key")
        } catch (_: KeyGuard.KeyUnreadableException) {
        }
        assertFalse(created)
        // And if even asking whether it exists fails, nothing is made either.
        try {
            KeyGuard.existingOrNew<String>("db0", { throw RuntimeException("no answer") }, { throw RuntimeException("refused") }, ::make)
            fail("must not make a key")
        } catch (_: RuntimeException) {
        }
        assertFalse(created)
    }
}
