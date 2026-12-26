package com.videotrimmer.local

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock

/** What Android said of a place: how old that is, how exact, and how fast the phone was moving. */
data class Fix(val ageMs: Long, val metres: Float?, val speed: Float?)

/** Which place a photo gets, and how often Android is asked for it. */
object PlaceRule {
    const val OFTEN_MS = 1_000L

    /**
     * Often enough once the place is known: on foot the phone has moved some
     * 15 m by then, about what a place is off anyway.
     */
    const val SELDOM_MS = 10_000L

    /** So long it is asked often, unless the place is [NEAR] enough before. */
    const val SEARCH_MS = 30_000L
    private const val NEAR = 25f

    /** Metres a second. Faster than this, ten seconds would be too far. */
    private const val FAST = 3f
    private const val WALKING = 1.5f
    private const val STILL = 0.5f

    fun askEvery(openMs: Long, best: Fix?): Long {
        val known = best != null && off(best) <= NEAR
        val fast = (best?.speed ?: 0f) > FAST
        return if (fast || (!known && openMs < SEARCH_MS)) OFTEN_MS else SELDOM_MS
    }

    /** Metres it may be off by now: as it was, and what the phone can have moved since. */
    private fun off(f: Fix): Float =
        (f.metres ?: 1000f) + (f.speed ?: WALKING).coerceAtLeast(STILL) * f.ageMs / 1000f

    /** Whether [new] says better than [old] where the phone is now. */
    fun better(new: Fix, old: Fix): Boolean = off(new) <= off(old)
}

/**
 * Where the phone is, for the in-vault camera. It listens while the camera
 * is open and keeps the best recent fix, so a photo (EXIF GPS) or a video
 * (the MP4's location) records where it was taken, as evidence of where it
 * came from. It only asks Android's own location service: nothing without
 * the location permission or with location turned off, and the app itself
 * makes no connection for it.
 */
class PlaceTracker(private val context: Context) {
    private val lm: LocationManager? = context.getSystemService(LocationManager::class.java)
    private val listener = object : LocationListener {
        override fun onLocationChanged(location: Location) {
            offer(location)
            pace()
        }

        // Android 10 and older call these, and have nothing of their own to
        // run for them: without them the app would end there.
        override fun onProviderEnabled(provider: String) = Unit
        override fun onProviderDisabled(provider: String) = Unit

        @Deprecated("Called by Android 9 and older")
        override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) = Unit
    }
    @Volatile private var best: Location? = null
    private var listening = false
    private var handler: Handler? = null
    private var since = 0L
    private var every = 0L
    private val paceLater = Runnable { pace() }

    val allowed: Boolean
        get() = granted(Manifest.permission.ACCESS_FINE_LOCATION) || granted(Manifest.permission.ACCESS_COARSE_LOCATION)

    private fun granted(p: String) = context.checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED

    /** Starts listening (callbacks on [looper]); a no-op without permission. */
    @SuppressLint("MissingPermission")
    @Synchronized
    fun start(looper: Looper) {
        val m = lm ?: return
        if (listening || !allowed) return
        for (p in providers(m)) runCatching { m.getLastKnownLocation(p) }.getOrNull()?.let { offer(it) }
        listening = true
        since = SystemClock.elapsedRealtime()
        every = 0
        handler = Handler(looper).also { it.postDelayed(paceLater, PlaceRule.SEARCH_MS) }
        pace()
    }

    @Synchronized
    fun stop() {
        handler?.removeCallbacks(paceLater)
        handler = null
        if (listening) runCatching { lm?.removeUpdates(listener) }
        listening = false
    }

    /**
     * Asks as often as is needed now. A new request takes the place of the
     * one before. Not after [stop], whatever still arrives: nothing would
     * end it.
     */
    @SuppressLint("MissingPermission")
    @Synchronized
    private fun pace() {
        val m = lm ?: return
        val h = handler ?: return
        val ms = PlaceRule.askEvery(SystemClock.elapsedRealtime() - since, best?.let { fix(it) })
        if (!listening || ms == every) return
        every = ms
        for (p in providers(m)) runCatching { m.requestLocationUpdates(p, ms, 0f, listener, h.looper) }
    }

    private fun providers(m: LocationManager) = runCatching { m.getProviders(true) }.getOrDefault(emptyList())

    /** The best fix from the last [MAX_AGE_MS], or null. */
    fun now(): Location? = best?.takeIf { ageMs(it) <= MAX_AGE_MS }

    private fun offer(l: Location) {
        val b = best
        if (b == null || PlaceRule.better(fix(l), fix(b))) best = l
    }

    private fun fix(l: Location) = Fix(
        ageMs(l).coerceAtLeast(0),
        if (l.hasAccuracy()) l.accuracy else null,
        if (l.hasSpeed()) l.speed else null,
    )

    private fun ageMs(l: Location) = (SystemClock.elapsedRealtimeNanos() - l.elapsedRealtimeNanos) / 1_000_000

    private companion object {
        const val MAX_AGE_MS = 10 * 60_000L
    }
}
