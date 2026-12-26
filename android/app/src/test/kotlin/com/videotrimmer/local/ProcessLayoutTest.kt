package com.videotrimmer.local

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * Which process each part of the app runs in (AndroidManifest.xml).
 *
 * The main process holds the keys of an open vault and ends on every lock.
 * Everything that must keep running while the vault is locked, the hidden
 * recorder above all, has to live elsewhere: in ":media", which is only
 * ever given a vault's public key. The recorder's state is read across
 * through [RecorderState], which must sit in the same process as the
 * recorder (it reads its fields) and must not be open to other apps.
 */
class ProcessLayoutTest {
    private val android = "http://schemas.android.com/apk/res/android"

    private val components: Map<String, org.w3c.dom.Element> by lazy {
        val f = listOf("src/main/AndroidManifest.xml", "app/src/main/AndroidManifest.xml", "android/app/src/main/AndroidManifest.xml")
            .map(::File).first { it.exists() }
        val doc = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }.newDocumentBuilder().parse(f)
        val app = doc.getElementsByTagName("application").item(0) as org.w3c.dom.Element
        val out = mutableMapOf<String, org.w3c.dom.Element>()
        for (tag in listOf("activity", "service", "provider")) {
            val list = app.getElementsByTagName(tag)
            for (i in 0 until list.length) {
                val e = list.item(i) as org.w3c.dom.Element
                out[e.getAttributeNS(android, "name")] = e
            }
        }
        out
    }

    private fun process(name: String): String? =
        components[name]?.getAttributeNS(android, "process")?.takeIf { it.isNotEmpty() }

    @Test
    fun `the recorder and everything that reads its state run in their own process`() {
        for (c in listOf(".RecorderService", ".RecorderState", ".AssistTriggerActivity", ".ReopenActivity")) {
            assertTrue("$c is declared", components.containsKey(c))
            assertEquals("$c runs in the recorder's process", ":media", process(c))
        }
    }

    @Test
    fun `the vault stays in the main process, which ends on lock`() {
        assertNull("MainActivity runs in the main process", process(".MainActivity"))
    }

    @Test
    fun `what keeps a restore running keeps the vault's process, and hears of the app being swiped away`() {
        val s = components[".SyncService"]!!
        assertNull("it keeps the process it runs in", process(".SyncService"))
        assertEquals("dataSync", s.getAttributeNS(android, "foregroundServiceType"))
        assertEquals("false", s.getAttributeNS(android, "exported"))
        // With stopWithTask, Android ends it without onTaskRemoved, and the
        // process stays.
        assertEquals("", s.getAttributeNS(android, "stopWithTask"))
    }

    @Test
    fun `the recorder's state is not open to other apps`() {
        assertEquals("false", components[".RecorderState"]!!.getAttributeNS(android, "exported"))
        assertEquals("false", components[".RecorderService"]!!.getAttributeNS(android, "exported"))
        assertEquals("false", components[".ReopenActivity"]!!.getAttributeNS(android, "exported"))
    }
}
