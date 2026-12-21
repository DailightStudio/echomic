package com.dailightstudio.echomic

import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Waveform peaks for the MR card and the file echo sheet (plan_waveform_109). No Android types: JVM unit tests drive
 * it with fakes, like [FileEchoRender]. Runs on its own low-priority thread with its own decoder, never on the MR
 * transport.
 */

/**
 * Max-abs over all channels per block of `blockFrames` frames, in constant memory: at most [cap] blocks are held.
 * When full, neighbour pairs are merged (max) and the block size doubles, so any file length ends up in 2048..4096
 * blocks without knowing the duration up front (Android's `durationUs` may be 0).
 */
internal class PeakAccumulator(initialBlockFrames: Int = 256, private val cap: Int = 4096) {
    init {
        require(initialBlockFrames > 0) { "block size" }
        require(cap >= 2 && cap % 2 == 0) { "cap must be even" }
    }

    private val blocks = FloatArray(cap)
    private var curMax = 0f
    private var curFill = 0

    var blockFrames = initialBlockFrames
        private set

    /** Completed blocks (not counting a partial trailing one). */
    var blockCount = 0
        private set

    /** [buf] holds [frames] whole interleaved frames. */
    fun add(buf: FloatArray, frames: Int, channels: Int) {
        var i = 0
        var left = frames
        while (left > 0) {
            // One block at a time: a flat loop over its samples, the block bookkeeping once per block.
            val n = minOf(left, blockFrames - curFill)
            val end = i + n * channels
            var m = curMax
            while (i < end) {
                val a = Math.abs(buf[i++])
                if (a > m && a < Float.POSITIVE_INFINITY) m = a  // NaN and inf never win: a float WAV can hold both
            }
            curMax = m
            curFill += n
            left -= n
            if (curFill == blockFrames) push()
        }
    }

    private fun push() {
        blocks[blockCount++] = curMax
        curMax = 0f
        curFill = 0
        if (blockCount == cap) {
            val half = cap / 2
            for (j in 0 until half) blocks[j] = maxOf(blocks[2 * j], blocks[2 * j + 1])
            blockCount = half
            blockFrames *= 2
        }
    }

    /** [count] bytes (0..255, normalized to the loudest bucket), or null when no frame was added. */
    fun finish(count: Int): ByteArray? {
        require(count > 0) { "count" }
        if (curFill > 0) push()  // partial trailing block; cannot fill the array, push() merged a full one already
        val n = blockCount
        if (n == 0) return null
        val raw = FloatArray(count)
        for (i in 0 until count) {
            val from = (i.toLong() * n / count).toInt()
            val to = ((i + 1).toLong() * n / count).toInt()
            var m = 0f
            // n < count: several buckets share one block (`from` repeats); n >= count: max over the range.
            for (j in from until maxOf(to, from + 1)) if (blocks[j] > m) m = blocks[j]
            raw[i] = m
        }
        val top = raw.max()
        val out = ByteArray(count)
        if (top > 0f && top.isFinite()) for (i in 0 until count) out[i] = Math.round(raw[i] / top * 255f).coerceIn(0, 255).toByte()
        return out
    }
}

/** One request's life cycle; the main thread cancels, the worker polls. */
internal class PeaksJob {
    private val cancelled = AtomicBoolean(false)
    val isCancelled: Boolean get() = cancelled.get()
    fun cancel() { cancelled.set(true) }
}

/** [code] null = success (then [peaks] is set); else `cancelled`, `timeout` or `unreadable`. */
internal class PeaksOutcome(val code: String?, val peaks: ByteArray? = null, val durationMs: Long = 0)

/**
 * The success reply of `peaks`. `complete` says the peaks cover the whole file; Dart keeps only such results in
 * memory. Always true here: [PeaksCompute.run] answers `unreadable` on a read error, never a partial result (iOS
 * can answer false).
 */
internal fun peaksReply(peaks: ByteArray, durationMs: Long, cached: Boolean): Map<String, Any?> =
    mapOf("peaks" to peaks, "durationMs" to durationMs, "cached" to cached, "complete" to true)

internal object PeaksCompute {
    const val CHUNK_FRAMES = 4096
    const val MAX_GAP_MS = 5_000L

    /**
     * CLOCK_MONOTONIC (stops while the device sleeps, immune to wall clock changes). For the work budget only:
     * anything that must age while the device sleeps ([PeaksNegatives]) needs a clock that keeps counting.
     */
    val MONOTONIC_MS: () -> Long = { System.nanoTime() / 1_000_000 }

    fun run(
        openSource: () -> PcmSource,
        count: Int,
        job: PeaksJob,
        budgetMs: Long = 20_000,
        now: () -> Long = MONOTONIC_MS,
    ): PeaksOutcome {
        // The budget is time spent working: a gap between two reads longer than [MAX_GAP_MS] (the app was frozen or
        // the device slept, or the clock jumped) counts as [MAX_GAP_MS], so it cannot fake a timeout.
        var last = now()
        var active = 0L
        var source: PcmSource? = null
        try {
            source = openSource()
            val ch = source.channels
            val sr = source.sampleRate
            if (ch <= 0 || sr <= 0) return PeaksOutcome("unreadable")
            val buf = FloatArray(CHUNK_FRAMES * ch)
            val acc = PeakAccumulator()
            var frames = 0L
            while (true) {
                if (job.isCancelled) return PeaksOutcome("cancelled")
                val t = now()
                active += (t - last).coerceIn(0L, MAX_GAP_MS)
                last = t
                if (active > budgetMs) return PeaksOutcome("timeout")
                val n = source.read(buf)
                if (n <= 0) break
                acc.add(buf, n, ch)
                frames += n
            }
            val peaks = acc.finish(count) ?: return PeaksOutcome("unreadable")
            return PeaksOutcome(null, peaks, frames * 1000 / sr)
        } catch (e: Exception) {
            return PeaksOutcome("unreadable")
        } finally {
            try { source?.close() } catch (_: Exception) {}
        }
    }
}

