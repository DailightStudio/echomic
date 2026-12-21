package com.dailightstudio.echomic

import android.content.Context
import android.os.StatFs
import java.io.File

/** The recordings directory rules shared by live recording ([AudioEnginePlugin]) and file echo ([FileEchoPlugin]). */
internal object RecordingFiles {
    const val MIN_FREE_BYTES = 200L * 1024 * 1024

    fun dir(context: Context): File = File(context.filesDir, "recordings").apply { mkdirs() }

    fun hasFreeSpace(dir: File): Boolean = StatFs(dir.absolutePath).availableBytes >= MIN_FREE_BYTES

    /** `<stem>.<ext>`, or `<stem>_2.<ext>`, `_3`, ... : the first name not taken (never reuse a name). */
    fun uniqueFile(dir: File, stem: String, ext: String = "wav"): File {
        var file = File(dir, "$stem.$ext")
        var n = 2
        while (file.exists()) file = File(dir, "${stem}_${n++}.$ext")
        return file
    }
}
