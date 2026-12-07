package com.example.gesture_unlock

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.net.ServerSocket
import java.net.URL
import kotlin.concurrent.thread

/**
 * The background job's requests end by their deadline even when the other
 * end stops reading mid-upload (seen on the emulator: the queue stalled with
 * the job blocked in a socket write after a lock ended the process
 * mid-upload).
 */
class OutboxHttpTest {
    // Without the deadline this test never ends: JUnit fails it at 20 s.
    @Test(timeout = 20_000)
    fun aConnectionThatStopsReadingIsCutAtTheDeadline() {
        ServerSocket(0).use { server ->
            // Accepts, then never reads: the phone's write fills the buffers and blocks.
            val held = mutableListOf<java.net.Socket>()
            thread(isDaemon = true) { held.add(server.accept()) }
            val data = ByteArray(32 shl 20) // far more than any socket buffer
            val t0 = System.nanoTime()
            try {
                OutboxHttp.send(URL("http://127.0.0.1:${server.localPort}/v1/pieces/x"), null, "PUT", data, emptyMap(), deadlineMs = 1500)
                fail("a request the other end never read must not succeed")
            } catch (_: Exception) {
            }
            val ms = (System.nanoTime() - t0) / 1_000_000
            assertTrue("ended after $ms ms, deadline 1500 ms", ms in 1000..10_000)
            held.forEach { it.close() }
        }
    }

    @Test
    fun anOrdinaryRequestGetsItsAnswer() {
        ServerSocket(0).use { server ->
            thread(isDaemon = true) {
                server.accept().use { s ->
                    val inp = s.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                    var len = 0
                    var close = false
                    while (true) {
                        val line = inp.readLine() ?: break
                        if (line.isEmpty()) break
                        if (line.startsWith("Content-Length:", ignoreCase = true)) len = line.substringAfter(':').trim().toInt()
                        if (line.equals("Connection: close", ignoreCase = true)) close = true
                    }
                    repeat(len) { inp.read() }
                    val body = if (close) "closed" else "kept"
                    s.getOutputStream().write("HTTP/1.1 201 Created\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body".toByteArray())
                }
            }
            val (code, body) = OutboxHttp.send(URL("http://127.0.0.1:${server.localPort}/v1/log"), null, "POST", ByteArray(1000), mapOf("Content-Type" to "application/json"))
            assertEquals(201, code)
            assertEquals("the connection is not kept for reuse", "closed", body)
        }
    }

    @Test
    fun theDeadlineGrowsWithTheSize() {
        assertEquals(60_000L, OutboxHttp.deadlineFor(0))
        assertEquals(60_000L + 8 * 1024, OutboxHttp.deadlineFor(1 shl 20))
    }
}
