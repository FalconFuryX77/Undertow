package com.videotrimmer.local

import java.io.File

/** What the camera and the vault can still write on this phone. */
object PhoneStorage {
    @Volatile private var pretended: Long? = null

    /** The least a part has before it is ended for want of room. */
    @Volatile var leastPart = RecordingRoom.LEAST_PART
        private set

    /** Bytes free where [dir] is. [waiting]: the folder recordings wait in, if it is another one. */
    fun free(dir: File, waiting: () -> File = { dir }): Long {
        val all = pretended ?: return dir.usableSpace
        return all - (waiting().listFiles()?.sumOf { it.length() } ?: 0L)
    }

    /**
     * For a device test, in debug builds only ([VaultCamera] sees to that):
     * a phone with [free] bytes left, less what waits in the folder, without
     * filling a real one. What a vault grows by isn't counted. Null: the real one.
     */
    fun pretend(free: Long?, leastPart: Long?) {
        pretended = free
        this.leastPart = leastPart ?: RecordingRoom.LEAST_PART
    }
}
