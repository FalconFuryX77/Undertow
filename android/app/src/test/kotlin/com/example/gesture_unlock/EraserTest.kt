package com.example.gesture_unlock

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * The eraser (Stage 4d): every step, interrupted right after it and run
 * again, ends in the same state; nothing is destroyed before the flag that
 * makes it finish; the keys go before anything else is touched; every
 * folder is emptied by rule, so a file nobody named is erased too.
 */
class EraserTest {
    private class Interrupted : RuntimeException()

    /** A phone's folders in a temp dir, with keys, processes and jobs as counters. */
    private class Phone : Eraser.Target {
        val root: File = Files.createTempDirectory("eraser").toFile()
        override val files = File(root, "files").apply { mkdirs() }
        override val noBackup = File(root, "no_backup").apply { mkdirs() }
        val cache = File(root, "cache").apply { mkdirs() }
        val appFlutter = File(root, "app_flutter").apply { mkdirs() }
        val prefs = File(root, "shared_prefs").apply { mkdirs() }
        val databases = File(root, "databases").apply { mkdirs() }
        val external = File(root, "external/files").apply { mkdirs() }
        val externalCache = File(root, "external/cache").apply { mkdirs() }
        override val roots = listOf(
            Eraser.Root(files, keep = setOf(Eraser.CONTAINER)),
            Eraser.Root(noBackup, keep = setOf(Eraser.FLAG, "${Eraser.FLAG}.t"), keepPrefix = listOf(Eraser.WORK_DB)),
            Eraser.Root(cache),
            Eraser.Root(appFlutter, keep = setOf("flutter_assets"), keepPrefix = listOf("res_timestamp-")),
            Eraser.Root(prefs),
            Eraser.Root(databases, keepPrefix = listOf(Eraser.WORK_DB)),
            Eraser.Root(external),
            Eraser.Root(externalCache),
        )
        var keys = true
        var others = true
        var work = true
        val log = mutableListOf<String>()
        var failKeysOnce = false
        val original = ByteArray(3 * 1024 * 1024 + 123) { (it * 7).toByte() }
        val outside = File(root, "outside.txt").apply { writeText("not the app's") }

        init {
            File(files, Eraser.CONTAINER).writeBytes(original)
            File(files, "thumbnails.idx").writeBytes(ByteArray(100) { 1 })
            File(files, "thumbnails.cache.move").writeBytes(ByteArray(4000) { 4 }) // a copy being moved in
            File(noBackup, "media_cache").mkdirs()
            File(noBackup, "media_cache/rec-1").writeBytes(ByteArray(5000) { 2 })
            File(noBackup, "pv").mkdirs()
            File(noBackup, "rc/q").mkdirs()
            File(noBackup, "rc/s").writeBytes(ByteArray(40))
            File(noBackup, "rc/q/abc").writeBytes(ByteArray(400))
            File(noBackup, "${Eraser.WORK_DB}-wal").writeBytes(ByteArray(10))
            File(cache, "file_picker").mkdirs()
            File(cache, "file_picker/secret.jpg").writeBytes(ByteArray(900) { 3 })
            File(appFlutter, "flutter_assets").mkdirs()
            File(appFlutter, "flutter_assets/kernel_blob.bin").writeBytes(ByteArray(10))
            File(appFlutter, "res_timestamp-1-2").writeText("")
            File(appFlutter, "Contacts.pdf").writeBytes(ByteArray(700) { 5 }) // an old export
            File(prefs, "FlutterSecureStorage.xml").writeText("<map/>")
            File(prefs, "FlutterSecureKeyStorage.xml").writeText("<map/>")
            File(external, "Download").mkdirs()
            File(external, "Download/Interview.mp4").writeBytes(ByteArray(800) { 6 }) // an old export
            File(externalCache, "x").writeBytes(ByteArray(10))
            // A file no version names, dropped into every folder.
            for (r in roots) File(r.dir, "unknown-future-file").writeBytes(ByteArray(64) { 9 })
            // A link out of the app's folders: deleted, never followed.
            try {
                Files.createSymbolicLink(File(cache, "link").toPath(), outside.toPath())
            } catch (_: Exception) {
            }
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
            assertEquals(listOf(Eraser.CONTAINER), files.list()!!.toList())
            assertEquals("only WorkManager's database is left in no_backup", listOf("${Eraser.WORK_DB}-wal"), noBackup.list()!!.toList())
            for (d in listOf(cache, prefs, databases, external, externalCache)) {
                assertTrue("${d.name} is empty: ${d.list()!!.toList()}", d.list()!!.isEmpty())
            }
            assertEquals("Flutter's own assets stay", setOf("flutter_assets", "res_timestamp-1-2"), appFlutter.list()!!.toSet())
            assertTrue("a link's target is not touched", outside.exists() && outside.readText() == "not the app's")
            assertFalse(keys)
            assertFalse(others)
            assertFalse(work)
            assertFalse("the flag goes last", Eraser.pending(this))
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

    @Test
    fun twoErasesAtOnceRunOneAfterTheOther() {
        // The upload job and the start-up can both find an erase pending.
        val p = Phone()
        Eraser(p).runThroughKeys()
        val inside = CountDownLatch(1)
        val release = CountDownLatch(1)
        var overlapped = false
        var active = 0
        val lock = Any()
        fun hook(step: Eraser.Step) {
            synchronized(lock) {
                active++
                if (active > 1) overlapped = true
            }
            if (step == Eraser.Step.CONTAINER) {
                inside.countDown()
                release.await(5, TimeUnit.SECONDS)
            }
            synchronized(lock) { active-- }
        }
        val a = thread { Eraser(p, ::hook).run() }
        assertTrue(inside.await(5, TimeUnit.SECONDS))
        val b = thread { Eraser(p, ::hook).run() }
        Thread.sleep(300)
        release.countDown()
        a.join()
        b.join()
        assertFalse("never two at once", overlapped)
        p.checkErased()
        p.root.deleteRecursively()
    }
}
