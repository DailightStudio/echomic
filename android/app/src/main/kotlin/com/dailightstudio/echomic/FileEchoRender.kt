package com.dailightstudio.echomic

import java.io.File
import java.io.IOException
import java.util.concurrent.atomic.AtomicInteger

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

/** [code]: `done` (then [path] is set), `cancelled`, `unreadable`, `write_failed`, `no_space`. */
internal class FileEchoOutcome(val code: String, val path: String? = null)

/** [FileEchoRender.moveInto] ran out of space while copying. */
internal class NoSpaceException : IOException("no space left on device")

/**
 * One render's life cycle, shared by the main thread (cancel) and the render thread (finish). Exactly one of
 * [cancel] and [finish] wins: a cancel that wins frees the plugin's job slot at once even if the worker is stuck
 * in a blocking decoder open, and the worker then emits nothing and removes whatever it produced; a render that
 * finished first cannot be cancelled any more, so its `done` is never contradicted by a `cancelled`.
 */
internal class FileEchoJob {
    private val state = AtomicInteger(RUNNING)
    val isCancelled: Boolean get() = state.get() == CANCELLED

    /** Main thread. True if this call cancelled the job (the caller reports `cancelled`). */
    fun cancel(): Boolean = state.compareAndSet(RUNNING, CANCELLED)

    /** Render thread, once the outcome is known. True if the outcome may be reported. */
    fun finish(): Boolean = state.compareAndSet(RUNNING, FINISHED)

    private companion object {
        const val RUNNING = 0
        const val CANCELLED = 1
        const val FINISHED = 2
    }
}

internal object FileEchoRender {
    const val CHUNK_FRAMES = 4096
    const val MIN_SECONDS = 1
    const val MAX_SECONDS = 600
    const val TEMP_NAME = "echo_render.tmp"

    /** OfflineFx::kMinSampleRate / kMaxSampleRate (offline_fx.h); anything else cannot be rendered. */
    const val MIN_SAMPLE_RATE = 8000
    const val MAX_SAMPLE_RATE = 192000

    /** OfflineFx::kMaxTailSeconds: the echo/reverb tail written after the last input frame. */
    const val TAIL_SECONDS = 8

    /** When maxSeconds cuts the file, the last part of the input fades out so the dry signal does not click. */
    const val CAP_FADE_MS = 30

    /** Where [progress] stands when the input reaches the length its container gave. */
    private const val CLAIM_SHARE = 0.97

    /** The space asked for an input whose length is only the container's word: that length times this. */
    private const val CLAIM_MARGIN = 1.5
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

    /** Worst-case size of the 16-bit WAV for [seconds] of input plus the tail. */
    fun neededBytes(sampleRate: Int, channels: Int, seconds: Int): Long =
        sampleRate.toLong() * channels * 2 * (seconds + TAIL_SECONDS)

    /**
     * The seconds of input the free space is checked for, of at most [capSeconds]: the decoded length
     * ([decodedMs] > 0) when it is known; else the container's ([claimUs] > 0) with [CLAIM_MARGIN], an estimate
     * the audio can outrun; the cap when nothing is known. Asking for the cap refused a 10 s clip on a device
     * that had room for it. An input that outruns the estimate fails at the write, which is `no_space` too.
     */
    internal fun spaceSeconds(capSeconds: Int, claimUs: Long, decodedMs: Long): Int {
        val s = when {
            decodedMs > 0 -> Math.ceil(decodedMs / 1000.0)
            claimUs > 0 -> Math.ceil(claimUs / 1_000_000.0 * CLAIM_MARGIN)
            else -> return capSeconds
        }
        return minOf(capSeconds.toDouble(), s).toInt()
    }

    /**
     * Linear fade-out of the last [fadeFrames] frames before [capFrames], in place, for a chunk of [frames]
     * interleaved [ch]-channel frames that starts at global frame [startFrame]. The last frame keeps
     * 1/(fadeFrames+1) of its level, so the step to the silence after the cut is about one fade step.
     */
    fun fadeOutBeforeCap(buf: FloatArray, frames: Int, ch: Int, startFrame: Long, capFrames: Long, fadeFrames: Int) {
        if (fadeFrames <= 0) return
        val first = (capFrames - fadeFrames - startFrame).coerceAtLeast(0L)
        if (first >= frames) return
        for (f in first.toInt() until frames) {
            val g = (capFrames - (startFrame + f)).toFloat() / (fadeFrames + 1)
            for (c in 0 until ch) buf[f * ch + c] *= g
        }
    }

