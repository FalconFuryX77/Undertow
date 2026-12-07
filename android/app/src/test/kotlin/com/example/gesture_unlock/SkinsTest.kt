package com.example.gesture_unlock

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class SkinsTest {
    @Test
    fun switchingEnablesTheChosenFirstThenDisablesEveryOther() {
        val plan = Skins.plan("snapshots")
        assertEquals("$PKG.Snapshots" to true, plan.first())
        assertEquals(Skins.ALIASES.size, plan.size)
        assertEquals(listOf("$PKG.Pictures", "$PKG.PhotoAlbum", "$PKG.MyCamera"), plan.drop(1).map { it.first })
        plan.drop(1).forEach { assertEquals(false, it.second) }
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
        const val PKG = "com.example.gesture_unlock"
    }
}
