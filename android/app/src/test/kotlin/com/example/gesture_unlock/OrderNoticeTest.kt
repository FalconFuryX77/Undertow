package com.example.gesture_unlock

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The opt-in notification about erase orders: off unless the vault turned
 * it on; then once per order; never with words that give the vault away.
 */
class OrderNoticeTest {
    private fun listen(notify: Boolean? = null) = JSONObject().apply { if (notify != null) put("notify", notify) }

    @Test
    fun offByDefaultNothingIsPostedButTheOrderIsStillNotedForTheVault() {
        val l = listen()
        assertFalse(OrderNotice.recordIgnored(l, "aa", 5))
        assertFalse(OrderNotice.recordIgnored(l, "bb", 6))
        assertEquals("bb", l.getString("ignored"))
        assertEquals(6L, l.getLong("last"))
        assertFalse(OrderNotice.shouldPost(listen(notify = false), "cc"))
    }

    @Test
    fun onItPostsOncePerOrder() {
        val l = listen(notify = true)
        assertTrue(OrderNotice.recordIgnored(l, "aa", 5))
        assertFalse("the same order again", OrderNotice.recordIgnored(l, "aa", 6))
        assertTrue("another order", OrderNotice.recordIgnored(l, "bb", 7))
        assertTrue("an order carried out", OrderNotice.shouldPost(l, "cc"))
    }

    @Test
    fun theWordsAreTheCoversNotTheVaults() {
        for (t in listOf(OrderNotice.TEXT_IGNORED, OrderNotice.TEXT_DONE)) {
            for (w in listOf("vault", "erase", "wipe", "backup", "order", "delete", "remote")) {
                assertFalse("$t says $w", t.lowercase().contains(w))
            }
        }
    }
}
