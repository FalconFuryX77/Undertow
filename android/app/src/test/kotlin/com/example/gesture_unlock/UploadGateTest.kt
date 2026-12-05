package com.example.gesture_unlock

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * One upload pass at a time (the one-off and the periodic job used to send
 * every piece twice): in one process, and across two processes.
 */
class UploadGateTest {
    private fun tmp(): File = File.createTempFile("gate", ".l").also { it.deleteOnExit() }

    @Test
    fun aSecondPassInTheSameProcessDoesNotRun() {
        val f = tmp()
        val inside = CountDownLatch(1)
        val leave = CountDownLatch(1)
        var sends = 0
        val first = thread {
            UploadGate(f).runIfFree("busy") {
                sends++
                inside.countDown()
                leave.await(10, TimeUnit.SECONDS)
                "done"
            }
        }
        assertTrue(inside.await(10, TimeUnit.SECONDS))
        // Another job (its own gate object, the same file) meanwhile:
        assertEquals("busy", UploadGate(f).runIfFree("busy") { sends++; "done" })
        leave.countDown()
        first.join()
        assertEquals("one pass ran while the other was busy", 1, sends)
        // Once the first is done, the next one runs.
        assertEquals("done", UploadGate(f).runIfFree("busy") { "done" })
    }

    @Test
    fun aPassInAnotherProcessKeepsThisOneOut() {
        val f = tmp()
        val java = File(System.getProperty("java.home"), "bin/java").path
        val p = ProcessBuilder(java, "-cp", System.getProperty("java.class.path"), GateHolder::class.java.name, f.path)
            .redirectErrorStream(true).start()
        try {
            val line = p.inputStream.bufferedReader().readLine()
            assertEquals("held", line)
            assertEquals("busy", UploadGate(f).runIfFree("busy") { "ran" })
        } finally {
            p.outputStream.close() // lets it go
            p.waitFor(10, TimeUnit.SECONDS)
            p.destroy()
        }
        assertEquals("ran", UploadGate(f).runIfFree("busy") { "ran" })
    }

    @Test(expected = java.io.IOException::class)
    fun aWipedQueueIsNotRecreated() {
        val gone = File(File.createTempFile("gone", "").apply { delete() }, "l")
        UploadGate(gone).runIfFree("busy") { "ran" }
    }
}

/** Run in a second JVM: holds the gate until its stdin closes. */
object GateHolder {
    @JvmStatic
    fun main(args: Array<String>) {
        UploadGate(File(args[0])).runIfFree(Unit) {
            println("held")
            System.out.flush()
            System.`in`.read()
        }
    }
}
