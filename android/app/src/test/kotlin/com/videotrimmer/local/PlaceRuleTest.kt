package com.videotrimmer.local

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The place a photo gets is where the phone is now, not where it was known best. */
class PlaceRuleTest {
    private fun fix(ageS: Int, metres: Int?, speed: Double? = null) =
        Fix(ageS * 1000L, metres?.toFloat(), speed?.toFloat())

    private fun every(openS: Int, best: Fix?) = PlaceRule.askEvery(openS * 1000L, best)

    @Test
    fun `it is asked every second until the place is known, and then every ten`() {
        assertEquals(1000L, every(0, null))
        assertEquals("a rough one is not enough yet", 1000L, every(5, fix(0, 60)))
        assertEquals("nor one that doesn't say how exact it is", 1000L, every(5, fix(0, null)))
        assertEquals("nor an exact one from an hour ago", 1000L, every(0, fix(3600, 5, 0.0)))
        assertEquals(10_000L, every(5, fix(0, 12, 0.0)))
        assertEquals(10_000L, every(5, fix(0, 12, 1.4)))
    }

    @Test
    fun `where no exact place is to be had it is not asked every second for ever`() {
        assertEquals(1000L, every(29, fix(0, 60)))
        assertEquals(10_000L, every(30, fix(0, 60)))
        assertEquals(10_000L, every(30, null))
    }

    @Test
    fun `every second in a car, however long the camera is open`() {
        assertEquals(1000L, every(5, fix(0, 5, 14.0)))
        assertEquals(1000L, every(600, fix(0, 5, 14.0)))
    }

    @Test
    fun `in a car the newest place counts, not the most exact one`() {
        assertTrue(PlaceRule.better(fix(0, 12, 14.0), fix(2, 4, 14.0)))
        assertTrue("without satellites, in a tunnel", PlaceRule.better(fix(0, 100), fix(10, 4, 14.0)))
        assertFalse("but not at once", PlaceRule.better(fix(0, 100), fix(2, 4, 14.0)))
    }

    @Test
    fun `standing still, a rough new place does not replace an exact one`() {
        assertFalse(PlaceRule.better(fix(0, 40), fix(9, 5, 0.0)))
        assertTrue("an exact new one does", PlaceRule.better(fix(0, 5, 0.0), fix(9, 5, 0.0)))
        assertTrue("and in time a rough one, too", PlaceRule.better(fix(0, 40), fix(90, 5, 0.0)))
    }

    @Test
    fun `an old place Android remembers gives way to a new one`() {
        assertTrue(PlaceRule.better(fix(0, 900), fix(3600, 5, 0.0)))
        assertFalse(PlaceRule.better(fix(3600, 5, 0.0), fix(0, 900)))
        assertFalse("one that doesn't say how exact it is counts least", PlaceRule.better(fix(0, null), fix(5, 100)))
    }
}
