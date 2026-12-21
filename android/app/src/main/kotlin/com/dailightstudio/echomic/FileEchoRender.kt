package com.dailightstudio.echomic

import java.io.File
import java.io.IOException

/**
 * Pure part of "add echo to a file" (plan_grow_109 F2): decode chunks, feed an [EchoSink], write the result to a
 * temporary file and move it into the recordings directory only when complete, so the recordings list never sees a
 * half-written or cancelled `echo_*.wav`. No Android types: JVM unit tests drive it with fakes.
 */

/** Where the chunks go: native `OfflineFx` + `WavWriter` in production. All calls on the render thread. */
internal interface EchoSink {
    /** Echo + write [frames] interleaved frames of [buf] (may be modified). False on a write error. */
    fun feed(buf: FloatArray, frames: Int): Boolean

    /** Renders the tail, patches the header, closes the file. True only if the file is complete. */
    fun finish(): Boolean

    /** Always called last (also after [finish]); frees native state. */
    fun release()
}

/** [code]: `done` (then [path] is set), `cancelled`, `unreadable`, `write_failed`. */
internal class FileEchoOutcome(val code: String, val path: String? = null)

internal object FileEchoRender {
    const val CHUNK_FRAMES = 4096
    const val MIN_SECONDS = 1
    const val MAX_SECONDS = 600
    const val TEMP_NAME = "echo_render.tmp"
    private const val STEM_MAX = 60

    /** OfflineFx handles mono and stereo; anything wider is averaged to mono. */
    fun outChannels(srcChannels: Int): Int = if (srcChannels <= 2) maxOf(srcChannels, 1) else 1

    /** Averages [srcCh] interleaved channels of [frames] frames into mono [dst]. */
    fun downmixToMono(src: FloatArray, dst: FloatArray, frames: Int, srcCh: Int) {
        val inv = 1f / srcCh
        var s = 0
        for (f in 0 until frames) {
            var sum = 0f
            for (c in 0 until srcCh) sum += src[s++]
            dst[f] = sum * inv
        }
    }

    fun clampSeconds(requested: Int): Int = requested.coerceIn(MIN_SECONDS, MAX_SECONDS)

    /** `echo_<name without extension>`: no path characters, at most [STEM_MAX] chars, `echo_audio` when empty. */
    fun outputStem(displayName: String?): String {
        var base = (displayName ?: "").substringAfterLast('/').substringAfterLast('\\')
        val dot = base.lastIndexOf('.')
        if (dot > 0) base = base.substring(0, dot)
        val clean = base
            .map { if (it.isISOControl() || it in "\\/:*?\"<>|") ' ' else it }
            .joinToString("")
            .replace(Regex("\\s+"), " ")
            .trim()
            .trim('.')
            .take(STEM_MAX)
            .trim()
        return "echo_" + clean.ifEmpty { "audio" }
    }

    /**
     * Renders at most [maxSeconds] of the source (the file's own sample rate) into [tmp] and moves it to
     * `destDir/<stem>.wav` (unique name) after the sink finished. Whatever the outcome, [tmp] is gone unless it was
     * moved, and the source and the sink are released.
     *
     * [onProgress] gets 0.0..0.99 whenever the whole percent changes (the `done` event is the 1.0).
     */
    fun render(
        openSource: () -> PcmSource,
        openSink: (tmp: File, sampleRate: Int, channels: Int) -> EchoSink?,
        tmp: File,
        destDir: File,
        stem: String,
        maxSeconds: Int,
        isCancelled: () -> Boolean,
        onProgress: (Double) -> Unit,
        rename: (File, File) -> Boolean = { a, b -> a.renameTo(b) },
    ): FileEchoOutcome {
        tmp.delete()
        var source: PcmSource? = null
        var sink: EchoSink? = null
        try {
            source = try {
                openSource()
            } catch (e: Exception) {
                return FileEchoOutcome("unreadable")
            }
            val sr = source.sampleRate
            val srcCh = source.channels
            if (sr <= 0 || srcCh <= 0) return FileEchoOutcome("unreadable")
            val outCh = outChannels(srcCh)
            sink = openSink(tmp, sr, outCh) ?: return FileEchoOutcome("write_failed")

            val capFrames = clampSeconds(maxSeconds).toLong() * sr
            val dur = source.durationUs
            val total = if (dur > 0) minOf(capFrames, dur * sr / 1_000_000L).coerceAtLeast(1L) else capFrames
            val inBuf = FloatArray(CHUNK_FRAMES * srcCh)
            val mono = if (srcCh > 2) FloatArray(CHUNK_FRAMES) else null
            var fed = 0L
            var lastPct = -1
            while (fed < capFrames) {
                if (isCancelled()) return FileEchoOutcome("cancelled")
                val got = try {
                    source.read(inBuf)
                } catch (e: Exception) {
                    return FileEchoOutcome("unreadable")
                }
                if (got <= 0) break
                val n = minOf(got.toLong(), capFrames - fed).toInt()
                val chunk = if (mono != null) {
                    downmixToMono(inBuf, mono, n, srcCh)
                    mono
                } else {
                    inBuf
                }
                if (!sink.feed(chunk, n)) return FileEchoOutcome("write_failed")
                fed += n
                val pct = (minOf(fed.toDouble() / total, 1.0) * 99).toInt()
                if (pct != lastPct) {
                    lastPct = pct
                    onProgress(pct / 100.0)
                }
            }
            if (fed == 0L) return FileEchoOutcome("unreadable")
            if (isCancelled()) return FileEchoOutcome("cancelled")
            if (!sink.finish()) return FileEchoOutcome("write_failed")
            if (isCancelled()) return FileEchoOutcome("cancelled")
            val dest = moveInto(tmp, destDir, stem, rename) ?: return FileEchoOutcome("write_failed")
            return FileEchoOutcome("done", dest.absolutePath)
        } finally {
            try { sink?.release() } catch (_: Exception) {}
            try { source?.close() } catch (_: Exception) {}
            tmp.delete()  // no-op after a successful move
        }
    }

    /**
     * Puts the finished [tmp] at a free `<stem>.wav` in [destDir]. A rename is atomic; when it fails (different
     * filesystem) the copy goes to `<name>.part` first and is renamed, so no partial `.wav` is ever visible.
     */
    fun moveInto(tmp: File, destDir: File, stem: String, rename: (File, File) -> Boolean): File? {
        destDir.mkdirs()
        val dest = RecordingFiles.uniqueFile(destDir, stem)
        if (rename(tmp, dest)) return dest
        val part = File(destDir, dest.name + ".part")
        return try {
            tmp.copyTo(part, overwrite = true)
            if (part.renameTo(dest)) dest else { part.delete(); null }
        } catch (e: IOException) {
            part.delete()
            null
        }
    }
}
