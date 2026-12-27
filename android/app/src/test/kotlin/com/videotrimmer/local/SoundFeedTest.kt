package com.videotrimmer.local

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.util.ArrayDeque
import java.util.Collections
import java.util.IdentityHashMap
import kotlin.random.Random

/**
 * Sound on its way to an encoder that is busy, stuck or broken: nothing is
 * lost that needn't be, what is lost is counted, and nothing stays in memory.
 */
class SoundFeedTest {
    private companion object {
        const val RATE = 8000
        const val BLOCK = SoundFeed.BLOCK * 2
        const val MAX = SoundFeed.SECONDS * RATE * 2

        fun number(frame: Long) = (frame % 32000 + 1).toShort()

        fun of(frames: LongRange): ByteArray = ByteBuffer.allocate((frames.last - frames.first + 1).toInt() * 2).order(ByteOrder.LITTLE_ENDIAN)
            .apply { for (f in frames) putShort(number(f)) }.array()
    }

    /** Records sound by a clock that only [record] moves on. Each moment has its number in it, and none is 0. */
    private class Mic(private val holds: Int = 4 * RATE) : SoundSource {
        private val lock = Object()
        private val buffer = ArrayDeque<Long>()
        private var frames = 0L
        private var gone = false
        var lost = 0L
        var fails = false

        /** So many moments that were recorded haven't arrived yet. */
        @Volatile var late = 0

        /** How long each answer takes. */
        @Volatile var slowMs = 0L

        /** Its times are so many moments behind. */
        @Volatile var behind = 0

        /** It doesn't answer, whether asked to wait or not. */
        @Volatile var dead = false
        val seen: MutableSet<ByteArray> = Collections.newSetFromMap(IdentityHashMap())

        override var atUs = 0L
        override val nowUs: Long get() = synchronized(lock) { frames * 1_000_000 / RATE }
        val waiting: Int get() = synchronized(lock) { buffer.size }

        fun record(ms: Int) = synchronized(lock) {
            repeat(ms * RATE / 1000) {
                if (buffer.size < holds) buffer.add(frames) else lost++
                frames++
            }
            lock.notifyAll()
        }

        fun stop() = synchronized(lock) {
            gone = true
            lock.notifyAll()
        }

        override fun read(into: ByteArray, wait: Boolean): Int = synchronized(lock) {
            seen.add(into)
            if (slowMs > 0) lock.wait(slowMs)
            while ((dead || wait && (buffer.size - late) * 2 < into.size) && !fails && !gone) lock.wait(20)
            if (fails || gone) return -3
            val n = minOf(into.size / 2, buffer.size - late)
            if (n > 0) atUs = (buffer.first() - behind) * 1_000_000 / RATE
            val b = ByteBuffer.wrap(into).order(ByteOrder.LITTLE_ENDIAN)
            repeat(n) { b.putShort(number(buffer.poll()!!)) }
            n * 2
        }
    }

    /** Takes 1500 moments at a time, if it takes any. */
    private class Encoder(@Volatile var takes: Boolean = true) : SoundEncoder {
        @Volatile var breaks = false
        @Volatile var ended = false
        val got = ByteArrayOutputStream()
        val seen: MutableSet<ByteArray> = Collections.newSetFromMap(IdentityHashMap())

        /** When each moment was recorded, as it was told. */
        val times = ArrayList<Long>()

        override fun give(pcm: ByteArray, from: Int, atUs: Long): Int {
            check(!breaks) { "broken" }
            if (!takes) return 0.also { Thread.sleep(2) }
            seen.add(pcm)
            val n = minOf(3000, pcm.size - from)
            got.write(pcm, from, n)
            repeat(n / 2) { times.add(atUs + it * 1_000_000L / RATE) }
            return n
        }

        override fun end(atUs: Long): Boolean {
            if (!takes) Thread.sleep(2) else ended = true
            return takes
        }
    }

