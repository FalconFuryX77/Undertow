package com.example.gesture_unlock

/**
 * The locked phone's check of an erase order (Stage 4d), before anything
 * is destroyed. The format is server/app/orders.py's and
 * packages/sync_core/lib/src/orders.dart's:
 *
 *     account(16) | device(16) | order id(16) | mode(1) | flags(1)
 *     | valid until (u32 BE, days since 1970, UTC) | Ed25519 signature(64)
 *     signed over "undertow/erase-order/v1" | the first 54 bytes
 *
 * An order is carried out only if it was signed with the recovery public
 * key this phone was given while it held the recovery code, names this
 * phone's account and device, says erase, and its day has not passed by
 * this phone's clock. The server can hand out only what the recovery key
 * made; it can hold one back, or hand one out late (until its day).
 */
object Orders {
    val ORDER_TAG = "undertow/erase-order/v1".toByteArray()
    const val BODY = 54
    const val LENGTH = BODY + 64

    class Order(val account: String, val device: String, val orderId: String, val mode: Int, val erase: Boolean, val validUntilDay: Long)

    private fun hex(b: ByteArray) = b.joinToString("") { "%02x".format(it) }

    fun parse(b: ByteArray): Order? {
        if (b.size != LENGTH) return null
        val mode = b[48].toInt()
        if (mode != 0 && mode != 1) return null
        val day = ((b[50].toLong() and 0xff) shl 24) or ((b[51].toLong() and 0xff) shl 16) or
            ((b[52].toLong() and 0xff) shl 8) or (b[53].toLong() and 0xff)
        return Order(hex(b.copyOfRange(0, 16)), hex(b.copyOfRange(16, 32)), hex(b.copyOfRange(32, 48)), mode, b[49].toInt() and 1 == 1, day)
    }

    /** The order, if it may be carried out on this phone; null otherwise. [today]: days since 1970 (UTC). */
    fun check(b: ByteArray, recoveryPublicKey: ByteArray, account: String, device: String, today: Long): Order? {
        val o = parse(b) ?: return null
        if (o.account != account || o.device != device || !o.erase || today > o.validUntilDay) return null
        if (!Ed25519.verify(recoveryPublicKey, ORDER_TAG + b.copyOfRange(0, BODY), b.copyOfRange(BODY, LENGTH))) return null
        return o
    }
}
