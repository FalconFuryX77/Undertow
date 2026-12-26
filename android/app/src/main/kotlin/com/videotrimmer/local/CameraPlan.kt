package com.videotrimmer.local

import kotlin.math.abs
import kotlin.math.min
import kotlin.math.roundToInt

/*
 * What the camera is asked for, worked out from what the phone offers. Plain
 * numbers in and out, so that it can be tested without a phone; CameraOffer.kt
 * reads the numbers. See docs/CAMERA_DESIGN.md.
 */

/** A size the camera can feed an encoder with, and the fastest it does so. */
data class VideoSize(val width: Int, val height: Int, val maxFps: Double)

/** What one camera offers for video. */
class CameraOffer(
    val sizes: List<VideoSize>,
    /** Frame rates its exposure can be held to (the upper ends of its ranges). */
    val rates: Set<Int>,
    /** 10 bits a colour (HLG), with a picture on the screen beside it. */
    val tenBit: Boolean = false,
)

/** What the phone's encoders offer. */
interface EncoderOffer {
    fun can(hevc: Boolean, width: Int, height: Int, fps: Int, tenBit: Boolean): Boolean

    /** Bits per second at most; a plan never asks for more. */
    fun maxBitRate(hevc: Boolean): Int
}

/** How a video is encoded. */
data class VideoPlan(
    val width: Int,
    val height: Int,
    val fps: Int,
    val hevc: Boolean,
    val bitRate: Int,
    val tenBit: Boolean = false,
)

/** How its sound is. */
data class SoundPlan(val rate: Int, val channels: Int, val bitRate: Int, val unprocessed: Boolean = false)

/** A size and frame rate, from the most to the least. */
private enum class Step(val width: Int, val height: Int, val fps: Int) {
    UHD60(3840, 2160, 60),
    UHD30(3840, 2160, 30),
    HD60(1920, 1080, 60),
    HD30(1920, 1080, 30),
    SD30(1280, 720, 30),
}

/** What the user chooses from. The names are kept in the vault: don't change them. */
enum class VideoLevel(val id: String) {
    SMALL("small"),
    STANDARD("standard"),
    HIGH("high"),
    BEST("best");

    /** Bits per second at each step it may take; H.265 for the upper two. */
    private val steps: Map<Step, Int>
        get() = when (this) {
            SMALL -> mapOf(Step.SD30 to 2_500_000)
            // As the app recorded before there were levels.
            STANDARD -> mapOf(Step.HD30 to 1920 * 1080 * 4, Step.SD30 to 1280 * 720 * 4)
            HIGH -> mapOf(Step.HD60 to 25_000_000, Step.HD30 to 15_000_000, Step.SD30 to 8_000_000)
            BEST -> mapOf(
                Step.UHD60 to 120_000_000, Step.UHD30 to 80_000_000,
                Step.HD60 to 50_000_000, Step.HD30 to 30_000_000, Step.SD30 to 12_000_000,
            )
        }

    /**
     * What to try, best first: only what both the camera and an encoder
     * offer. The first is what the level means on this phone; the others
     * are for a camera that refuses it all the same. Empty only if the
     * phone can't encode any of the camera's sizes.
     */
    fun plans(camera: CameraOffer, encoder: EncoderOffer, tenBit: Boolean = false): List<VideoPlan> {
        val out = ArrayList<VideoPlan>()
        for ((s, rate) in steps) {
            val size = camera.sizes.firstOrNull { it.width == s.width && it.height == s.height } ?: continue
            // A camera says 33.3 ms for 30 frames a second, or a hair more.
            if (s.fps > 30 && (size.maxFps < s.fps - 0.5 || s.fps !in camera.rates)) continue
            if (s.width > 1920 && size.maxFps < s.fps - 0.5) continue
            fun add(hevc: Boolean, ten: Boolean, bits: Int) {
                if (encoder.can(hevc, s.width, s.height, s.fps, ten)) {
                    out.add(VideoPlan(s.width, s.height, s.fps, hevc, min(bits, encoder.maxBitRate(hevc)), ten))
                }
            }
            if (this == HIGH || this == BEST) {
                if (tenBit && camera.tenBit) add(hevc = true, ten = true, bits = rate)
                add(hevc = true, ten = false, bits = rate)
                // H.264 needs about half as much again for the same picture.
                add(hevc = false, ten = false, bits = rate / 2 * 3)
            } else {
                add(hevc = false, ten = false, bits = rate)
            }
        }
        if (out.isEmpty()) other(camera, encoder)?.let { out.add(it) }
        return out
    }