    private val mic = Mic()
    private val failures = Collections.synchronizedList(ArrayList<String>())

    private fun feed(mic: Mic, encoder: Encoder) = SoundFeed(mic, encoder, RATE, 2) { failures.add(it.message) }.apply { start() }

    private fun until(what: String, ok: () -> Boolean) {
        val end = System.nanoTime() + 10_000_000_000
        while (!ok()) {
            assertTrue("waited too long: $what", System.nanoTime() < end)
            Thread.sleep(1)
        }
    }

    /** Records [ms], and lets the feed read as much of it as it has room for. */
    private fun SoundFeed.goOn(mic: Mic, ms: Int) = repeat(ms / 250) {
        mic.record(250)
        until("the microphone to be read") { mic.waiting * 2 < BLOCK || waiting + BLOCK > MAX }
    }

    /** What waits now: the very arrays. */
    private fun SoundFeed.queue(): List<ByteArray> {
        val q = SoundFeed::class.java.getDeclaredField("queue").apply { isAccessible = true }.get(this) as Collection<*>
        return q.map { b -> b!!.javaClass.getDeclaredField("pcm").apply { isAccessible = true }.get(b) as ByteArray }
    }

    private fun assertWiped(all: Collection<ByteArray>) = assertTrue("not wiped", all.isNotEmpty() && all.all { a -> a.all { it == 0.toByte() } })

    @Test
    fun `an encoder that takes nothing for three seconds costs no sound`() {
        val e = Encoder()
        val f = feed(mic, e)
        f.goOn(mic, 1000)
        e.takes = false
        f.goOn(mic, 3000)
        assertTrue("only ${f.waiting} bytes wait", f.waiting >= 2 * RATE * 2)
        e.takes = true
        f.goOn(mic, 1250)
        mic.record(30) // less than a block
        f.stop()
        mic.record(250) // it goes on until the last block is full
        assertTrue(f.join(5000))
        val frames = 5280L * RATE / 1000
        assertArrayEquals("all until then, and nothing after", of(0L until frames), e.got.toByteArray())
        assertEquals("each with its own time", (0L until frames).map { it * 1_000_000 / RATE }, e.times)
        assertTrue(e.ended)
        assertWiped(e.seen)
        assertWiped(mic.seen)
        assertEquals(emptyList<String>(), failures)
    }

    @Test
    fun `no more waits than it may, then the microphone keeps it, and what that has no room for is counted`() {
        val e = Encoder()
        val f = feed(mic, e)
        f.goOn(mic, 2000)
        until("the queue to be empty") { f.waiting == 0 }
        e.takes = false
        f.goOn(mic, 9000)
        repeat(36) { mic.record(250); Thread.sleep(1) }
        assertTrue("${f.waiting} wait", f.waiting in MAX - BLOCK..MAX)
        assertTrue("4 to 5 s lost, not ${mic.lost}", mic.lost in 3L * RATE..5L * RATE)
        val lostUs = mic.lost * 1_000_000 / RATE
        e.takes = true
        until("it to have caught up") { f.waiting == 0 && mic.waiting * 2 < BLOCK }
        f.goOn(mic, 4000)
        f.stop()
        mic.record(1000)
        assertTrue(f.join(5000))
        assertEquals("nothing else is lost", 24L * RATE - mic.lost, e.got.size() / 2L)
        val gaps = SoundGaps(RATE)
        val found = (0 until e.times.size - 1023 step 1024).sumOf { gaps.add(e.times[it]) }
        // To a block: that may have sound from before and after the gap in it.
        assertEquals(lostUs.toDouble(), found.toDouble(), SoundFeed.BLOCK * 1e6 / RATE)
        assertEquals(found, gaps.missingUs)
        assertWiped(e.seen)
    }

