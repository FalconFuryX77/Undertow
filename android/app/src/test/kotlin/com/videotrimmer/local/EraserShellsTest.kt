package com.videotrimmer.local

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.io.RandomAccessFile
import java.nio.file.Files

/**
 * The eraser's shell step (Stage 4e, SHELLS_DESIGN §7): every shell's file
 * is overwritten in place at its size, after the keys; one that can't be
 * opened doesn't stop the erase; killed during or after the step, the next
 * run finishes it.
 */
class EraserShellsTest {
    private class Interrupted : RuntimeException()

    private class Phone(shellSizes: List<Int>) : Eraser.Target {
        val root: File = Files.createTempDirectory("eraser-shells").toFile()
        override val files = File(root, "files").apply { mkdirs() }
        override val noBackup = File(root, "no_backup").apply { mkdirs() }
        override val roots = listOf(Eraser.Root(files, keep = setOf(Eraser.CONTAINER)), Eraser.Root(noBackup, keep = setOf(Eraser.FLAG, "${Eraser.FLAG}.t")))
        var keys = true
        var keysGoneAtFirstShell: Boolean? = null
        val shellFiles = shellSizes.mapIndexed { i, n ->
            File(root, "shell$i/store.bin").apply {
                parentFile!!.mkdirs()
                writeBytes(ByteArray(n) { (it * 13 + i).toByte() })
            }
        }
        val originals = shellFiles.map { it.readBytes() }
        var broken = -1

        init {
            File(files, Eraser.CONTAINER).writeBytes(ByteArray(200_000) { 1 })
        }

        override fun stopOtherProcesses() {}
        override fun deleteAllKeys() {
            keys = false
        }
        override fun cancelWork() {}
        override fun sealPending(plain: ByteArray) = plain
        override fun openPending(sealed: ByteArray): ByteArray? = null
        override fun deletePendingKey() {}
        override fun sendReceipt(p: Eraser.Pending, receipt: ByteArray) = 204
        override fun scheduleRetry(until: Long) {}
        override fun keysPresent() = keys

        override fun shells(): List<Eraser.ShellFile> = shellFiles.mapIndexed { i, f ->
            object : Eraser.ShellFile {
                override val name = "shell$i"
                override fun <T> use(block: (java.nio.channels.FileChannel) -> T): T {
                    if (keysGoneAtFirstShell == null) keysGoneAtFirstShell = !keys
                    if (i == broken) throw java.io.FileNotFoundException("not ours")
                    return RandomAccessFile(f, "rw").use { block(it.channel) }
                }
            }
        }

        fun checkShellsErased(skip: Int = -1) {
            shellFiles.forEachIndexed { i, f ->
                val now = f.readBytes()
                assertEquals("shell $i keeps its size", originals[i].size, now.size)
                if (i == skip) return@forEachIndexed
                var same = 0
                for (k in now.indices) if (now[k] == originals[i][k]) same++
                assertTrue("shell $i overwritten: $same of ${now.size} unchanged", same < now.size / 100 + 1)
            }
        }
    }

    @Test
    fun everyShellIsOverwrittenAtItsSizeAfterTheKeys() {
        val p = Phone(listOf(3 * 1024 * 1024 + 17, 5000, 0, 70_000))
        Eraser(p).run()
        p.checkShellsErased()
        assertEquals("the keys went before any shell was touched", true, p.keysGoneAtFirstShell)
        assertFalse(Eraser.pending(p))
        p.root.deleteRecursively()
    }

    @Test
    fun aShellThatCannotBeOpenedDoesNotStopTheErase() {
        val p = Phone(listOf(100_000, 100_000, 100_000))
        p.broken = 1
        Eraser(p).run()
        p.checkShellsErased(skip = 1)
        assertFalse("the erase finished", Eraser.pending(p))
        p.root.deleteRecursively()
    }

    @Test
    fun killedJustBeforeOrAfterTheShellStepTheNextRunWipesThem() {
        for (stop in listOf(Eraser.Step.CONTAINER, Eraser.Step.SHELLS)) {
            val p = Phone(listOf(100_000, 50_000))
            try {
                Eraser(p) { if (it == stop) throw Interrupted() }.run()
                fail("not interrupted")
            } catch (_: Interrupted) {
            }
            assertTrue(Eraser.pending(p))
            Eraser(p).run()
            p.checkShellsErased()
            assertFalse(Eraser.pending(p))
            p.root.deleteRecursively()
        }
    }

    @Test
    fun theShellStepComesAfterTheContainerAndBeforeTheOtherFiles() {
        val order = Eraser.Step.values().toList()
        assertEquals(order.indexOf(Eraser.Step.CONTAINER) + 1, order.indexOf(Eraser.Step.SHELLS))
        assertTrue(order.indexOf(Eraser.Step.SHELLS) < order.indexOf(Eraser.Step.RECEIPT))
    }
}
