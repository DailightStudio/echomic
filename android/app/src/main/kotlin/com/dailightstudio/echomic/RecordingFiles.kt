package com.dailightstudio.echomic

import android.content.Context
import android.os.StatFs
import java.io.File

/** The recordings directory rules shared by live recording ([AudioEnginePlugin]) and file echo ([FileEchoPlugin]). */
internal object RecordingFiles {
    /** A recording (or file echo) is not started with less than this free. */
    const val MIN_FREE_BYTES = 200L * 1024 * 1024

    /** A running recording stops and is saved when the free space drops below this (checked by the native writer). */
    const val STOP_FREE_BYTES = 20L * 1024 * 1024

    fun dir(context: Context): File = File(context.filesDir, "recordings").apply { mkdirs() }

    /** [needBytes] more than the [MIN_FREE_BYTES] margin is free in the filesystem holding [dir]. */
    fun hasFreeSpace(dir: File, needBytes: Long = 0L): Boolean =
        availableBytes(dir) >= MIN_FREE_BYTES + needBytes

    /** The filesystem holding [dir] is down to its last bytes: a write that just failed was most likely out of space. */
    fun isNearlyFull(dir: File): Boolean = availableBytes(dir) < 2L * 1024 * 1024

    /** StatFs throws on a path that does not exist (a folder that could not be made): ask the nearest existing parent. */
    private fun availableBytes(dir: File): Long {
        var d: File? = dir.absoluteFile
        while (d != null && !d.exists()) d = d.parentFile
        return try {
            StatFs((d ?: dir).absolutePath).availableBytes
        } catch (e: IllegalArgumentException) {
            Long.MAX_VALUE  // cannot tell: not "full"
        }
    }

    /**
     * Null when [dir] exists (made now if needed); else why not: `no_space` when the volume is down to its last
     * bytes ([nearlyFull]), otherwise `io_error`.
     */
    fun unusableReason(dir: File, nearlyFull: (File) -> Boolean = ::isNearlyFull): String? {
        if (dir.isDirectory || dir.mkdirs() || dir.isDirectory) return null
        return if (nearlyFull(dir)) "no_space" else "io_error"
    }

    /** `<stem>.<ext>`, or `<stem>_2.<ext>`, `_3`, ... : the first name not taken (never reuse a name). */
    fun uniqueFile(dir: File, stem: String, ext: String = "wav"): File {
        var file = File(dir, "$stem.$ext")
        var n = 2
        while (file.exists()) file = File(dir, "${stem}_${n++}.$ext")
        return file
    }
}