    @Test
    fun `told to stop with a full queue, the encoder still gets all of it, and what the microphone has`() {
        val e = Encoder(takes = false)
        val f = feed(mic, e)
        f.goOn(mic, 11_000)
        mic.record(1500)
        until("the queue to be full") { f.waiting + BLOCK > MAX }
        f.stop()
        assertEquals(12_500_000L, f.untilUs)
        assertFalse("it hasn't got it yet", f.join(50))
        mic.record(1500) // the microphone goes on: that is not for the recording
        e.takes = true
        assertTrue(f.join(5000))
        assertTrue(e.ended)
        assertArrayEquals(of(0L until 12_500L * RATE / 1000), e.got.toByteArray())
        assertEquals(0L, mic.lost)
        assertWiped(e.seen)
    }

    @Test
    fun `sound that the microphone delivers only after stop is waited for, until then and no longer`() {
        val e = Encoder()
        val f = feed(mic, e)
        f.goOn(mic, 2000)
        mic.late = 2500 * RATE / 1000
        mic.record(2500)
        f.stop()
        assertEquals(4_500_000L, f.untilUs)
        for (ms in listOf(2000, 1100, 300)) { // it comes in pieces
            assertFalse("it waits", f.join(100))
            mic.late = ms * RATE / 1000
        }
        assertFalse("it waits", f.join(100))
        mic.late = 0
        mic.record(100) // and it goes on
        assertTrue(f.join(700))
        assertArrayEquals(of(0L until 4500L * RATE / 1000), e.got.toByteArray())
        assertTrue(e.ended)
        assertWiped(e.seen)
    }

    @Test
    fun `what the microphone still holds arrives, however late its turn comes`() {
        val e = Encoder(takes = false)
        val f = feed(mic, e)
        f.goOn(mic, 11_000)
        mic.record(3000)
        f.stop()
        assertFalse(f.join(SoundFeed.LATE_MS + 200))
        mic.slowMs = 30 // the encoder is faster now, and waits for each bit
        e.takes = true
        assertTrue(f.join(5000))
        assertArrayEquals(of(0L until 14_000L * RATE / 1000), e.got.toByteArray())
    }

    @Test
    fun `sound that comes bit by bit after stop is waited for, but not for ever`() {
        val e = Encoder()
        val f = feed(mic, e)
        f.goOn(mic, 1000)
        mic.behind = 60 * RATE // its times never reach the end
        f.stop()
        val since = System.nanoTime()
        while (f.join(20).not()) {
            mic.record(20)
            assertTrue("it goes on and on", System.nanoTime() - since < 5_000_000_000)
        }
        val ms = (System.nanoTime() - since) / 1_000_000
        assertTrue("only $ms ms", ms > SoundFeed.LATE_MS - 100)
        assertTrue(e.ended)
        assertEquals("all that it read", mic.nowUs * RATE / 1_000_000 - mic.waiting, e.got.size() / 2L)
    }

    @Test
    fun `a microphone that gives nothing more after stop, or doesn't even answer, holds it up for a second`() {
        for (answers in listOf(true, false)) {
            val m = Mic()
            val e = Encoder()
            val f = feed(m, e)
            f.goOn(m, 1000)
            until("the queue to be empty") { f.waiting == 0 }
            m.dead = !answers
            m.late = 500 * RATE / 1000
            m.record(500)
            Thread.sleep(400) // that is before the end, and doesn't count
            val since = System.nanoTime()
            f.stop()
            until("the end") { e.ended }
            val ms = (System.nanoTime() - since) / 1_000_000
            assertTrue("$ms ms", ms in SoundFeed.LATE_MS - 100..SoundFeed.LATE_MS + 2000)
            m.stop()
            assertTrue(f.join(2000))
            assertTrue("what it gave is there", e.got.size() >= RATE * 2 - BLOCK)
            assertEquals(emptyList<String>(), failures)
        }
    }

