package com.videotrimmer.local

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Each photo gets its own picture, never the late one of an earlier photo. */
class PhotoMatchTest {
    private val dropped = ArrayList<String>()
    private val match = PhotoMatch<String> { dropped.add(it) }
    private val got = HashMap<Int, String>()

    private fun ask(): Int {
        var n = 0
        n = match.ask { got[n] = it }
        return n
    }

    @Test
    fun `a picture is its photo's, whether it comes before or after the camera says when it took it`() {
        val a = ask()
        match.exposed(a, 10)
        match.came(10, "a")
        assertEquals("a", got[a])
        val b = ask()
        match.came(20, "b")
        assertEquals("b", got[b])
        match.exposed(b, 20)
        val c = ask()
        assertNull(got[c])
        match.came(30, "c")
        assertEquals(mapOf(a to "a", b to "b", c to "c"), got)
        assertEquals(emptyList<String>(), dropped)
    }

    @Test
    fun `the picture of a photo given up is not the next one's, even before the camera says when it took that`() {
        val a = ask()
        match.exposed(a, 10)
        match.giveUp(a, mayStillCome = true)
        val b = ask()
        match.came(10, "late")
        assertNull("not known yet whose it is", got[b])
        match.exposed(b, 20)
        assertNull(got[b])
        match.came(20, "b")
        assertEquals("b", got[b])
        assertEquals(listOf("late"), dropped)
    }

    @Test
    fun `nor when it comes after that, or together with the right one`() {
        val a = ask()
        match.giveUp(a, mayStillCome = true)
        val b = ask()
        match.exposed(b, 20)
        match.came(10, "late")
        assertNull(got[b])
        match.came(20, "b")
        assertEquals("b", got[b])

        match.giveUp(ask(), mayStillCome = true)
        val d = ask()
        match.came(30, "late too")
        match.came(40, "d")
        assertNull(got[d])
        match.exposed(d, 40)
        assertEquals("d", got[d])
        assertEquals(listOf("late", "late too"), dropped)
    }

    @Test
    fun `one that comes when nobody waits is thrown away, and the next photo needs no time`() {
        val a = ask()
        match.giveUp(a, mayStillCome = true)
        match.came(10, "late")
        assertEquals(listOf("late"), dropped)
        val b = ask()
        match.came(20, "b")
        assertEquals("b", got[b])
    }

    @Test
    fun `what the camera says late of a photo given up is not taken for the next one's`() {
        val a = ask()
        match.giveUp(a, mayStillCome = true)
        val b = ask()
        match.exposed(a, 10)
        match.came(10, "late")
        assertNull(got[b])
        match.exposed(b, 20)
        match.came(20, "b")
        assertEquals("b", got[b])
        assertEquals(listOf("late"), dropped)
    }

    @Test
    fun `a phone whose times don't agree still gives its photos, as long as none is late`() {
        repeat(3) {
            val n = ask()
            match.exposed(n, 1000L + it)
            match.came(5L + it, "photo $it")
            assertEquals("photo $it", got[n])
        }
        // One the camera refused leaves nothing to come.
        match.giveUp(ask(), mayStillCome = false)
        val n = ask()
        match.exposed(n, 2000)
        match.came(9, "after a refusal")
        assertEquals("after a refusal", got[n])
        assertEquals(emptyList<String>(), dropped)
    }

    @Test
    fun `given up while several wait to be told apart, all of them go, each once`() {
        match.giveUp(ask(), mayStillCome = true)
        val b = ask()
        match.came(10, "late")
        match.came(20, "b")
        match.giveUp(b, mayStillCome = true)
        assertEquals(listOf("late", "b"), dropped)
        assertNull(got[b])
        match.giveUp(b, mayStillCome = true)
        assertEquals(2, dropped.size)
    }
}
