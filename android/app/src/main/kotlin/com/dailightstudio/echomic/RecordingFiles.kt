package com.dailightstudio.echomic

import android.content.Context
import android.os.StatFs
import java.io.File

/** The recordings directory rules shared by live recording ([AudioEnginePlugin]) and file echo ([FileEchoPlugin]). */
internal object RecordingFiles {
    const val MIN_FREE_BYTES = 200L * 1024 * 1024

    fun dir(context: Context): File = File(context.filesDir, "recordings").apply { mkdirs() }

    /** [needBytes] more than the [MIN_FREE_BYTES] margin is free in the filesystem holding [dir]. */
    fun hasFreeSpace(dir: File, needBytes: Long = 0L): Boolean =
        StatFs(dir.absolutePath).availableBytes >= MIN_FREE_BYTES + needBytes

    /** The filesystem holding [dir] is down to its last bytes: a write that just failed was most likely out of space. */
    fun isNearlyFull(dir: File): Boolean = StatFs(dir.absolutePath).availableBytes < 2L * 1024 * 1024

    /** `<stem>.<ext>`, or `<stem>_2.<ext>`, `_3`, ... : the first name not taken (never reuse a name). */
    fun uniqueFile(dir: File, stem: String, ext: String = "wav"): File {
        var file = File(dir, "$stem.$ext")
        var n = 2
        while (file.exists()) file = File(dir, "${stem}_${n++}.$ext")
        return file
    }
}