    @Test
    fun `the end has time as long as something moves on, but not for ever, and none if nothing does`() {
        val stuck = EndLimit(5000)
        assertFalse(stuck.over(1_000_000, 7))
        assertFalse(stuck.over(1_005_000, 7))
        assertTrue(stuck.over(1_005_001, 7))

        val slow = EndLimit(5000)
        for (s in 0..15) assertFalse("$s s", slow.over(2_000_000L + s * 1000, s / 4L))
        assertTrue("fifteen seconds are enough", slow.over(2_015_001, 99))

        val stops = EndLimit(3000)
        assertFalse(stops.over(0, 1))
        assertFalse(stops.over(2900, 2))
        assertFalse(stops.over(5900, 2))
        assertTrue(stops.over(5901, 2))
    }

    @Test
    fun `what the encoder has taken shows that it moves on`() {
        val e = Encoder(takes = false)
        val f = feed(mic, e)
        f.goOn(mic, 3000)
        assertEquals(0L, f.taken)
        e.takes = true
        until("the queue to be empty") { f.waiting == 0 && f.taken == e.got.size().toLong() }
        assertTrue(f.taken >= 3000L * RATE / 1000 * 2 - BLOCK)
        f.quit()
        mic.stop()
        assertTrue(f.join(2000))
    }

    @Test
    fun `a phone that refuses the priority of sound still records`() {
        var asked = 0
        soundFirst { asked = it; throw SecurityException("no") }
        assertEquals(-16, asked)
    }

    @Test
    fun `an encoder that never takes anything again holds nothing up, and all is wiped`() {
        val e = Encoder(takes = false)
        val f = feed(mic, e)
        f.goOn(mic, 12_000)
        val waits = f.queue()
        assertTrue(waits.size * BLOCK + BLOCK > MAX)
        f.stop()
        assertFalse("it must not give up by itself", f.join(100))
        f.quit()
        assertTrue(f.join(2000))
        assertEquals(0, f.waiting)
        assertFalse(e.ended)
        assertWiped(waits)
        assertWiped(mic.seen)
    }

    @Test
    fun `ended at once, as at a lock, in the middle of it`() {
        val e = Encoder(takes = false)
        val f = feed(mic, e)
        f.goOn(mic, 3000)
        val waits = f.queue()
        f.quit()
        mic.stop()
        assertTrue(f.join(2000))
        assertWiped(waits)
        assertWiped(mic.seen)
        assertEquals(emptyList<String>(), failures)
    }

    @Test
    fun `an encoder that breaks is told of, and all is wiped`() {
        val e = Encoder(takes = false)
        val f = feed(mic, e)
        f.goOn(mic, 3000)
        val waits = f.queue()
        e.breaks = true
        until("the failure") { failures.isNotEmpty() }
        mic.stop()
        assertTrue(f.join(2000))
        assertEquals(listOf("broken"), failures)
        assertWiped(waits)
        assertWiped(mic.seen)
    }

    @Test
    fun `a microphone that breaks is told of, and what it gave before still arrives`() {
        val e = Encoder(takes = false)
        val f = feed(mic, e)
        f.goOn(mic, 3000)
        val had = 11 * BLOCK // all that are full; one of them is in the encoder's hands
        until("the last to be queued") { f.waiting == had - BLOCK }
        mic.fails = true
        mic.record(0)
        until("the failure") { failures.isNotEmpty() }
        e.takes = true
        assertTrue(f.join(2000))
        assertEquals(listOf("microphone read failed (-3)"), failures)
        assertArrayEquals(of(0L until had / 2L), e.got.toByteArray())
        assertTrue(e.ended)
        assertWiped(e.seen)
    }

    // ─── The microphone's own buffer ───────────────────────────────

    @Test
    fun `a phone that refuses a large buffer gets a smaller one, at last the least`() {
        val sizes = Microphone.sizes(16_384, 88_200)
        assertEquals(listOf(352_800, 176_400, 88_200, 16_384), sizes)
        assertEquals("never less than the least", listOf(400_000), Microphone.sizes(400_000, 88_200))
        assertEquals(352_800, Microphone.largest(sizes) { it })
        assertEquals("refused by null", 88_200, Microphone.largest(sizes) { n -> n.takeIf { it < 100_000 } })
        assertEquals("refused by throwing", 16_384, Microphone.largest(sizes) { require(it < 20_000); it })
        assertNull("there is none", Microphone.largest(sizes) { null as Int? })
    }

