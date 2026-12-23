package com.videotrimmer.local

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class SkinsTest {
    @Test
    fun switchingEnablesTheChosenFirstThenDisablesEveryOther() {
        val plan = Skins.plan("snapshots")
        assertEquals("$PKG.Snapshots" to true, plan.first())
        assertEquals(Skins.ALIASES.size, plan.size)
        assertEquals(Skins.ALIASES.values.filter { it != "$PKG.Snapshots" }, plan.drop(1).map { it.first })
        plan.drop(1).forEach { assertEquals(false, it.second) }
    }

    @Test
    fun fromAnySkinToAnyOtherExactlyOneEntryIsLeftAndNeverNone() {
        for (from in Skins.ALIASES.keys) for (to in Skins.ALIASES.keys) {
            val on = mutableSetOf(Skins.ALIASES.getValue(from))
            for ((alias, enable) in Skins.plan(to)) {
                if (enable) on += alias else on -= alias
                assertTrue("$from to $to: no entry", on.isNotEmpty())
            }
            assertEquals(setOf(Skins.ALIASES.getValue(to)), on)
            assertEquals(to, Skins.current { it in on })
        }
    }

    @Test
    fun theDefaultIsFirstAndNoTwoSkinsShareAnAlias() {
        assertEquals(Skins.DEFAULT, Skins.ALIASES.keys.first())
        assertEquals("$PKG.Pictures", Skins.ALIASES[Skins.DEFAULT])
        assertEquals(Skins.ALIASES.size, Skins.ALIASES.values.toSet().size)
    }

    @Test
    fun unknownSkinIsRefused() {
        assertThrows(IllegalArgumentException::class.java) { Skins.plan("files") }
    }

    @Test
    fun currentIsTheEnabledAliasOrTheDefault() {
        assertEquals("album", Skins.current { it == "$PKG.PhotoAlbum" })
        assertEquals("pictures", Skins.current { false })
    }

    private companion object {
        const val PKG = "com.videotrimmer.local"
    }
}