    /** No usual size: the largest the phone can encode, up to 1080p. */
    private fun other(camera: CameraOffer, encoder: EncoderOffer): VideoPlan? {
        val ok = camera.sizes.filter {
            it.width.toLong() * it.height <= 1920L * 1080 && encoder.can(false, it.width, it.height, 30, false)
        }
        val wide = ok.filter { abs(it.width.toDouble() / it.height - 16.0 / 9) < 0.02 }
        val s = wide.ifEmpty { ok }.maxByOrNull { it.width.toLong() * it.height } ?: return null
        val rate = (s.width * s.height * 4).coerceIn(2_000_000, 12_000_000)
        return VideoPlan(s.width, s.height, 30, hevc = false, bitRate = min(rate, encoder.maxBitRate(false)))
    }

    /** The sound to try, best first. */
    fun sounds(unprocessed: Boolean): List<SoundPlan> {
        val plain = SoundPlan(44100, 1, 96_000)
        if (this == SMALL || this == STANDARD) return listOf(plain)
        val stereo = SoundPlan(48000, 2, 256_000)
        return listOfNotNull(stereo.copy(unprocessed = true).takeIf { unprocessed }, stereo, plain)
    }

    companion object {
        fun of(id: String?): VideoLevel = entries.firstOrNull { it.id == id } ?: STANDARD
    }
}

/** How large photos are. The names are kept in the vault: don't change them. */
enum class PhotoLevel(val id: String, private val maxPixels: Int, val quality: Int) {
    SMALL("small", 3_200_000, 85),
    STANDARD("standard", 12_600_000, 92),
    FULL("full", Int.MAX_VALUE, 98);

    /** [sizes]: width and height of each the camera offers. */
    fun pick(sizes: List<Pair<Int, Int>>): Pair<Int, Int> =
        if (this == FULL) sizes.maxBy { it.first.toLong() * it.second } else Sizes.pick(sizes, 4.0 / 3, maxPixels)

    companion object {
        fun of(id: String?): PhotoLevel = entries.firstOrNull { it.id == id } ?: STANDARD
    }
}

object Sizes {
    /** The largest size near [aspect] with at most [maxPixels] pixels. */
    fun pick(sizes: List<Pair<Int, Int>>, aspect: Double, maxPixels: Int): Pair<Int, Int> {
        require(sizes.isNotEmpty()) { "camera offers no sizes" }
        fun Pair<Int, Int>.pixels() = first.toLong() * second
        val fits = sizes.filter { it.pixels() <= maxPixels }
        val near = fits.filter { abs(it.first.toDouble() / it.second - aspect) < 0.02 }
        return (near.ifEmpty { fits }.ifEmpty { listOf(sizes.minBy { it.pixels() }) }).maxBy { it.pixels() }
    }
}

/** Where a recording is cut into parts, and when it has to stop. */
object RecordingRoom {
    /**
     * A part's size at most. No stored piece may pass 4 GB; at 2 GB, moving
     * a part into the vault needs no more than that a second time.
     */
    const val PART_BYTES = 2_000_000_000L

    /** Left free beside that. */
    const val SPARE_BYTES = 300L * 1024 * 1024

    /**
     * Whether to stop: what is [free] no longer holds the [largest] part so
     * far once more (it is copied into the vault before it is deleted).
     */
    fun mustStop(free: Long, largest: Long): Boolean = free < largest + SPARE_BYTES