    /** What is asked for in [rounds]: P a picture, S sound; small where it doesn't wait. */
    private fun turns(rounds: Int, pictures: List<Got>, sounds: List<Got>?): Pair<String, Boolean> {
        val p = ArrayDeque(pictures)
        val s = ArrayDeque(sounds ?: emptyList())
        val asked = StringBuilder()
        val t = Turns(
            { asked.append(if (it > 0) 'P' else 'p'); p.poll() ?: Got.NOTHING },
            if (sounds == null) null else ({ asked.append(if (it > 0) 'S' else 's'); s.poll() ?: Got.NOTHING }),
        )
        repeat(rounds) { t.round() }
        return "$asked" to t.done
    }

    @Test
    fun `sound that has to catch up doesn't keep the pictures waiting`() {
        // Ten seconds of sound are ready at once.
        val (asked, done) = turns(108, List(108) { Got.ONE }, List(431) { Got.ONE })
        assertEquals("Pssss" + "pssss".repeat(107), asked)
        assertFalse(done)
    }

    @Test
    fun `several pieces of sound are taken for a picture, and only without any does it wait for one`() {
        val sounds = listOf(Got.ONE, Got.ONE, Got.ONE, Got.ONE, Got.NOTHING, Got.ONE)
        // After four pieces a fifth may be ready: the second round doesn't wait.
        assertEquals("Pssss" + "ps" + "Pss", turns(3, emptyList(), sounds).first)
    }

    @Test
    fun `after its last piece nothing more is asked of an encoder`() {
        val last = listOf(Got.ONE, Got.THE_LAST)
        assertEquals("the pictures end first", "PsPSSS" to true, turns(4, last, listOf(Got.NOTHING, Got.ONE, Got.ONE, Got.THE_LAST)))
        assertEquals("the sound ends first", "PssPP" to true, turns(4, listOf(Got.ONE) + last, last))
        assertEquals("no sound at all", "PP" to true, turns(4, last, null))
        assertEquals("one is still to come", "PsPSSSS" to false, turns(4, last, listOf(Got.NOTHING, Got.ONE)))
    }

    @Test
    fun `sound has the time that Android gives, or else follows what was before`() {
        val c = SoundClock(8000)
        assertEquals("ended just now", 744_000L, c.next(2048, 1_000_000, null))
        assertEquals(1_000_000L, c.next(2048, 5_000_000, null))
        // Moment 4000 was recorded at 1.3 s: the next is number 4096.
        assertEquals(1_312_000L, c.next(800, 9_000_000, 1_300_000_000, 4000))
        assertEquals(1_412_000L, c.next(800, 9_000_000, null))
    }

    @Test
    fun `if the microphone's buffer ran over, the gap is behind what it held, not before`() {
        // As measured: read until 1 s, then not for 6 s. It holds 4 s; Android's time is of the newest at once.
        val c = SoundClock(8000)
        assertEquals(0L, c.next(8000, 1_000_000, 1_000_000_000, 8000))
        val full = 8000L + 32_000
        val at = ArrayList<Long>()
        // Until Android records again its time is up to 100 ms too late.
        at.add(c.next(2000, 7_000_000, 7_095_000_000, full))
        repeat(15) { at.add(c.next(2000, 7_000_000, 7_010_000_000, full + 80)) }
        assertEquals("before the gap", (0 until 16).map { 1_000_000L + it * 250_000 }, at)
        assertEquals("behind it", 7_000_000L, c.next(80, 7_010_000, 7_010_000_000, full + 80))
        assertEquals(7_010_000L, c.next(800, 7_110_000, 7_110_000_000, full + 880))
    }

