package com.example.gesture_unlock

import com.example.gesture_unlock.TorProxy.Decision
import com.example.gesture_unlock.TorProxy.Reply
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * Where Tor traffic goes (P4, Stage 4b), with stand-ins for what Android
 * and Orbot say: Orbot is not installed on the test emulator, so the
 * broadcast itself (TorProxy.ask) is not run here.
 */
class TorProxyTest {
    private val orbot = "aa".repeat(32)
    private fun on(port: Int?, proxy: String? = null, sender: String? = null) = Reply("ON", port, proxy, sender)

    @Test
    fun thePortComesFromOrbotsAnswer() {
        assertEquals(Decision.Use(9150), TorProxy.decide(orbot, orbot, on(9150)))
        assertEquals(Decision.Use(8118), TorProxy.decide(orbot, null, on(8118)))
        // An Orbot that names the proxy instead of the port.
        assertEquals(Decision.Use(8119), TorProxy.decide(orbot, orbot, on(null, "http://127.0.0.1:8119")))
    }

    @Test
    fun noAnswerOrNotOnOrNoPortMeansNotRunningNeverAGuessedPort() {
        assertEquals(Decision.NotRunning, TorProxy.decide(orbot, orbot, null))
        assertEquals(Decision.NotRunning, TorProxy.decide(orbot, orbot, Reply("STARTING", 8118, null, null)))
        assertEquals(Decision.NotRunning, TorProxy.decide(orbot, orbot, Reply("OFF", 8118, null, null)))
        assertEquals(Decision.NotRunning, TorProxy.decide(orbot, orbot, on(null)))
        assertEquals(Decision.NotRunning, TorProxy.decide(orbot, orbot, on(70000)))
        assertEquals(Decision.NotRunning, TorProxy.decide(orbot, orbot, on(null, "http://10.0.0.5:8118")))
    }

    @Test
    fun anotherAppIsRefused() {
        // Not installed: whatever listens on the port is not Orbot.
        assertEquals(Decision.NotInstalled, TorProxy.decide(null, orbot, on(8118)))
        // An app under Orbot's name with another signing key than the one
        // seen when Tor was turned on.
        assertEquals(Decision.OtherApp, TorProxy.decide("bb".repeat(32), orbot, on(8118)))
        // Android 14 says the answer came from another app.
        assertEquals(Decision.OtherApp, TorProxy.decide(orbot, orbot, on(8118, sender = "com.evil.proxy")))
        assertEquals(Decision.Use(8118), TorProxy.decide(orbot, orbot, on(8118, sender = TorProxy.PACKAGE)))
    }

    @Test
    fun proxyAddressesAreReadStrictly() {
        assertEquals(8118, TorProxy.portOf("http://127.0.0.1:8118"))
        assertEquals(8118, TorProxy.portOf("127.0.0.1:8118"))
        assertEquals(8118, TorProxy.portOf("http://localhost:8118/"))
        assertNull(TorProxy.portOf("http://example.org:8118"))
        assertNull(TorProxy.portOf("socks5://127.0.0.1"))
        assertNull(TorProxy.portOf(null))
    }
}
