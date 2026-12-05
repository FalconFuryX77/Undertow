package com.example.gesture_unlock

import org.junit.AfterClass
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.BeforeClass
import org.junit.Test
import java.io.File
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ServerSocket
import java.net.Socket
import java.net.URL
import java.security.KeyFactory
import java.security.KeyStore
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.PKCS8EncodedKeySpec
import java.util.Collections
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import kotlin.concurrent.thread

/**
 * The background job's certificate pinning (Stage 4b, N3) against real TLS
 * servers, directly and through a CONNECT proxy (Orbot's HTTP tunnel).
 *
 * The certificates are the TEST-ONLY ones in packages/sync_core/test/tls
 * (tool/make_test_tls.py). "impostor" has a certificate for the same names
 * from the same CA: a valid certificate, but not the server's key.
 */
class PinsTest {
    companion object {
        private val tls = File(System.getProperty("user.dir")).resolve("../../packages/sync_core/test/tls").canonicalFile
        private val pinsJson = tls.resolve("pins.json").readText()
        private fun pinText(label: String) = Regex("\"$label\": \"([^\"]+)\"").find(pinsJson)!!.groupValues[1]
        lateinit var right: Server
        lateinit var impostor: Server
        lateinit var selfmade: Server

        fun pin(label: String): ByteArray = Pins.decode(listOf(pinText(label))).single()

        /** A minimal HTTPS server: notes each request, answers 201. */
        class Server(label: String) {
            val requests: MutableList<String> = Collections.synchronizedList(mutableListOf())
            val socket = context(label).serverSocketFactory.createServerSocket(0, 50, java.net.InetAddress.getByName("127.0.0.1"))
            init {
                thread(isDaemon = true) {
                    while (!socket.isClosed) {
                        val c = try { socket.accept() } catch (_: Exception) { break }
                        thread(isDaemon = true) {
                            try {
                                c.use { serve(it) }
                            } catch (_: Exception) {
                                // a refused handshake ends here
                            }
                        }
                    }
                }
            }
            private fun serve(c: Socket) {
                val inp = c.getInputStream()
                val head = StringBuilder()
                while (!head.endsWith("\r\n\r\n")) {
                    val b = inp.read()
                    if (b < 0) return
                    head.append(b.toChar())
                }
                requests.add(head.lineSequence().first())
                val len = Regex("(?im)^content-length: *(\\d+)").find(head)?.groupValues?.get(1)?.toInt() ?: 0
                repeat(len) { inp.read() }
                val body = "{\"created\":true}"
                c.getOutputStream().write("HTTP/1.1 201 Created\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body".toByteArray())
                c.getOutputStream().flush()
            }
            val port get() = socket.localPort
            fun stop() = socket.close()
        }

        private fun pemBody(f: File) = f.readLines().filter { !it.startsWith("-----") }.joinToString("")

        fun context(label: String): SSLContext {
            val cert = CertificateFactory.getInstance("X.509")
                .generateCertificate(tls.resolve("$label.pem").inputStream()) as X509Certificate
            val key = KeyFactory.getInstance("EC")
                .generatePrivate(PKCS8EncodedKeySpec(java.util.Base64.getDecoder().decode(pemBody(tls.resolve("$label.key")))))
            val ks = KeyStore.getInstance("PKCS12").apply {
                load(null, null)
                setKeyEntry("k", key, CharArray(0), arrayOf(cert))
            }
            val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(ks, CharArray(0)) }
            return SSLContext.getInstance("TLS").apply { init(kmf.keyManagers, null, null) }
        }

        @BeforeClass
        @JvmStatic
        fun start() {
            right = Server("right")
            impostor = Server("impostor")
            selfmade = Server("selfmade")
        }