    @Test
    fun `a clock that runs a little differently makes no gap, however long it goes on`() {
        val c = SoundClock(8000)
        var last = c.next(800, 100_000, 100_000_000, 800)
        for (i in 2L..20_000) {
            val at = c.next(800, i * 100_010, i * 100_010_000, i * 800)
            assertEquals("at $i", 100_010.0, (at - last).toDouble(), 15.0)
            last = at
        }
    }

    // ─── What is missing ───────────────────────────────────────────

    private val frameUs = 1024 * 1e6 / 44100

    /** The times of [n] frames: later by [late] (its number) microseconds than evenly. */
    private fun missing(n: Int, late: (Int) -> Long): Pair<Long, SoundGaps> {
        val g = SoundGaps(44100)
        return (0 until n).sumOf { g.add(5_000_000 + Math.round(it * frameUs) + late(it)) } to g
    }

    @Test
    fun `gaps are counted once each, also two of them close together`() {
        assertEquals(0L, missing(3000) { 0 }.first)
        assertEquals(46_440.0, missing(300) { if (it < 100) 0 else 46_440 }.first.toDouble(), 2.0)
        assertEquals(500_000.0, missing(300) { if (it < 100) 0 else if (it < 105) 200_000 else 500_000 }.first.toDouble(), 2.0)
        assertEquals("near the start", 200_000.0, missing(300) { if (it < 3) 0 else 200_000 }.first.toDouble(), 2.0)
        val (all, g) = missing(3000) { it / 1000 * 100_000L }
        assertEquals(200_000.0, all.toDouble(), 4.0)
        assertEquals(all, g.missingUs)
    }

    @Test
    fun `times that are late for a moment, or a slow microphone, are no gap`() {
        assertEquals(0L, missing(300) { if (it in 100..110) 94_000 else 0 }.first)
        assertEquals("a second in all", 0L, missing(100_000) { it * 10L }.first)
        assertEquals("unsteady", 0L, missing(3000) { if (it % 2 == 0) 0 else 20_000 }.first)
    }

    @Test
    fun `what is missing at the end is counted, too, but not that the last comes a little late`() {
        fun atEnd(us: Long, late: (Int) -> Long = { 0 }) = missing(300, late).let { (_, g) ->
            g.end(5_000_000, 5_000_000 + Math.round(300 * frameUs) + us).also { assertEquals("counted", g.missingUs >= it, true) }
        }
        assertEquals(0L, atEnd(250_000))
        assertEquals(0L, atEnd(-50_000))
        assertEquals(2_000_000.0, atEnd(2_000_000).toDouble(), 2.0)
        assertEquals("a gap shortly before", 400_000.0, atEnd(400_000) { if (it < 295) 0 else 400_000 }.toDouble(), 2.0)
        assertEquals("one that is counted already isn't again", 0L, atEnd(400_000) { if (it < 200) 0 else 400_000 })
        assertEquals("no sound ever came", 9_000_000L, SoundGaps(44100).end(1_000_000, 10_000_000))
    }

    @Test
    fun `pictures that go on after the sound was told to stop have none, and that is counted`() {
        val stop = 5_000_000 + Math.round(300 * frameUs) // the sound is there until then
        fun atEnd(untilUs: Long?, lastPictureUs: Long) = missing(300) { 0 }.second.let { g ->
            SoundGaps.atEnd(g, 4_000_000, untilUs, 5_000_000, lastPictureUs).also { assertEquals("counted", it, g.missingUs) }
        }
        assertEquals(1_800_000.0, atEnd(stop, stop + 1_800_000).toDouble(), 2.0)
        assertEquals("not told", 0L, atEnd(stop, stop + 200_000))
        assertEquals("the last picture was before", 0L, atEnd(stop, stop - 400_000))
        assertEquals("nor does that take anything away", 2_000_000.0, atEnd(stop + 2_000_000, stop + 1_500_000).toDouble(), 2.0)
        assertEquals("not a video that was thrown away", 0L, atEnd(null, stop + 1_800_000))
        assertEquals("a video without sound", 0L, SoundGaps.atEnd(null, 0, null, 5_000_000, 9_000_000))
        assertEquals("no sound ever came: from the first picture to the last", 6_800_000L,
            SoundGaps.atEnd(SoundGaps(44100), 4_000_000, 10_000_000, 5_000_000, 11_800_000))
    }

