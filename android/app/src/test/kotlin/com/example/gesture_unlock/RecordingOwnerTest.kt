package com.example.gesture_unlock

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Test
import java.io.File
import java.nio.file.Files

/**
 * A staged recording's owner is found from the vaults' public keys alone,
 * so a vault's private key goes to Android only for its own files.
 */
class RecordingOwnerTest {
    private val dir: File = Files.createTempDirectory("owner").toFile()

    private fun staged(pub: ByteArray, v1: Boolean = false): File {
        val f = File(dir, "${System.nanoTime()}.bin")
        val w = RecordingWriter(f, pub, v1)
        w.config(1_000L, 44100, 1, byteArrayOf(0x12, 0x10))
        w.frame(ByteArray(200) { it.toByte() }, 0, 200)
        w.finish()
        return f
    }

    @Test
    fun `a v2 file names its owner among the public keys`() {
        val (pubA, privA) = RecordingFormat.newVaultKeyPair()
        val (pubB, _) = RecordingFormat.newVaultKeyPair()
        val f = staged(pubA)
        assertEquals(1, SegmentReader.owner(f, listOf(pubB, pubA)))
        assertEquals(0, SegmentReader.owner(f, listOf(pubA)))
        // And that pair really opens it.
        assertNotNull(SegmentReader.open(f, pubA, privA)?.also { it.close() })
    }

    @Test
    fun `another vault's v2 file is nobody's here`() {
        val (pubA, _) = RecordingFormat.newVaultKeyPair()
        val (pubB, _) = RecordingFormat.newVaultKeyPair()
        val (pubC, _) = RecordingFormat.newVaultKeyPair()
        assertEquals(SegmentReader.OWNER_NONE, SegmentReader.owner(staged(pubA), listOf(pubB, pubC)))
        assertEquals(SegmentReader.OWNER_NONE, SegmentReader.owner(staged(pubA), emptyList()))
    }

    @Test
    fun `a v1 file, or one that can't be read, needs the private keys to tell`() {
        val (pubA, _) = RecordingFormat.newVaultKeyPair()
        assertEquals(SegmentReader.OWNER_UNKNOWN, SegmentReader.owner(staged(pubA, v1 = true), listOf(pubA)))
        val empty = File(dir, "empty.bin").also { it.writeBytes(ByteArray(0)) }
        assertEquals(SegmentReader.OWNER_UNKNOWN, SegmentReader.owner(empty, listOf(pubA)))
        assertEquals(SegmentReader.OWNER_UNKNOWN, SegmentReader.owner(File(dir, "missing.bin"), listOf(pubA)))
    }

    @Test
    fun `random v2 salts are never taken for a v1 file`() {
        val (pubA, _) = RecordingFormat.newVaultKeyPair()
        repeat(300) {
            assertEquals(0, SegmentReader.owner(staged(pubA), listOf(pubA)))
        }
    }
}