        @AfterClass
        @JvmStatic
        fun stop() {
            listOf(right, impostor, selfmade).forEach { it.stop() }
        }
    }

    /** An HTTP CONNECT proxy, as Orbot's tunnel port is. */
    class ConnectProxy : AutoCloseable {
        val socket = ServerSocket(0)
        val targets: MutableList<String> = Collections.synchronizedList(mutableListOf())
        init {
            thread(isDaemon = true) {
                while (!socket.isClosed) {
                    val c = try { socket.accept() } catch (_: Exception) { break }
                    thread(isDaemon = true) { serve(c) }
                }
            }
        }
        private fun serve(c: Socket) {
            val inp = c.getInputStream()
            val head = StringBuilder()
            while (!head.endsWith("\r\n\r\n")) {
                val b = inp.read()
                if (b < 0) return
                head.append(b.toChar())
            }
            val m = Regex("^CONNECT ([^ :]+):(\\d+) ").find(head) ?: return c.close()
            targets.add("${m.groupValues[1]}:${m.groupValues[2]}")
            val up = Socket(m.groupValues[1], m.groupValues[2].toInt())
            c.getOutputStream().write("HTTP/1.1 200 Connection established\r\n\r\n".toByteArray())
            thread(isDaemon = true) { try { up.getInputStream().copyTo(c.getOutputStream()) } catch (_: Exception) {} ; c.close() }
            try { inp.copyTo(up.getOutputStream()) } catch (_: Exception) {}
            up.close()
        }
        val port get() = socket.localPort
        override fun close() = socket.close()
    }

    private fun put(port: Int, pins: List<ByteArray>, proxy: Proxy? = null) = OutboxHttp.send(
        URL("https://127.0.0.1:$port/v1/pieces/${"ab".repeat(32)}"), proxy, "PUT", ByteArray(100),
        mapOf("Authorization" to "Bearer secret-token"), deadlineMs = 15_000, pins = pins,
    )

    @Test
    fun theRightServerIsReachedWithItsPinDirectlyAndThroughTheProxy() {
        assertEquals(201, put(right.port, listOf(pin("right"))).first)
        assertEquals(201, put(selfmade.port, listOf(pin("selfmade"))).first) // self-made certificate: the pin is the check
        ConnectProxy().use { p ->
            val via = Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", p.port))
            assertEquals(201, put(right.port, listOf(pin("right")), via).first)
            assertEquals(listOf("127.0.0.1:${right.port}"), p.targets)
        }
        // A backup pin: either key is accepted.
        assertEquals(201, put(right.port, listOf(pin("backup"), pin("right"))).first)
    }

    @Test
    fun theAttackAValidCertificateWithAnotherKeyIsRefusedBeforeTheTokenIsSent() {
        val before = impostor.requests.size
        for (via in listOf<Proxy?>(null, null)) {
            try {
                put(impostor.port, listOf(pin("right")), via)
                fail("a server with another key must be refused")
            } catch (e: Exception) {
                assertEquals("pin", OutboxHttp.refusal(e))
            }
        }
        ConnectProxy().use { p ->
            try {
                put(impostor.port, listOf(pin("right")), Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", p.port)))
                fail("refused through the proxy too")
            } catch (e: Exception) {
                assertEquals("pin", OutboxHttp.refusal(e))
            }
            assertEquals(1, p.targets.size)
        }
        assertEquals("the impostor never saw a request or the token", before, impostor.requests.size)
    }

    @Test
    fun withoutAPinAnUntrustedCertificateIsACertificateRefusalNotANetworkProblem() {
        try {
            put(selfmade.port, emptyList())
            fail("the JVM does not trust the test certificate")
        } catch (e: Exception) {
            assertEquals("cert", OutboxHttp.refusal(e))
        }
        assertNull(OutboxHttp.refusal(java.net.SocketTimeoutException("read timed out")))
        assertNull(OutboxHttp.refusal(java.net.ConnectException("refused")))
        assertTrue(selfmade.requests.isEmpty())
    }

    @Test
    fun pinsAreReadAsTheVaultWritesThem() {
        val urlSafe = pinText("right")
        val std = java.util.Base64.getEncoder().encodeToString(pin("right"))
        assertTrue(std.endsWith("="))
        assertEquals(1, Pins.decode(listOf(std)).size)
        assertTrue(Pins.decode(listOf(std)).single().contentEquals(Pins.decode(listOf(urlSafe)).single()))
        assertEquals(0, Pins.decode(listOf("abc", "", "!!!!")).size)
        // The pin of a certificate is what python and openssl compute.
        val cert = CertificateFactory.getInstance("X.509").generateCertificate(tls.resolve("right.pem").inputStream()) as X509Certificate
        assertTrue(Pins.of(cert).contentEquals(pin("right")))
    }
}
