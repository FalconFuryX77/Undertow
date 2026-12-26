package com.videotrimmer.local

import android.graphics.ImageFormat
import android.media.Image
import android.media.ImageReader
import android.os.Handler
import android.view.Surface

/**
 * Gives each photo its own picture. A camera's reader hands out whatever was
 * put into it, so also the picture of an earlier photo that was given up and
 * came after all. A picture is told by the time of its exposure: the camera
 * says it when it takes the photo ([exposed]) and writes it on the picture.
 * One that comes before that was said waits here until it is.
 *
 * As long as no earlier picture can still come, no time is needed: the next
 * one is the photo's, also on a phone whose times don't agree.
 *
 * What is nobody's goes to [drop], at once.
 */
class PhotoMatch<T>(private val drop: (T) -> Unit) {
    private var number = 0
    private var then: ((T) -> Unit)? = null
    private var at: Long? = null

    /** Pictures of photos given up that may still come. */
    private var owed = 0

    /** What came before the camera said when it took the photo now waited for. */
    private val early = LinkedHashMap<Long, T>()

    /** A photo is asked for: [then] gets its picture. The photo's number, for the others. */
    @Synchronized
    fun ask(then: (T) -> Unit): Int {
        check(this.then == null) { "one photo at a time" }
        this.then = then
        at = null
        return ++number
    }

    /** The camera took [photo] at [at]. */
    @Synchronized
    fun exposed(photo: Int, at: Long) {
        if (photo != number || then == null) return // of one given up
        this.at = at
        val mine = early.remove(at)
        dropEarly()
        if (mine != null) give(mine)
    }

    /** A picture that was taken at [at] has come. */
    @Synchronized
    fun came(at: Long, picture: T) {
        if (then == null) late(picture)
        else if (owed == 0 || this.at == at) give(picture)
        else if (this.at == null) early.put(at, picture)?.let(::late)
        else late(picture)
    }

    /** Nothing waits for [photo] any more. [mayStillCome]: its picture might. */
    @Synchronized
    fun giveUp(photo: Int, mayStillCome: Boolean) {
        if (photo != number || then == null) return
        then = null
        dropEarly()
        if (mayStillCome) owed++
    }

    private fun dropEarly() {
        early.values.forEach(::late)
        early.clear()
    }

    private fun late(picture: T) {
        drop(picture)
        if (owed > 0) owed--
    }

    private fun give(picture: T) {
        val to = then ?: return
        then = null
        to(picture)
    }
}

/**
 * A reader of photos that gives each its own picture. Pictures are taken out
 * as they come, asked for or not: a camera stops for want of room if they
 * stay.
 */
class PhotoReader<T> private constructor(
    val width: Int,
    val height: Int,
    format: Int,
    on: Handler,
    drop: (T) -> Unit,
    private val take: (Image) -> T,
) {
    companion object {
        /** JPEGs, copied out of the reader. */
        fun jpeg(width: Int, height: Int, on: Handler) = PhotoReader(width, height, ImageFormat.JPEG, on, { b: ByteArray -> b.fill(0) }) { img ->
            img.use {
                val buf = it.planes[0].buffer
                ByteArray(buf.remaining()).also { b -> buf.get(b) }
            }
        }

        /** The sensor's own pictures. Who asked for one closes it. */
        fun raw(width: Int, height: Int, on: Handler) =
            PhotoReader<Image>(width, height, ImageFormat.RAW_SENSOR, on, { it.close() }) { it }
    }

    private val open = Any() // held while a picture is read: its memory goes when the reader is closed
    private val reader = ImageReader.newInstance(width, height, format, 2)
    val surface: Surface get() = reader.surface
    val match = PhotoMatch(drop)

    init {
        reader.setOnImageAvailableListener({ r ->
            synchronized(open) {
                try {
                    r.acquireNextImage()?.let {
                        val at = it.timestamp
                        match.came(at, take(it))
                    }
                } catch (_: IllegalStateException) {
                    // Closed meanwhile.
                }
            }
        }, on)
    }

    fun close() = synchronized(open) { reader.close() }
}
