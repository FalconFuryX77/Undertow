package com.videotrimmer.local

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** After a lock with the app on screen, the app comes back whether or not Android kept its screen. */
class ReopenRuleTest {
    private val locked = 5_000_000L

    private fun starts(afterMs: Long, alone: Boolean) = ReopenRule.startsApp(locked, locked + afterMs, alone)

    @Test
    fun `a process that ended in time leaves its screen to Android`() {
        for (ms in listOf(0L, 400L, 1000L, 2900L)) assertFalse("after $ms ms", starts(ms, alone = false))
    }

    @Test
    fun `a screen Android has yet to drop does not keep the app from being started`() {
        // Seen on a slow emulator: gone 3.1 s after the lock, and its screen
        // dropped 1.1 s after that.
        assertTrue(starts(3150, alone = false))
        assertTrue("at the limit itself", starts(ReopenRule.LIMIT_MS, alone = false))
        assertTrue("ended by ReopenActivity", starts(4600, alone = false))
        assertTrue("still there when ReopenActivity gives up", starts(6050, alone = false))
    }

    @Test
    fun `with no screen left the app is started, however soon that was`() {
        for (ms in listOf(400L, 3150L, 6050L)) assertTrue("after $ms ms", starts(ms, alone = true))
    }

    @Test
    fun `without the time of the lock only a screen that is gone counts`() {
        assertFalse(ReopenRule.startsApp(null, locked, alone = false))
        assertTrue(ReopenRule.startsApp(null, locked, alone = true))
    }
}
