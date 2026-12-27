package com.videotrimmer.local

import java.io.ByteArrayOutputStream
import java.io.File
import java.util.ArrayDeque

/**
 * The staged files that are still being written. They must not be moved into
 * the vault, which would take half of one and shred the rest. Each writer
 * says for itself which are its own ([writer]), so that one that is slow to
 * end doesn't lose them when the next has begun.
 */
class FilesInUse {
    private val all = java.util.concurrent.ConcurrentHashMap.newKeySet<File>()

    val files: List<File> get() = all.toList()

    /** Takes the files its writer has in use now, in place of those before. */
    fun writer(): (List<File>) -> Unit {
        var mine = emptyList<File>()
        return { now ->
            synchronized(all) {
                all.addAll(now)
                all.removeAll((mine - now.toSet()).toSet())
                mine = now
            }
        }
    }
}

/**
 * A video's records on their way to the storage: sealed and written by a
 * thread of its own, so that one slow write costs no pictures, and cut into
 * parts, each a recording in itself ([RecordingFormat]), so that no file
 * gets too large. Every part opens with [prologue]: when it starts, where,
 * and its tracks.
 *
 * What waits to be written is in memory only, and only up to [queueBytes]:
 * then [flush] waits, and [stalledMs] says for how long in all.
 *
 * Used by one thread at a time; the writing thread is its own.
 */
class PartWriter(
    private val recKey: ByteArray,
    private val newFile: () -> File,
    /** Hears which files are being written: they must not be moved yet. */
    private val onWriting: (List<File>) -> Unit,
    private val partBytes: Long = RecordingRoom.PART_BYTES,
    private val queueBytes: Int = 64 * 1024 * 1024,
    /** A segment is written once this much has gathered, or a second has passed. */
    private val segmentBytes: Int = 512 * 1024,
    private val open: (File, ByteArray) -> SegmentWriter = { f, k -> SegmentWriter(f, k) },
    private val prologue: (part: Int) -> ByteArray,
) {
    private sealed class Job {
        class Segment(val plain: ByteArray) : Job()
        class NextPart(val file: File) : Job()
        object End : Job()
    }

    private val pending = ByteArrayOutputStream()
    private var lastFlush = System.nanoTime()

    private val lock = Object()
    private val queue = ArrayDeque<Job>()
    private var queued = 0L
    private var failure: Throwable? = null

    private var writer: SegmentWriter
    private var file: File = newFile()
    private val thread: Thread

    /** All its files, in order. */
    val files = ArrayList<File>()

    /** The part being written: 1 for the first. */
    var part = 1
        private set

    /** Bytes in the part being written, the ones still waiting included. */
    @Volatile var current = 0L
        private set

    /** Bytes in the largest part so far. */
    @Volatile var largest = 0L
        private set

    /** Bytes of all parts. */
    @Volatile var total = 0L
        private set

    @Volatile var stalledMs = 0L
        private set

    /** Bytes not written yet. */
    val waiting: Long get() = synchronized(lock) { queued }

    /** Time for the next part, at the next picture that stands on its own. */
    val full: Boolean get() = current + pending.size() >= partBytes

    init {
        onWriting(listOf(file))
        writer = open(file, recKey) // fails here, before anything is recorded
        files.add(file)
        pending.write(prologue(1))
        thread = Thread({ writeLoop() }, "video-storage").apply { start() }
    }

    /** Adds one whole record, in pieces. */
    fun record(vararg pieces: ByteArray) {
        for (p in pieces) pending.write(p)
        if (pending.size() >= segmentBytes) flush()
    }

    /** Hands over what has gathered, if a second has passed: a phone that dies loses no more. */
    fun flushIfDue() {
        if (pending.size() > 0 && System.nanoTime() - lastFlush > 1_000_000_000L) flush()
    }

    fun flush() {
        if (pending.size() == 0) return
        val plain = pending.toByteArray()
        pending.reset()
        lastFlush = System.nanoTime()
        current += plain.size
        total += plain.size
        largest = maxOf(largest, current)
        add(Job.Segment(plain), plain.size)
    }

    /** Ends this part and starts the next. */
    fun nextPart() {
        flush()
        val next = newFile()
        val old = files.last()
        onWriting(listOf(old, next))
        files.add(next)
        part++
        current = 0
        pending.write(prologue(part))
        add(Job.NextPart(next), 0)
    }

    /** Writes the rest and ends the last part. Throws what went wrong, if anything did. */
    fun finish() {
        var bad: Throwable? = null
        try {
            flush()
            add(Job.End, 0)
        } catch (e: Throwable) {
            bad = e // the thread has ended by itself
        }
        thread.join()
        synchronized(lock) { failure }?.let { throw it }
        bad?.let { throw it }
    }

    private fun add(job: Job, bytes: Int) {
        synchronized(lock) {
            if (queued > 0 && queued + bytes > queueBytes && failure == null) {
                val since = System.nanoTime()
                while (queued > 0 && queued + bytes > queueBytes && failure == null) lock.wait()
                stalledMs += (System.nanoTime() - since) / 1_000_000
            }
            failure?.let {
                (job as? Job.Segment)?.plain?.fill(0)
                throw it
            }
            queue.add(job)
            queued += bytes
            lock.notifyAll()
        }
    }

    private fun writeLoop() {
        try {
            while (true) {
                val job = synchronized(lock) {
                    while (queue.isEmpty()) lock.wait()
                    queue.remove()
                }
                when (job) {
                    is Job.Segment -> {
                        writer.write(job.plain) // wipes it
                        synchronized(lock) {
                            queued -= job.plain.size
                            lock.notifyAll()
                        }
                    }
                    is Job.NextPart -> {
                        writer.finish()
                        writer = open(job.file, recKey)
                        file = job.file
                        onWriting(listOf(job.file))
                    }
                    Job.End -> {
                        writer.finish()
                        return
                    }
                }
            }
        } catch (e: Throwable) {
            synchronized(lock) {
                failure = e
                for (j in queue) (j as? Job.Segment)?.plain?.fill(0)
                queue.clear()
                queued = 0
                lock.notifyAll()
            }
            try {
                writer.finish()
            } catch (_: Throwable) {
            }
        }
    }
}