    /**
     * How far (0..1) the input is after [fed] frames, when it is said to hold [claim] frames (0 = unknown) and at
     * most [cap] are taken.
     *
     * [decoded]: the claim was counted by a whole decode, so it is the length: linear up to it (or the cap), all
     * of the scale, nothing held back.
     *
     * Otherwise the claim is the container's, an estimate: the audio can go on long after it, and only the cap is
     * certain. So the claim is not the end of the scale. Up to it the progress is linear and stops short of the
     * end ([CLAIM_SHARE], or the claim's share of the cap when that is more); past it the rest is spent evenly
     * per doubling of the audio, which keeps moving however far the real end is and gets to 1 only at the cap.
     * An input that ends before the cap is at 1 when it ends (the caller says so). Never goes back.
     */
    internal fun progress(fed: Long, claim: Long, cap: Long, decoded: Boolean = false): Double {
        val f = fed.coerceIn(0L, cap).toDouble()
        if (claim <= 0 || claim >= cap) return f / cap
        if (decoded) return minOf(f / claim, 1.0)
        val atClaim = maxOf(CLAIM_SHARE, claim.toDouble() / cap)
        if (f <= claim) return f / claim * atClaim
        return atClaim + (1 - atClaim) * Math.log(f / claim) / Math.log(cap.toDouble() / claim)
    }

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
     * [onProgress] gets 0.0..0.99 whenever the whole percent of [progress] changes (the `done` event is the 1.0).
     * [decodedMs] is the input's length when a whole decode counted it (0 = not known): then it, not the
     * container's, is the length the progress and the space check go by.
     * [hasSpace] is asked, once the format is known and before the temp file exists, whether the expected size
     * ([spaceSeconds]) fits; no -> `no_space`. [diskFull] is asked when a write or the move fails: yes ->
     * `no_space` instead of `write_failed` (the sink only says "false", not why).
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
        hasSpace: (neededBytes: Long) -> Boolean = { true },
        rename: (File, File) -> Boolean = { a, b -> a.renameTo(b) },
        diskFull: () -> Boolean = { false },
        decodedMs: Long = 0,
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
            // A cancel during a long decoder open is only seen here: nothing was created yet but the source.
            if (isCancelled()) return FileEchoOutcome("cancelled")
            if (sr !in MIN_SAMPLE_RATE..MAX_SAMPLE_RATE || srcCh <= 0) return FileEchoOutcome("unreadable")
            val outCh = outChannels(srcCh)
            val capSeconds = clampSeconds(maxSeconds)
            val spaceFor = spaceSeconds(capSeconds, source.durationUs, decodedMs)
            if (!hasSpace(neededBytes(sr, outCh, spaceFor))) return FileEchoOutcome("no_space")
            sink = openSink(tmp, sr, outCh) ?: return FileEchoOutcome("write_failed")

            val capFrames = capSeconds.toLong() * sr
            // The container length is an estimate: decoded audio can be longer or shorter. Either length only
            // shapes the progress; whether the cap CUTS the input is decided on the frames actually decoded (below).
            val decoded = decodedMs > 0
            val claim = if (decoded) decodedMs * sr / 1000 else source.durationUs * sr / 1_000_000L
            val fadeFrames = minOf(capFrames, sr.toLong() * CAP_FADE_MS / 1000).toInt()
            val holdFrom = capFrames - fadeFrames
            // The last [fadeFrames] frames before the cap are held back, not fed: only once the cap is reached
            // and the decoder still has audio after it is it known that the cap is a cut and they must fade.
            val tail = FloatArray(fadeFrames * outCh)
            var tailN = 0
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
                val now = (holdFrom - fed).coerceIn(0L, n.toLong()).toInt()
                if (now > 0 && !sink.feed(chunk, now)) return writeFailure(diskFull)
                if (n > now) {
                    System.arraycopy(chunk, now * outCh, tail, tailN * outCh, (n - now) * outCh)
                    tailN += n - now
                }
                fed += n
                val pct = (progress(fed, claim, capFrames, decoded) * 99).toInt()
                if (pct > lastPct) {
                    lastPct = pct
                    onProgress(pct / 100.0)
                }
            }
            if (fed == 0L) return FileEchoOutcome("unreadable")
            if (isCancelled()) return FileEchoOutcome("cancelled")
            if (lastPct < 99) onProgress(0.99)  // the input ended before the cap: it is all in
            if (tailN > 0) {
                // Audio after the cap (or a lookahead that failed) = the cap cuts the input: fade. Otherwise the
                // file ended by itself at or before the cap and its end stays as it is.
                val cut = fed >= capFrames && try { source.read(inBuf) > 0 } catch (e: Exception) { true }
                if (cut) fadeOutBeforeCap(tail, tailN, outCh, holdFrom, capFrames, fadeFrames)
                if (!sink.feed(tail, tailN)) return writeFailure(diskFull)
            }
            if (!sink.finish()) return writeFailure(diskFull)
            if (isCancelled()) return FileEchoOutcome("cancelled")
            val dest = try {
                moveInto(tmp, destDir, stem, rename, diskFull)
            } catch (e: NoSpaceException) {
                return FileEchoOutcome("no_space")
            } ?: return FileEchoOutcome("write_failed")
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
     * A copy that fails for lack of space (ENOSPC in the exception, or [diskFull]) throws [NoSpaceException].
     */
    fun moveInto(
        tmp: File, destDir: File, stem: String, rename: (File, File) -> Boolean, diskFull: () -> Boolean = { false },
    ): File? {
        destDir.mkdirs()
        val dest = RecordingFiles.uniqueFile(destDir, stem)
        if (rename(tmp, dest)) return dest
        val part = File(destDir, dest.name + ".part")
        return try {
            tmp.copyTo(part, overwrite = true)
            if (part.renameTo(dest)) dest else { part.delete(); null }
        } catch (e: IOException) {
            val full = isNoSpace(e) || diskFull()  // asked before the partial copy frees its space again
            part.delete()
            if (full) throw NoSpaceException()
            null
        }
    }

    private fun writeFailure(diskFull: () -> Boolean) = FileEchoOutcome(if (diskFull()) "no_space" else "write_failed")

    /** ENOSPC / EDQUOT as the JDK reports them (`java.io.IOException: write failed: ENOSPC (No space left ...)`). */
    internal fun isNoSpace(e: IOException): Boolean {
        val m = e.message ?: return false
        return m.contains("ENOSPC") || m.contains("EDQUOT") || m.contains("No space left")
    }
}