    /**
     * Seconds until [mustStop], at [rate] bytes a second. [current]: the
     * size of the part being written; [largest]: of the largest so far.
     */
    fun secondsLeft(free: Long, largest: Long, current: Long, rate: Long, part: Long = PART_BYTES): Long {
        if (rate <= 0) return Long.MAX_VALUE
        val room = free - SPARE_BYTES
        if (room <= largest) return 0
        // Until this part is the largest, only the room shrinks...
        val a = (room - largest).toDouble() / rate
        if (current + a * rate <= largest) return a.toLong()
        // ...then what is needed grows as well...
        val b = (room - current).toDouble() / (2 * rate)
        if (current + b * rate <= part) return b.toLong()
        // ...until a part is full: none gets larger than that.
        return ((room - part).toDouble() / rate).toLong()
    }
}

/** A rectangle on the camera's sensor. */
data class Area(val left: Int, val top: Int, val right: Int, val bottom: Int) {
    val width: Int get() = right - left
    val height: Int get() = bottom - top
}

/** From a tap on the picture to the place on the sensor it shows. */
object FocusArea {
    /** How much of the picture's shorter side the area measured takes up. */
    private const val PART = 0.12

    /**
     * [x], [y]: the tap in the picture as it stands upright on the screen,
     * 0..1 from its top left. [base]: the part of the sensor the picture
     * comes from (all of it, or what a digital zoom leaves). [aspect]: the
     * stream's width by its height, on the sensor. [mirrored]: the front
     * camera, shown as in a mirror.
     */
    fun of(x: Double, y: Double, base: Area, aspect: Double, sensorOrientation: Int, mirrored: Boolean): Area {
        val u = (if (mirrored) 1 - x else x).coerceIn(0.0, 1.0)
        val v = y.coerceIn(0.0, 1.0)
        // The sensor's picture is turned clockwise by its orientation to
        // stand upright; this turns the tap back.
        val (sx, sy) = when ((sensorOrientation % 360 + 360) % 360) {
            90 -> v to 1 - u
            180 -> 1 - u to 1 - v
            270 -> 1 - v to u
            else -> u to v
        }
        // The stream shows the middle of the sensor in its own shape.
        val wide = base.width.toDouble() / base.height > aspect
        val w = if (wide) base.height * aspect else base.width.toDouble()
        val h = if (wide) base.height.toDouble() else base.width / aspect
        val cx = base.left + (base.width - w) / 2 + sx * w
        val cy = base.top + (base.height - h) / 2 + sy * h
        val half = min(w, h) * PART / 2
        val left = (cx - half).coerceIn(base.left.toDouble(), base.right - 2 * half)
        val top = (cy - half).coerceIn(base.top.toDouble(), base.bottom - 2 * half)
        return Area(left.roundToInt(), top.roundToInt(), (left + 2 * half).roundToInt(), (top + 2 * half).roundToInt())
    }
}

/** A lens: how wide it sees is its focal length by its sensor's width. */
data class Lens(val focalLength: Double, val sensorWidth: Double)

object Zoom {
    /** At most this much of a purely digital zoom is offered beyond the longest lens. */
    private const val DIGITAL = 10.0

    /**
     * The zoom at which each of [lenses] takes over, as the zoom of the
     * [main] one is 1: 0.6, 1, 3. Only those within [min]..[max].
     */
    fun stops(main: Lens, lenses: List<Lens>, min: Double, max: Double): List<Double> {
        fun reach(l: Lens) = l.focalLength / l.sensorWidth
        val all = lenses.map { (reach(it) / reach(main) * 10).roundToInt() / 10.0 } + 1.0
        // A phone's widest stop is often a hair below what it lets one set.
        return all.map { if (it < min && it > min - 0.1) min else it }
            .filter { it in min..max }.distinctBy { (it * 10).roundToInt() }.sorted()
    }

    /** The furthest zoom worth offering: [max] as the phone says, but not a blur. */
    fun furthest(stops: List<Double>, max: Double): Double = min(max, (stops.maxOrNull() ?: 1.0) * DIGITAL)
}
