package com.example.gesture_unlock

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The phone's Ed25519 (RFC 8032 test vectors, and signatures made by
 * Python's `cryptography`, which the server and Dart's implementation
 * agree with), and its check of an erase order (Stage 4d).
 */
class Ed25519Test {
    private fun h(s: String) = ByteArray(s.length / 2) { s.substring(2 * it, 2 * it + 2).toInt(16).toByte() }

    private val vectors = listOf(
        // RFC 8032 7.1, test 1 and test 2.
        Triple(
            "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
            "",
            "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a" to
                "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b",
        ),
        Triple(
            "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
            "72",
            "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c" to
                "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00",
        ),
    )

    @Test
    fun theRfcVectors() {
        for ((seed, msg, expected) in vectors) {
            val (pub, sig) = expected
            assertArrayEquals(h(pub), Ed25519.publicKey(h(seed)))
            assertArrayEquals(h(sig), Ed25519.sign(h(seed), h(msg)))
            assertTrue(Ed25519.verify(h(pub), h(msg), h(sig)))
        }
    }

    @Test
    fun anyChangeIsRefused() {
        val (seed, msg, expected) = vectors[1]
        val (pub, sig) = expected
        val s = h(sig)
        for (i in listOf(0, 31, 32, 63)) {
            val bad = s.copyOf().also { it[i] = (it[i].toInt() xor 1).toByte() }
            assertFalse("signature byte $i", Ed25519.verify(h(pub), h(msg), bad))
        }
        assertFalse("another message", Ed25519.verify(h(pub), h("73"), s))
        assertFalse("another key", Ed25519.verify(Ed25519.publicKey(h(vectors[0].first)), h(msg), s))
        assertFalse("not a key", Ed25519.verify(ByteArray(31), h(msg), s))
        assertFalse("wrong length", Ed25519.verify(h(pub), h(msg), s.copyOf(63)))
        assertTrue(seed.isNotEmpty())
    }

    // Made by Python's cryptography with the recovery seed 01..20 (see the report).
    private val rpk = h("79b5562e8fe654f94078b112e8a98ba7901f853ae695bed7e0e3910bad049664")
    private val order = h(
        "00112233445566778899aabbccddeeffffeeddccbbaa998877665544332211000123456789abcdef0123456789abcdef" +
            "0001000051407bef0d7d55411f302d52c9166997a6ec0fcc727b967f5fc5db629b6ebdc543d618bf89bc18df50c3e41d1e85" +
            "cfc8e5ee0f044851465ac712a5e6eb01594f740b",
    )
    private val acct = "00112233445566778899aabbccddeeff"
    private val dev = "ffeeddccbbaa99887766554433221100"

    @Test
    fun anOrderIsCarriedOutOnlyForThisPhoneWithTheRecoveryKeyUntilItsDay() {
        val o = Orders.check(order, rpk, acct, dev, today = 20800)
        assertNotNull(o)
        assertEquals("0123456789abcdef0123456789abcdef", o!!.orderId)
        assertEquals(0, o.mode)
        assertNull("the day after its last day", Orders.check(order, rpk, acct, dev, today = 20801))
        assertNull("another device", Orders.check(order, rpk, acct, acct, today = 1))
        assertNull("another account", Orders.check(order, rpk, dev, dev, today = 1))
        assertNull("another key", Orders.check(order, Ed25519.publicKey(ByteArray(32)), acct, dev, today = 1))
        assertNull("too short", Orders.check(order.copyOf(117), rpk, acct, dev, today = 1))
        val noErase = order.copyOf().also { it[49] = 0 }
        assertNull("says no erase (and the signature no longer fits)", Orders.check(noErase, rpk, acct, dev, today = 1))
        val tampered = order.copyOf().also { it[40] = (it[40].toInt() xor 1).toByte() }
        assertNull("another order id", Orders.check(tampered, rpk, acct, dev, today = 1))
    }

    @Test
    fun theReceiptIsWhatPythonAndDartCheck() {
        val seed = ByteArray(32) { (101 + it).toByte() }
        val p = Eraser.Pending("https://x", emptyList(), false, null, "t", acct, dev, "0123456789abcdef0123456789abcdef", seed, 0)
        val expected = h(
            "00112233445566778899aabbccddeeffffeeddccbbaa998877665544332211000123456789abcdef0123456789abcdef0f" +
                "098f75ec220f7f2ee0e1af787795133c88f75aad798e226590b93c4c029c787c70bdbcefdda587eeeb1bb44dd48fd41c26" +
                "4fbd3946eece209061df5ad5882c06",
        )
        assertArrayEquals(expected, p.receipt(Eraser.STEPS_ALL))
        assertArrayEquals(h("da29e95b02e00ffa15645775fb1d2ba222a1943395eea06b94e2c057b7be69d0"), Ed25519.publicKey(seed))
        val back = Eraser.Pending.decode(p.encode())
        assertArrayEquals(seed, back.seed)
        assertEquals(p.orderId, back.orderId)
    }
}
