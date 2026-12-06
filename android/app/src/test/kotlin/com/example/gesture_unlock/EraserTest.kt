package com.example.gesture_unlock

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.nio.file.Files

/**
 * The eraser (Stage 4d): every step, interrupted right after it and run
 * again, ends in the same state; nothing is destroyed before the flag that
 * makes it finish; the keys go before anything else is touched.
 */
class EraserTest {
    private class Interrupted : RuntimeException()

    /** A phone's folders in a temp dir, with keys, processes and jobs as counters. */
    private class Phone : Eraser.Target {
        val root: File = Files.createTempDirectory("eraser").toFile()
        override val files = File(root, "files").apply { mkdirs() }
        override val noBackup = File(root, "no_backup").apply { mkdirs() }
        override val cache = File(root, "cache").apply { mkdirs() }
        override val prefs = File(root, "shared_prefs").apply { mkdirs() }
        var keys = true
        var others = true
        var work = true
        val log = mutableListOf<String>()
        var failKeysOnce = false
        val original = ByteArray(3 * 1024 * 1024 + 123) { (it * 7).toByte() }

        init {
            File(files, Eraser.CONTAINER).writeBytes(original)
            File(files, Eraser.ROLLBACK).writeBytes(ByteArray(100) { 1 })
            File(files, "${Eraser.ROLLBACK}.tmp").writeBytes(ByteArray(10))
            File(noBackup, "media_cache").mkdirs()
            File(noBackup, "media_cache/rec-1").writeBytes(ByteArray(5000) { 2 })
            File(noBackup, "pv").mkdirs()
            File(noBackup, "pv/p1").writeBytes(ByteArray(10))
            File(noBackup, "rc/q").mkdirs()
            File(noBackup, "rc/s").writeBytes(ByteArray(40))
            File(noBackup, "rc/q/abc").writeBytes(ByteArray(400))
            File(cache, "file_picker").mkdirs()
            File(cache, "file_picker/secret.jpg").writeBytes(ByteArray(900) { 3 })
            for (f in Eraser.PREFS) File(prefs, f).writeText("<map/>")
            File(prefs, "other.xml").writeText("<map/>")
        }

        override fun stopOtherProcesses() {
            assertTrue("the flag is written before anything is stopped or destroyed", File(noBackup, Eraser.FLAG).exists())
            log += "processes"
            others = false
        }

        override fun deleteAllKeys() {
            assertTrue(File(noBackup, Eraser.FLAG).exists())
            if (failKeysOnce) {
                failKeysOnce = false
                throw IllegalStateException("keystore busy")
            }
            log += "keys"
            keys = false
        }

        override fun cancelWork() {
            log += "work"
            work = false
        }

        fun checkErased() {
            val c = File(files, Eraser.CONTAINER)
            assertTrue("the container is kept", c.exists())
            assertEquals("at the same size", original.size.toLong(), c.length())
            val now = c.readBytes()
            var same = 0
            for (i in now.indices) if (now[i] == original[i]) same++
            assertTrue("overwritten: $same of ${now.size} bytes unchanged", same < now.size / 100)
            assertFalse(File(files, Eraser.ROLLBACK).exists())
            assertFalse(File(files, "${Eraser.ROLLBACK}.tmp").exists())
            for (d in Eraser.STAGING) assertFalse(d, File(noBackup, d).exists())
            assertTrue("the cache is empty", cache.listFiles()!!.isEmpty())
            for (f in Eraser.PREFS) assertFalse(f, File(prefs, f).exists())
            assertTrue("other preferences are left alone", File(prefs, "other.xml").exists())
            assertFalse(keys)
            assertFalse(others)
            assertFalse(work)
            assertFalse("the flag goes last", Eraser.pending(this))
            assertFalse(File(noBackup, "${Eraser.FLAG}.t").exists())
        }
    }

    @Test
    fun anUninterruptedEraseLeavesOnlyARandomContainerOfTheSameSize() {
        val p = Phone()
        Eraser(p).run()
        p.checkErased()
        assertEquals("the keys go before the container is touched", listOf("processes", "keys", "work"), p.log)
        p.root.deleteRecursively()
    }

    @Test
    fun interruptedAfterAnyStepItFinishesWhenRunAgain() {
        for (stop in Eraser.Step.values().filter { it != Eraser.Step.DONE }) {
            val p = Phone()
            try {
                Eraser(p) { if (it == stop) throw Interrupted() }.run()
                fail("not interrupted after $stop")
            } catch (_: Interrupted) {
            }
            assertTrue("pending after $stop", Eraser.pending(p))
            if (stop.ordinal >= Eraser.Step.KEYS.ordinal) assertFalse("keys gone by $stop", p.keys)
            Eraser(p).run()
            p.checkErased()
            p.root.deleteRecursively()
        }
    }

    @Test
    fun interruptedInsideAStepThatStepRunsAgain() {
        val p = Phone()
        p.failKeysOnce = true
        try {
            Eraser(p).run()
            fail("the keystore failure should stop it")
        } catch (_: IllegalStateException) {
        }
        assertTrue(Eraser.pending(p))
        assertArrayEquals("nothing after the keys was touched", p.original, File(p.files, Eraser.CONTAINER).readBytes())
        Eraser(p).run()
        p.checkErased()
        p.root.deleteRecursively()
    }

    @Test
    fun theQuickPartStopsAfterTheKeysAndTheRestFinishesLater() {
        val p = Phone()
        Eraser(p).runThroughKeys()
        assertFalse(p.keys)
        assertTrue(Eraser.pending(p))
        assertArrayEquals("the container is overwritten later", p.original, File(p.files, Eraser.CONTAINER).readBytes())
        // Run again (as at the next start): the keys are not asked for twice.
        Eraser(p).runThroughKeys()
        assertEquals(listOf("processes", "keys"), p.log)
        Eraser(p).run()
        p.checkErased()
        p.root.deleteRecursively()
    }

    @Test
    fun aSecondEraseOfAnErasedPhoneChangesNothingMuch() {
        val p = Phone()
        Eraser(p).run()
        val first = File(p.files, Eraser.CONTAINER).length()
        Eraser(p).run()
        assertEquals(first, File(p.files, Eraser.CONTAINER).length())
        assertFalse(Eraser.pending(p))
        p.root.deleteRecursively()
    }

    @Test
    fun aMissingContainerIsNotCreated() {
        val p = Phone()
        File(p.files, Eraser.CONTAINER).delete()
        Eraser(p).run()
        assertFalse(File(p.files, Eraser.CONTAINER).exists())
        p.root.deleteRecursively()
    }

    @Test
    fun theNextStartFinishesAnInterruptedEraseAndLeavesAnyOtherStartAlone() {
        val p = Phone()
        Eraser.resumeAtStart(p) { it.run() }
        assertTrue("nothing pending: nothing done", p.keys && p.log.isEmpty())
        try {
            Eraser(p) { if (it == Eraser.Step.KEYS) throw Interrupted() }.run()
        } catch (_: Interrupted) {
        }
        assertFalse(p.keys)
        val later = mutableListOf<Runnable>()
        Eraser.resumeAtStart(p) { later += it }
        assertTrue("still pending until the rest has run", Eraser.pending(p))
        later.forEach { it.run() }
        p.checkErased()
        p.root.deleteRecursively()
    }
}
