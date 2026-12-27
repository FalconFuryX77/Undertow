package com.videotrimmer.local

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit

/**
 * The calls from Dart, as Outbox.handle asks for them: a stop code is not
 * kept waiting by a check-in that hangs, and a queue that was about to be set
 * up when it was typed is not there afterwards.
 */
class CallOrderTest {
    private val lock = Any()
    private val calls = CallOrder(lock)

    /** The queue, by its stop code; null when there is none. Used only under [lock], which the calls hold. */
    private var queue: String? = null

    /** The server answers the check-in, or Orbot the question. */
    private val answered = CountDownLatch(1)

    private fun ask(call: String, work: () -> Any?): CompletableFuture<Any?> {
        val f = CompletableFuture<Any?>()
        calls.ask(call, { out, e -> if (e == null) f.complete(out) else f.completeExceptionally(e) }, work)
        return f
    }

    /** Waits much shorter than a call that hangs does: what comes behind that one has no answer by then. */
    private fun CompletableFuture<Any?>.answer(): Any? = get(10, TimeUnit.SECONDS)

    /** Returns once [call] waits for its answer. */
    private fun hang(call: String): CompletableFuture<Any?> {
        val waits = CountDownLatch(1)
        val f = ask(call) {
            waits.countDown()
            answered.await(60, TimeUnit.SECONDS)
        }
        assertTrue(waits.await(10, TimeUnit.SECONDS))
        return f
    }

    private fun arm(code: String) = ask("arm") {
        queue = code
        null
    }

    private fun type(code: String) = ask("stopIfMatches") {
        val matches = queue == code
        if (matches) calls.stop { queue = null }
        matches
    }

    private fun status() = ask("status") { queue }

    private fun stopsDuring(call: String) {
        arm("code").answer()
        val hanging = hang(call)
        assertEquals(true, type("code").answer())
        assertNull(synchronized(lock) { queue })
        assertFalse("the other call is still waiting", hanging.isDone)
        answered.countDown()
        assertNull(status().answer())
    }

    @Test
    fun aStopCodeDoesNotWaitForACheckIn() = stopsDuring("checkin")

    @Test
    fun aStopCodeDoesNotWaitForOrbot() = stopsDuring(Tx.orbot)

    @Test
    fun aQueueAskedForBeforeAStopCodeIsNotSetUpAfterIt() {
        arm("code").answer()
        hang("checkin")
        val again = arm("code")
        assertEquals(true, type("code").answer())
        answered.countDown()
        val e = assertThrows(ExecutionException::class.java) { again.answer() }
        assertEquals("not armed", e.cause?.message)
        assertNull(status().answer())
    }

    @Test
    fun aStopThatIsNotACallCountsToo() {
        hang("checkin")
        val waiting = arm("code")
        calls.stop { queue = null }
        answered.countDown()
        assertThrows(ExecutionException::class.java) { waiting.answer() }
        assertNull(status().answer())
    }

    @Test
    fun aQueueAskedForAfterAStopCodeIsSetUp() {
        arm("code").answer()
        hang("checkin")
        assertEquals(true, type("code").answer())
        val next = arm("next")
        answered.countDown()
        next.answer()
        assertEquals("next", status().answer())
    }

    @Test
    fun aCodeThatDoesNotMatchChangesNothing() {
        arm("code").answer()
        hang("checkin")
        val waiting = arm("next")
        assertEquals(false, type("wrong").answer())
        assertEquals("code", synchronized(lock) { queue })
        answered.countDown()
        waiting.answer()
        assertEquals("next", status().answer())
    }

    /** No queue yet, so the code matches nothing when it is typed: one thread would have stopped this one. */
    @Test
    fun aStopCodeAlsoStopsAQueueStillWaitingToBeSetUp() {
        hang("checkin")
        val first = arm("code")
        assertEquals(false, type("code").answer())
        answered.countDown()
        first.answer()
        assertNull(status().answer())
    }

    private fun threadOf(call: String): Thread {
        var t: Thread? = null
        ask(call) {
            t = Thread.currentThread()
            true
        }.answer()
        return t!!
    }

    /** While [first] is at work, [second], on the other thread, has to stay outside. */
    private fun keepsOut(first: String, second: String) {
        val other = threadOf(second)
        val atWork = CountDownLatch(1)
        val cameIn = CountDownLatch(1)
        val alone = ask(first) {
            atWork.countDown()
            // Until the other thread stands at the lock, or is inside too.
            val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            var stopped = false
            while (!stopped && cameIn.count > 0 && System.nanoTime() < end) {
                stopped = other.state == Thread.State.BLOCKED
                Thread.yield()
            }
            stopped && cameIn.count > 0
        }
        assertTrue(atWork.await(10, TimeUnit.SECONDS))
        val after = ask(second) {
            cameIn.countDown()
            true
        }
        assertEquals("$second during $first", true, alone.answer())
        assertEquals(true, after.answer())
    }

    @Test
    fun theTwoThreadsAreNeverInTheQueueTogether() {
        for (call in listOf("status", "arm")) {
            keepsOut(call, "stopIfMatches")
            keepsOut("stopIfMatches", call)
        }
    }
}
