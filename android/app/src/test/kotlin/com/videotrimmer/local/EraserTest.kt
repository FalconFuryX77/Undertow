package com.videotrimmer.local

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
            Eraser.Root(noBackup, keep = setOf(Eraser.FLAG, "${Eraser.FLAG}.t", Eraser.PENDING), keepPrefix = listOf(Eraser.WORK_DB)),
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

        // The receipt (Stage 4d part 2).
        var pendingKey = false
        var network = true
        var answer = 204
        var clock = 1_000L
        var retries = 0
        var retryUntil = 0L
        val receipts = mutableListOf<ByteArray>()
        val atSigning = mutableListOf<String>()
        val log = mutableListOf<String>()

        /** What each "begins" found ([look]). */
        val begun = mutableListOf<String>()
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

        /** How far the erase has come: the last step done, what was asked of Android, and what is left. */
        fun look(): String {
            val flag = File(noBackup, Eraser.FLAG)
            val container = File(files, Eraser.CONTAINER)
            val whole = container.exists() && container.readBytes().contentEquals(original)
            return "step=${if (flag.exists()) flag.readText() else "none"} asked=$log container=$whole " +
                "files=${File(noBackup, "rc/s").exists()},${File(cache, "file_picker/secret.jpg").exists()}"
        }

        override fun begins() {
            begun += look()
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

        // A stand-in for the keystore key: a fixed XOR, refused once the key is gone.
        override fun sealPending(plain: ByteArray): ByteArray {
            pendingKey = true
            return plain.map { (it.toInt() xor 0x5a).toByte() }.toByteArray()
        }

        override fun openPending(sealed: ByteArray): ByteArray? =
            if (!pendingKey) null else sealed.map { (it.toInt() xor 0x5a).toByte() }.toByteArray()

        override fun deletePendingKey() {
            pendingKey = false
        }

        override fun sendReceipt(p: Eraser.Pending, receipt: ByteArray): Int {
            // What is true when the receipt is signed and sent.
            atSigning += "keys=$keys container=${File(files, Eraser.CONTAINER).readBytes().contentEquals(original)} " +
                "files=${File(noBackup, "media_cache").exists()}"
            if (!network) throw java.io.IOException("no network")
            receipts += receipt
            return answer
        }

        override fun scheduleRetry(until: Long) {
            retries++
            retryUntil = until
            log += "retry"
        }

        override fun now(): Long = clock

        override fun keysPresent() = keys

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
            assertFalse("no receipt waiting", Eraser.receiptPending(this))
            assertFalse("and no key for it", pendingKey)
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

    // ── The upload queue hears of an erase (Outbox.eraseBegins) ──

    private val untouched = "step=none asked=[] container=true files=true,true"

    @Test
    fun theQueueHearsOfAnEraseBeforeItsFirstStep() {
        val ways = listOf<Pair<String, (Phone) -> Unit>>(
            "run" to { Eraser(it).run() },
            "runThroughKeys" to { Eraser(it).runThroughKeys() },
            "startOrder" to { Eraser.startOrder(it, pending()) },
        )
        for ((way, erase) in ways) {
            val p = Phone()
            erase(p)
            assertEquals(way, listOf(untouched), p.begun)
            p.root.deleteRecursively()
        }
    }

    @Test
    fun theQueueHearsOfAnInterruptedEraseBeforeItGoesOn() {
        val ways = listOf<Pair<String, (Phone) -> Unit>>(
            "run" to { Eraser(it).run() },
            "resumeAtStart" to { Eraser.resumeAtStart(it) { rest -> rest.run() } },
        )
        for ((way, goOn) in ways) {
            for (stop in Eraser.Step.values().filter { it != Eraser.Step.DONE }) {
                val p = Phone()
                try {
                    Eraser(p) { if (it == stop) throw Interrupted() }.run()
                } catch (_: Interrupted) {
                }
                val left = p.look()
                goOn(p)
                assertEquals("$way after $stop", listOf(untouched, left), p.begun.take(2))
                p.checkErased()
                p.root.deleteRecursively()
            }
        }
    }

    private fun source(name: String) =
        listOf("src/main/kotlin", "app/src/main/kotlin", "android/app/src/main/kotlin")
            .map { File(it, "com/videotrimmer/local/$name") }.first { it.exists() }.readText().replace("\r", "")

    /** [Eraser.OnPhone] needs an Android phone, so that it tells the queue is read in the code. */
    @Test
    fun onThePhoneItIsTheQueueThatHears() {
        val told = Regex("""(?m)^ +override fun begins\(\) = Outbox\.eraseBegins\(\)$""")
        assertTrue(told.containsMatchIn(source("Eraser.kt").substringAfter("\n    class OnPhone(")))
        val counted = Regex("""(?m)^ +fun eraseBegins\(\) = calls\.countStop\(\)$""")
        assertTrue(counted.containsMatchIn(source("Outbox.kt")))
    }

    // ── The receipt (Stage 4d part 2) ──

    private val seed = ByteArray(32) { (7 * it).toByte() }

    private fun pending(deadline: Long = 10_000L) = Eraser.Pending(
        "https://backup.invalid", listOf("pin"), false, null, "order-login",
        "00112233445566778899aabbccddeeff", "ffeeddccbbaa99887766554433221100", "0123456789abcdef0123456789abcdef", seed, deadline,
    )

    private fun checkReceipt(r: ByteArray) {
        assertEquals(113, r.size)
        assertTrue("signed with the phone's receipt key", Ed25519.verify(Ed25519.publicKey(seed), Eraser.RECEIPT_TAG + r.copyOfRange(0, 49), r.copyOfRange(49, 113)))
        assertEquals(Eraser.STEPS_ALL, r[48].toInt())
    }

    @Test
    fun anOrderedEraseSendsTheReceiptOnlyAfterTheIrreversibleSteps() {
        val p = Phone()
        Eraser.startOrder(p, pending())
        assertTrue(Eraser.receiptPending(p))
        assertTrue("its key outlives the key step", p.pendingKey)
        assertFalse(p.keys)
        Eraser(p).run()
        assertEquals(1, p.receipts.size)
        checkReceipt(p.receipts.single())
        assertEquals("signed with the keys gone, the container overwritten, the files gone", listOf("keys=false container=false files=false"), p.atSigning)
        p.checkErased()
        assertEquals("nothing to retry", 0, p.retries)
        p.root.deleteRecursively()
    }

    @Test
    fun killedAfterTheKeysTheReceiptIsStillSentAtTheNextStart() {
        val p = Phone()
        try {
            Eraser.startOrder(p, pending()) { if (it == Eraser.Step.KEYS) throw Interrupted() }
        } catch (_: Interrupted) {
        }
        assertTrue(Eraser.pending(p))
        assertTrue("nothing sent yet", p.receipts.isEmpty())
        // The process ended: a new Eraser, as at the next start.
        Eraser.resumeAtStart(p) { it.run() }
        checkReceipt(p.receipts.single())
        p.checkErased()
        p.root.deleteRecursively()
    }

    /** What the upload job does (OutboxWorker): an unfinished erase first, else the receipt. */
    private fun job(p: Phone) {
        if (Eraser.pending(p)) Eraser(p).run() else if (Eraser.receiptPending(p)) Eraser.retryReceipt(p)
    }

    /** Killed after the order's file was written, before the flag: nothing erased yet. */
    private fun killedBeforeTheFlag(p: Phone) {
        try {
            Eraser.startOrder(p, pending(), beforeFlag = { throw Interrupted() })
        } catch (_: Interrupted) {
        }
        assertTrue(Eraser.receiptPending(p))
        assertFalse("no flag yet", File(p.noBackup, Eraser.FLAG).exists())
        assertTrue(p.keys)
    }

    @Test
    fun killedBeforeTheFlagTheJobErasesFirstAndOnlyThenSendsOneReceipt() {
        val p = Phone()
        killedBeforeTheFlag(p)
        assertTrue("the checked order still has to be carried out", Eraser.pending(p))
        job(p)
        assertEquals("one receipt, signed only once all is erased", listOf("keys=false container=false files=false"), p.atSigning)
        checkReceipt(p.receipts.single())
        p.checkErased()
        p.root.deleteRecursively()
    }

    @Test
    fun killedBeforeTheFlagTheReceiptRetryErasesFirstToo() {
        val p = Phone()
        killedBeforeTheFlag(p)
        Eraser.retryReceipt(p)
        assertEquals(listOf("keys=false container=false files=false"), p.atSigning)
        p.checkErased()
        p.root.deleteRecursively()
    }

    @Test
    fun killedBeforeTheFlagTheNextStartErasesBeforeAnythingCanOpenTheVault() {
        val p = Phone()
        killedBeforeTheFlag(p)
        val behind = mutableListOf<Runnable>()
        Eraser.resumeAtStart(p) { behind += it }
        assertFalse("the keys go at the start, before Flutter", p.keys)
        assertTrue("nothing signed yet", p.atSigning.isEmpty())
        behind.forEach { it.run() }
        assertEquals(listOf("keys=false container=false files=false"), p.atSigning)
        p.checkErased()
        p.root.deleteRecursively()
    }

    @Test
    fun theReceiptStepItselfRefusesWhileTheVaultKeysAreThere() {
        val p = Phone()
        Eraser.startOrder(p, pending())
        try {
            Eraser(p) { if (it == Eraser.Step.FILES) throw Interrupted() }.run()
        } catch (_: Interrupted) {
        }
        p.keys = true // came back somehow before the receipt step
        Eraser(p).run()
        assertTrue("nothing signed: ${p.atSigning}", p.atSigning.isEmpty())
        assertTrue("still waiting", Eraser.receiptPending(p))
        job(p)
        assertEquals(listOf("keys=false container=false files=false"), p.atSigning)
        p.root.deleteRecursively()
    }

    @Test
    fun noReceiptIsSignedWhileTheVaultKeysAreThere() {
        // The flag and the waiting receipt are there, but the keys are back
        // (or never went): the receipt step refuses; the job erases again,
        // then sends.
        val p = Phone()
        p.network = false
        Eraser.startOrder(p, pending())
        Eraser(p).run()
        p.network = true
        p.keys = true
        job(p)
        assertTrue("never signed with the keys there: ${p.atSigning}", p.atSigning.none { it.startsWith("keys=true") })
        assertEquals("sent once, after the second erase", 1, p.receipts.size)
        assertFalse(p.keys)
        p.root.deleteRecursively()
    }

    @Test
    fun withNoNetworkTheReceiptWaitsAndIsSentLaterThenGone() {
        val p = Phone()
        p.network = false
        Eraser.startOrder(p, pending())
        Eraser(p).run()
        assertTrue("waiting", Eraser.receiptPending(p))
        assertTrue(p.pendingKey)
        assertEquals("the job will try again", 1, p.retries)
        assertEquals("scheduled after the work is cancelled, so it stays", listOf("work", "retry"), p.log.takeLast(2))
        assertFalse("the erase itself is done", Eraser.pending(p))
        assertFalse(Eraser.retryReceipt(p))
        assertTrue(Eraser.receiptPending(p))
        p.network = true
        assertTrue(Eraser.retryReceipt(p))
        checkReceipt(p.receipts.single())
        p.checkErased()
        p.root.deleteRecursively()
    }

    @Test
    fun pastTheRetryWindowItIsRemovedWithoutBeingSent() {
        val p = Phone()
        p.network = false
        Eraser.startOrder(p, pending(deadline = 5_000L))
        Eraser(p).run()
        p.network = true
        p.clock = 5_001L
        assertTrue(Eraser.retryReceipt(p))
        assertTrue("not sent", p.receipts.isEmpty())
        p.checkErased()
        p.root.deleteRecursively()
    }

    /** The shortest window: tried to its last moment, then gone, even if there was never a network. */
    @Test
    fun aOneHourWindowEndsByItselfWithNoNetwork() {
        val hour = 3_600_000L
        val p = Phone()
        p.network = false
        Eraser.startOrder(p, pending(deadline = p.clock + hour))
        Eraser(p).run()
        assertEquals("a job is left for the end of the window", p.clock + hour, p.retryUntil)
        val tried = p.atSigning.size
        p.clock += hour
        assertFalse(Eraser.retryReceipt(p))
        assertEquals("still tried in its last moment", tried + 1, p.atSigning.size)
        assertTrue(p.pendingKey)
        p.clock++
        assertTrue("done with, still without a network", Eraser.retryReceipt(p))
        assertEquals("not tried again", tried + 1, p.atSigning.size)
        p.checkErased() // the file and its key are gone too
        p.root.deleteRecursively()
    }

    @Test
    fun aReceiptTheServerRefusesForGoodIsDropped() {
        val p = Phone()
        p.answer = 404
        Eraser.startOrder(p, pending())
        Eraser(p).run()
        assertEquals(1, p.receipts.size)
        p.checkErased()
        p.root.deleteRecursively()
    }

    @Test
    fun serverTroubleKeepsItForLater() {
        val p = Phone()
        p.answer = 503
        Eraser.startOrder(p, pending())
        Eraser(p).run()
        assertTrue(Eraser.receiptPending(p))
        p.answer = 204
        assertTrue(Eraser.retryReceipt(p))
        p.checkErased()
        p.root.deleteRecursively()
    }
}
