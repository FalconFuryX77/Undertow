package com.example.gesture_unlock

import java.math.BigInteger
import java.security.MessageDigest

/**
 * Ed25519 (RFC 8032, section 5.1), as its reference implementation (section
 * 6), for the locked phone's erase orders and receipts (Stage 4d). Android
 * offers Ed25519 only from Android 13, the app runs from Android 7, and a
 * library (BouncyCastle, Tink) would add far more than these lines.
 *
 * It is the textbook algorithm on BigInteger: not constant-time, and slow
 * (milliseconds to tens of milliseconds a signature). Fine here: [verify]
 * handles no secret, and [sign] is used once per erase, with the receipt
 * key, on a phone whose vault has just been erased. Checked against the
 * RFC's test vectors and against the Dart implementation (Ed25519Test).
 */
object Ed25519 {
    // BigInteger.TWO is Java 9 (Android 13); the app runs from Android 7.
    private val TWO: BigInteger = BigInteger.valueOf(2)
    private val p: BigInteger = TWO.pow(255) - BigInteger.valueOf(19)
    private val q: BigInteger = TWO.pow(252) + BigInteger("27742317777372353535851937790883648493")
    private val d: BigInteger = BigInteger.valueOf(-121665).multiply(BigInteger.valueOf(121666).modInverse(p)).mod(p)
    private val sqrtM1: BigInteger = TWO.modPow((p - BigInteger.ONE).divide(BigInteger.valueOf(4)), p)

    /** A point in extended coordinates (X, Y, Z, T). */
    private class P(val x: BigInteger, val y: BigInteger, val z: BigInteger, val t: BigInteger)

    private val g: P = run {
        val gy = BigInteger.valueOf(4).multiply(BigInteger.valueOf(5).modInverse(p)).mod(p)
        val gx = recoverX(gy, 0) ?: error("no base point")
        P(gx, gy, BigInteger.ONE, gx.multiply(gy).mod(p))
    }

    private fun sha512(vararg parts: ByteArray): ByteArray {
        val md = MessageDigest.getInstance("SHA-512")
        for (part in parts) md.update(part)
        return md.digest()
    }

    /** Little-endian bytes to a non-negative integer. */
    private fun le(b: ByteArray): BigInteger = BigInteger(1, b.reversedArray())

    private fun le32(n: BigInteger): ByteArray {
        val be = n.toByteArray()
        val out = ByteArray(32)
        for (i in be.indices) {
            val j = be.size - 1 - i
            if (i < 32) out[i] = be[j]
        }
        return out
    }

    private fun add(a: P, b: P): P {
        val two = TWO
        val aa = (a.y - a.x).multiply(b.y - b.x).mod(p)
        val bb = (a.y + a.x).multiply(b.y + b.x).mod(p)
        val c = two.multiply(a.t).multiply(b.t).multiply(d).mod(p)
        val dd = two.multiply(a.z).multiply(b.z).mod(p)
        val e = bb - aa
        val f = dd - c
        val gg = dd + c
        val h = bb + aa
        return P(e.multiply(f).mod(p), gg.multiply(h).mod(p), f.multiply(gg).mod(p), e.multiply(h).mod(p))
    }

    private fun mul(s0: BigInteger, p0: P): P {
        var s = s0
        var pt = p0
        var r = P(BigInteger.ZERO, BigInteger.ONE, BigInteger.ONE, BigInteger.ZERO)
        while (s.signum() > 0) {
            if (s.testBit(0)) r = add(r, pt)
            pt = add(pt, pt)
            s = s.shiftRight(1)
        }
        return r
    }

    private fun equal(a: P, b: P): Boolean =
        (a.x.multiply(b.z) - b.x.multiply(a.z)).mod(p).signum() == 0 &&
            (a.y.multiply(b.z) - b.y.multiply(a.z)).mod(p).signum() == 0

    private fun recoverX(y: BigInteger, sign: Int): BigInteger? {
        if (y >= p) return null
        val x2 = (y.multiply(y) - BigInteger.ONE).multiply((d.multiply(y).multiply(y) + BigInteger.ONE).modInverse(p)).mod(p)
        if (x2.signum() == 0) return if (sign != 0) null else BigInteger.ZERO
        var x = x2.modPow((p + BigInteger.valueOf(3)).divide(BigInteger.valueOf(8)), p)
        if ((x.multiply(x) - x2).mod(p).signum() != 0) x = x.multiply(sqrtM1).mod(p)
        if ((x.multiply(x) - x2).mod(p).signum() != 0) return null
        if (x.testBit(0) != (sign == 1)) x = p - x
        return x
    }

    private fun compress(pt: P): ByteArray {
        val zi = pt.z.modInverse(p)
        val x = pt.x.multiply(zi).mod(p)
        val y = pt.y.multiply(zi).mod(p)
        return le32(y.or(if (x.testBit(0)) BigInteger.ONE.shiftLeft(255) else BigInteger.ZERO))
    }

    private fun decompress(s: ByteArray): P? {
        if (s.size != 32) return null
        var y = le(s)
        val sign = if (y.testBit(255)) 1 else 0
        y = y.clearBit(255)
        val x = recoverX(y, sign) ?: return null
        return P(x, y, BigInteger.ONE, x.multiply(y).mod(p))
    }

    private fun expand(seed: ByteArray): Pair<BigInteger, ByteArray> {
        require(seed.size == 32) { "an Ed25519 seed is 32 bytes" }
        val h = sha512(seed)
        var a = le(h.copyOfRange(0, 32))
        a = a.and(BigInteger.ONE.shiftLeft(254).subtract(BigInteger.valueOf(8)))
        a = a.or(BigInteger.ONE.shiftLeft(254))
        return a to h.copyOfRange(32, 64)
    }

    fun publicKey(seed: ByteArray): ByteArray = compress(mul(expand(seed).first, g))

    fun sign(seed: ByteArray, message: ByteArray): ByteArray {
        val (a, prefix) = expand(seed)
        val pub = compress(mul(a, g))
        val r = le(sha512(prefix, message)).mod(q)
        val rs = compress(mul(r, g))
        val h = le(sha512(rs, pub, message)).mod(q)
        val s = (r + h.multiply(a)).mod(q)
        return rs + le32(s)
    }

    fun verify(publicKey: ByteArray, message: ByteArray, signature: ByteArray): Boolean {
        if (publicKey.size != 32 || signature.size != 64) return false
        val a = decompress(publicKey) ?: return false
        val rs = signature.copyOfRange(0, 32)
        val r = decompress(rs) ?: return false
        val s = le(signature.copyOfRange(32, 64))
        if (s >= q) return false
        val h = le(sha512(rs, publicKey, message)).mod(q)
        return equal(mul(s, g), add(r, mul(h, a)))
    }
}