/**
 * One `.pk` per MR path: `cacheDir/peaks/<sha1(canonical path)>.pk`. Valid only if magic, version, source size, source
 * mtime and count all match, so a replaced file is re-analysed and overwrites the same entry (no orphans).
 */
internal object PeaksCache {
    private const val MAGIC = 0x454D504B  // "EMPK"
    private const val VERSION = 1
    private const val TMP = ".tmp"

    /** What a cache entry is valid for: the source's size and mtime. */
    data class Stamp(val size: Long, val mtime: Long)

    /** Null when [src] does not exist. Take it BEFORE decoding and hand it to [write]. */
    fun stamp(src: File): Stamp? = if (src.isFile) Stamp(src.length(), src.lastModified()) else null

    fun file(dir: File, path: String): File {
        val sha = MessageDigest.getInstance("SHA-1").digest(path.toByteArray(Charsets.UTF_8))
        return File(dir, sha.joinToString("") { "%02x".format(it) } + ".pk")
    }

    @Synchronized
    fun read(dir: File, src: File, count: Int): Pair<ByteArray, Long>? {
        return try {
            val f = file(dir, src.canonicalPath)
            if (!f.isFile) return null
            DataInputStream(f.inputStream().buffered()).use { d ->
                if (d.readInt() != MAGIC || d.readInt() != VERSION) return null
                val st = stamp(src) ?: return null
                if (d.readLong() != st.size || d.readLong() != st.mtime) return null
                val durationMs = d.readLong()
                if (d.readInt() != count) return null
                val peaks = ByteArray(count)
                d.readFully(peaks)
                Pair(peaks, durationMs)
            }
        } catch (e: IOException) {
            null
        }
    }

    /**
     * False when skipped (cancelled job, vanished source, or [stamp] no longer the source's: it changed while it was
     * decoded, so these peaks belong to the old bytes) or on an I/O error; the cache is best effort. [stamp] is the
     * one taken before the decode, and is what the entry is stamped with.
     */
    @Synchronized
    fun write(dir: File, src: File, stamp: Stamp, peaks: ByteArray, durationMs: Long, job: PeaksJob): Boolean {
        if (job.isCancelled || stamp(src) != stamp) return false
        var tmp: File? = null
        return try {
            if (!dir.isDirectory && !dir.mkdirs()) return false
            val dst = file(dir, src.canonicalPath)
            val t = File(dir, dst.name + TMP)
            tmp = t
            DataOutputStream(t.outputStream().buffered()).use { d ->
                d.writeInt(MAGIC)
                d.writeInt(VERSION)
                d.writeLong(stamp.size)
                d.writeLong(stamp.mtime)
                d.writeLong(durationMs)
                d.writeInt(peaks.size)
                d.write(peaks)
            }
            Files.move(t.toPath(), dst.toPath(), StandardCopyOption.REPLACE_EXISTING)
            true
        } catch (e: IOException) {
            tmp?.delete()
            false
        }
    }

    /**
     * Removes the MR file and its cache entry as one step under the lock [write] holds across its check and its
     * move: a decode finishing at the same time either wrote before (the drop removes it) or finds the file gone
     * (its stamp check fails), so no orphan stays. [src] is canonical (what [read] and [write] hash).
     */
    @Synchronized
    fun deleteSource(dir: File, src: File): Boolean {
        drop(dir, src.path)
        return src.delete()
    }

    /** [path] is the canonical path of the MR file (what [read] and [write] hash). */
    @Synchronized
    fun drop(dir: File, path: String) {
        val f = file(dir, path)
        f.delete()
        File(dir, f.name + TMP).delete()
    }
}

/**
 * MR files whose analysis ran out of its time budget, by size + mtime: asking again would burn the budget again on
 * the same bytes, a replaced file has another stamp and gets a fresh try. Process memory only; at most [cap] entries,
 * each forgotten after [ttlMs] so a timeout caused by a busy or throttled device does not last for the process life.
 *
 * [elapsedMs] must keep counting while the device sleeps (Android: `SystemClock.elapsedRealtime`), unlike the budget
 * clock: on a clock that stops in sleep a phone locked for two hours still held its marks. It has no default, so the
 * budget clock cannot be picked up by accident.
 */
internal class PeaksNegatives(
    private val cap: Int = 32,
    private val ttlMs: Long = 5 * 60_000L,
    private val elapsedMs: () -> Long,
) {
    private class Mark(val stamp: PeaksCache.Stamp, val at: Long)

    private val map = object : LinkedHashMap<String, Mark>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Mark>) = size > cap
    }

    @Synchronized fun mark(key: String, stamp: PeaksCache.Stamp) { map[key] = Mark(stamp, elapsedMs()) }

    @Synchronized fun has(key: String, stamp: PeaksCache.Stamp): Boolean {
        val m = map[key] ?: return false
        if (elapsedMs() - m.at >= ttlMs) {
            map.remove(key)
            return false
        }
        return m.stamp == stamp
    }
}