    @Test
    fun `a part ends once the sound has caught up, or after three more pictures it could end at`() {
        val w = CutWait()
        assertTrue(w.over(10_000_000, 9_500_000))
        assertFalse(w.over(20_000_000, 15_000_000))
        assertTrue("caught up", w.over(21_000_000, 20_900_000))
        repeat(2) {
            assertEquals(listOf(false, false, false, true), (0..3).map { w.over(30_000_000L + it * 1_000_000, 15_000_000) })
        }
    }

    // ─── Told on in the file ───────────────────────────────────────

    private val dir: File = Files.createTempDirectory("sound").toFile()
    private val keys = RecordingFormat.newVaultKeyPair()

    private fun recording(v1: Boolean = false, vararg lost: Long): Recording {
        val file = File(dir, "${Random.nextInt()}.bin")
        val w = RecordingWriter(file, keys.first, v1)
        w.config(1000, 44100, 1, byteArrayOf(0x12, 8))
        w.frame(ByteArray(90) { 1 }, 0, 90)
        for (us in lost) {
            w.lost(us)
            w.frame(ByteArray(70) { 2 }, 0, 70)
        }
        w.finish()
        return RecordingReader.open(file, keys.first, keys.second)!!
    }

    @Test
    fun `a sound recording says how much is missing, and is whole all the same`() {
        assertEquals(0L, recording().missingUs)
        val r = recording(lost = longArrayOf(1_500_000, 40_000))
        assertEquals(1_540_000L, r.missingUs)
        assertEquals(listOf(90, 70, 70), r.frames.map { it.size })
        assertTrue(r.complete)
        val old = recording(true, 1_500_000)
        assertEquals("the old format has no such record", 0L, old.missingUs)
        assertTrue(old.complete)
    }

    @Test
    fun `and so does a video, which plays as it would without`() {
        fun video(name: String, vararg lost: Long): File {
            val f = File(dir, name)
            val w = SegmentWriter(f, keys.first)
            w.pending.write(ByteBuffer.allocate(9).put(RecordingFormat.REC_START.toByte()).putLong(0).array())
            val mime = "audio/mp4a-latm".toByteArray()
            w.pending.write(
                ByteBuffer.allocate(5 + mime.size + 11 + 6).put(RecordingFormat.REC_TRACK.toByte()).put(2).put(1).putShort(mime.size.toShort())
                    .put(mime).putInt(44100).putInt(1).putShort(0).put(1).putInt(2).put(0x12).put(8).array(),
            )
            for (i in 0 until 3) {
                w.pending.write(ByteBuffer.allocate(15).put(RecordingFormat.REC_SAMPLE.toByte()).put(2).put(1).putLong(i * 23_220L).putInt(50).array())
                w.pending.write(ByteArray(50) { i.toByte() })
                if (i < lost.size) w.pending.write(RecordingFormat.lost(lost[i]))
            }
            w.finish()
            return f
        }
        fun mp4(f: File) = Mp4Exporter.open(f, keys.first, keys.second)!!.use { it.read(1 shl 20) }
        val with = video("with", 700_000, 60_000)
        val scan = MediaScan.scan(with, keys.first, keys.second)!!
        assertEquals(760_000L, scan.missingUs)
        assertEquals(3, scan.count)
        assertTrue(scan.complete)
        assertEquals(0L, MediaScan.scan(video("without"), keys.first, keys.second)!!.missingUs)
        assertArrayEquals(mp4(video("other")), mp4(with))
    }
}
