package com.example.gesture_unlock

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The background job's answers (Stage 4d): a revoked phone stops for good
 * instead of knocking every 15 minutes until its login expires, and a pass
 * that empties the queue reports it once.
 */
class QueuePassTest {
    /** A queue in memory, with the server's answers given in order. */
    private class Fake(entries: Int, val answers: MutableList<Any>, var pending: Boolean = false) : QueuePass.Queue {
        val queue = (0 until entries).map { QueuePass.Entry("e$it", it % 2 == 1, "id$it", it) }.toMutableList()
        val sent = mutableListOf<String>()
        var reports = 0
        var revokedCalls = 0
        var stopped = false

        override fun first(): QueuePass.Next = when {
            stopped -> QueuePass.Next.Stop
            queue.isEmpty() -> QueuePass.Next.Empty(pending)
            else -> QueuePass.Next.Item(queue[0], ByteArray(4))
        }

        override fun remove(name: String) {
            queue.removeAll { it.name == name }
        }

        private fun answer(): Pair<Int, String> {
            val a = answers.removeAt(0)
            if (a is Exception) throw a
            @Suppress("UNCHECKED_CAST")
            return a as Pair<Int, String>
        }

        override fun send(e: QueuePass.Entry, data: ByteArray): Pair<Int, String> {
            sent += e.name
            return answer()
        }

        override fun reportEmpty(): Pair<Int, String> {
            reports++
            return answer()
        }

        override fun setReportPending(pending: Boolean) {
            this.pending = pending
        }

        override fun revoked() {
            revokedCalls++
            queue.clear()
            stopped = true
        }

        override fun failed(e: Exception) = Outbox.Run.RETRY
    }

    private fun ok() = 201 to "{}"

    @Test
    fun aRevokedPhoneStopsForGood() {
        val f = Fake(3, mutableListOf(ok(), 410 to """{"detail":"device revoked"}"""))
        assertEquals(Outbox.Run.DONE, QueuePass(f).run())
        assertEquals(1, f.revokedCalls)
        assertEquals("nothing after the 410", listOf("e0", "e1"), f.sent)
        assertEquals(0, f.reports)
    }

    @Test
    fun anExpiredLoginStopsWithoutBeingTakenForARevoke() {
        val f = Fake(2, mutableListOf(401 to """{"detail":"invalid or expired token"}"""))
        assertEquals(Outbox.Run.DONE, QueuePass(f).run())
        assertEquals(0, f.revokedCalls)
        assertEquals(2, f.queue.size)
    }

    @Test
    fun aPassThatEmptiesTheQueueReportsItOnce() {
        val f = Fake(2, mutableListOf(ok(), ok(), 200 to """{"ok":true}"""))
        assertEquals(Outbox.Run.DONE, QueuePass(f).run())
        assertEquals(1, f.reports)
        assertFalse(f.pending)
        // The next pass finds it empty and sends nothing at all.
        assertEquals(Outbox.Run.DONE, QueuePass(f).run())
        assertEquals(1, f.reports)
    }

    @Test
    fun aPassWithNothingToSendSendsNothing() {
        val f = Fake(0, mutableListOf())
        assertEquals(Outbox.Run.DONE, QueuePass(f).run())
        assertEquals(0, f.reports)
        assertTrue(f.sent.isEmpty())
    }

    @Test
    fun aReportAnsweredRevokedStopsForGood() {
        val f = Fake(1, mutableListOf(ok(), 410 to """{"detail":"device revoked"}"""))
        assertEquals(Outbox.Run.DONE, QueuePass(f).run())
        assertEquals(1, f.revokedCalls)
    }

    @Test
    fun aReportThatGotNoAnswerIsSentByTheNextPass() {
        val f = Fake(1, mutableListOf(ok(), java.io.IOException("dropped")))
        assertEquals(Outbox.Run.RETRY, QueuePass(f).run())
        assertTrue(f.pending)
        f.answers += 200 to "{}"
        assertEquals(Outbox.Run.DONE, QueuePass(f).run())
        assertEquals(2, f.reports)
        assertFalse(f.pending)
    }

    @Test
    fun anOldServerWithoutTheReportIsLeftAlone() {
        val f = Fake(1, mutableListOf(ok(), 404 to """{"detail":"Not Found"}"""))
        assertEquals(Outbox.Run.DONE, QueuePass(f).run())
        assertFalse(f.pending)
        assertEquals(0, f.revokedCalls)
    }

    @Test
    fun aLogRecordAlreadyThereIsDroppedAndAGapStops() {
        val f = Fake(3, mutableListOf(ok(), 409 to """{"detail":{"error":"counter out of order","expected":5}}""", ok(), 200 to "{}"))
        assertEquals(Outbox.Run.DONE, QueuePass(f).run())
        assertTrue(f.queue.isEmpty())
        val g = Fake(2, mutableListOf(ok(), 409 to """{"detail":{"error":"counter out of order","expected":1}}"""))
        assertEquals(Outbox.Run.DONE, QueuePass(g).run())
        assertEquals(1, g.queue.size)
        assertEquals(0, g.reports)
    }

    @Test
    fun serverTroubleIsTriedAgainLater() {
        val f = Fake(1, mutableListOf(503 to ""))
        assertEquals(Outbox.Run.RETRY, QueuePass(f).run())
        assertEquals(1, f.queue.size)
    }

    @Test
    fun theReportIsTheSameSmallRequestEveryTime() {
        assertEquals("""{"queue":"empty"}""", String(QueuePass.EMPTY_REPORT))
    }
}
