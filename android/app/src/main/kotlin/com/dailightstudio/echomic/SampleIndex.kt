package com.dailightstudio.echomic

/** The extractor as [SampleIndex] needs it (`MediaExtractor` in [PcmDecoder], a fake in tests). */
internal interface SampleCursor {
    fun seekTo(us: Long)

    /** The time the extractor gives the sample it is on; negative at the end. */
    fun timeUs(): Long

    /** A hash of the bytes of the sample it is on. */
    fun hash(): Int

    fun advance()
}

/**
 * The checkpoints of a seek by decoding (waveform round 7, item 1): what a decoder fed to its codec while it read
 * the file in order from the start, sample by sample (an MP3 frame, an AAC packet): a hash of the bytes, and the
 * time in the timeline of that read.
 *
 * The time alone cannot be a checkpoint. For a file whose container is wrong about its length, the extractor's
 * seek maps a time onto the bytes from that wrong length and then labels the sample it lands on with the time it
 * was asked for (AOSP's MP3 extractor), so asking it for the time of a checkpoint and reading the time back proves
 * nothing. The bytes do: [resume] seeks a second extractor on the same file (the probe), reads the hashes of [RUN]
 * samples in a row and looks for that run in what was read before. Each probe says one of three things:
 *  - the run is there exactly once: the sample is that one and its time is known. In the window before the
 *    target, that is the checkpoint; elsewhere, the seek is tried again with the time corrected by how far off
 *    it was;
 *  - the run is not there: the probe landed past what was read, the next one is earlier;
 *  - the run tells nothing (silence is the same bytes over and over, a loop is there twice): the place may well
 *    be the right one, so the next probe is a fraction of a second beside it, inside the window.
 * The decoder's own extractor is moved only once the place is found, so a search that finds nothing leaves the
 * decoder where it was, to go on from there.
 *
 * A run that is in the index once can still be in the file twice: the second copy of a part that is there twice
 * byte for byte, not read yet, is taken for the first. Nothing at the place itself can tell. What follows does:
 * [fed] compares every sample after a checkpoint with what followed it in the read from the start ([astray]),
 * and the caller knows where the file ends ([MrTransport]).
 *
 * Belongs to one open decoder (so to the loaded source). [cap] bounds the memory: 12 bytes a sample. [lead]:
 * samples of the file the decoder had fed before the index was there; they are not in it.
 */
internal class SampleIndex(private val cap: Int = MAX_SAMPLES, private val lead: Int = 0) {
    private var hashes = IntArray(0)
    private var times = LongArray(0)
    var size = 0
        private set
    private var next = 0       // the indexed sample the extractor is on; -1 = it is not known where it is
    private var wait = 0       // after [atStart]: samples still to go by before the first indexed one
    private var offsetUs = 0L  // from the extractor's times to the timeline of the read from the start
    private var checked = true // the extractor got where it is in order from the start, not from a checkpoint
    private val run = IntArray(RUN)

    /**
     * After [resume]: a sample that followed was not the one that follows that place in the read from the start.
     * The checkpoint was another place that holds the same bytes, and the frames counted from it are wrong.
     */
    var astray = false
        private set

    /** The extractor was put back on the first sample. */
    fun atStart() {
        next = 0
        wait = lead
        offsetUs = 0
        checked = true
        astray = false
    }

    /** The extractor was moved by a seek nothing checked. */
    fun lost() {
        next = -1
        offsetUs = 0
        astray = false
    }

    /**
     * The sample the extractor is on ([hash], and [timeUs] as the extractor gives it) goes to the codec. Returns
     * its time in the timeline of the read from the start.
     */
    fun fed(hash: Int, timeUs: Long): Long {
        val t = timeUs + offsetUs
        if (next < 0) return t
        if (wait > 0) {
            wait--
            return t
        }
        if (next < size && hashes[next] != hash) {
            if (!checked) {
                astray = true
                next = -1
                return t
            }
            // In order from the start, this is the file. What the index holds from here on was added after a
            // checkpoint that was another place (see the class doc): it goes.
            size = next
        }
        if (next == size) {
            if (size >= cap) {  // past the cap: no longer followed
                next = -1
                return t
            }
            if (size == hashes.size) {
                val n = minOf(cap, maxOf(1024, size * 2))
                hashes = hashes.copyOf(n)
                times = times.copyOf(n)
            }
            hashes[size] = hash
            times[size] = t
            size++
        }
        next++
        return t
    }

    /**
     * Puts [main] on a sample that was read before: the last one the index can find at least [WARM_US] before
     * [frame] (in frames at [rate] of the read from the start), within [WINDOW_US]. That is shortly before the
     * target when the target was read, and the end of what was read when it was not. Returns the frame the
     * decoder is to hand out first: at or before [frame], [WARM_US] after that sample (the codec restarts cold:
     * an MP3 frame leans on the ones before it).
     *
     * [from]: the frame the decoder is on, -1 when that is not known. A checkpoint that may be behind a decoder
     * that is itself before the target is none.
     *
     * [NOT_KNOWN]: no such place was found, [main] was not moved. Only [probe] is, until the place is known.
     * [LOST]: [main] was moved and is not on the sample [probe] found.
     */
    fun resume(probe: SampleCursor, main: SampleCursor, frame: Long, rate: Int, from: Long = -1): Long {
        if (size < RUN) return NOT_KNOWN
        val top = minOf(frame * 1_000_000L / rate - WARM_US, times[size - RUN])
        val low = top - WINDOW_US
        if (low <= 0 || (from in 0..frame && low < from * 1_000_000L / rate)) return NOT_KNOWN
        val x = try {
            search(probe, low, top)
        } catch (e: Exception) {
            -1L  // a probe that fails found nothing, and nothing was moved
        }
        if (x < 0) return NOT_KNOWN
        val j = found
        // The decoder's extractor, to the same place: on the first sample of the run.
        next = -1
        astray = false
        main.seekTo(x)
        val t = main.timeUs()
        if (t < 0 || main.hash() != hashes[j]) return LOST
        next = j
        wait = 0
        offsetUs = times[j] - t
        checked = false
        return frameOf(times[j], rate) + warmFrames(rate)
    }

    private var found = -1  // by [search]: the indexed sample the probe is on

    /** The time to seek to for a sample whose time is in [low]..[top]; -1 when [TRIES] probes found none. */
    private fun search(probe: SampleCursor, low: Long, top: Long): Long {
        val mid = low + (top - low) / 2
        var aim = mid
        var x = aim
        var slope = 1.0             // seek time by time of the sample it lands on, where a probe last told
        var before = 0L             // the latest seek time that landed before the window
        var past = Long.MAX_VALUE   // the earliest that landed after it, or past what was read
        var steps = 0
        repeat(TRIES) {
            probe.seekTo(x)
            val j = locate(probe)
            if (j >= 0) {
                val t = times[j]
                if (t in low..top) {
                    found = j
                    return x
                }
                if (t < low) before = maxOf(before, x) else past = minOf(past, x)
                if (t > 0) slope = x.toDouble() / t
                x = if (t > 0) (aim * slope).toLong() else x * 2  // exact at once when the map is a straight line
            } else if (j == UNREAD) {
                past = minOf(past, x)
                x = past
            } else {
                // Beside it: later first (less to decode and drop), then earlier, further out each time.
                steps++
                val off = STEP_US * ((steps + 1) / 2)
                if (off >= (top - low) / 2) return -1
                val a = if (steps % 2 == 1) mid + off else mid - off
                x += ((a - aim) * slope).toLong()
                aim = a
            }
            // Between a seek that was too early and one that was too late, when the correction leaves that span.
            if (x <= before || x >= past) {
                x = if (past == Long.MAX_VALUE) before + STEP_US else before + (past - before) / 2
            }
        }
        return -1
    }

    /**
     * Reads [RUN] samples at the cursor. Where that run is in the index, when it is there exactly once and no two
     * of its samples are alike. [UNREAD]: the file ends here, or the run is not in the index. [AMBIGUOUS]: two of
     * its samples are alike, or it is there more than once: it says nothing about where it is.
     */
    private fun locate(cursor: SampleCursor): Int {
        var alike = false
        for (k in 0 until RUN) {
            if (cursor.timeUs() < 0) return UNREAD
            val h = cursor.hash()
            for (m in 0 until k) if (run[m] == h) alike = true
            run[k] = h
            cursor.advance()
        }
        if (alike) return AMBIGUOUS
        var at = UNREAD
        for (i in 0..size - RUN) {
            var k = 0
            while (k < RUN && hashes[i + k] == run[k]) k++
            if (k == RUN) {
                if (at >= 0) return AMBIGUOUS
                at = i
            }
        }
        return at
    }

    companion object {
        const val NOT_KNOWN = -1L
        const val LOST = -2L
        private const val UNREAD = -1
        private const val AMBIGUOUS = -2

        /** 2^18 samples: 1.9 h of MP3 at 44.1 kHz, 3 MB. Past it the last checkpoint is where the index ends. */
        const val MAX_SAMPLES = 1 shl 18

        /** Samples in a row that have to match. */
        const val RUN = 8

        /** How far before the target a checkpoint may be: what is left is decoded and dropped. */
        const val WINDOW_US = 4_000_000L
        const val WARM_US = 300_000L

        /** From a probe that told nothing to the next one. */
        private const val STEP_US = 250_000L

        /** Probes for one checkpoint: every step across the window, and a few corrections. */
        private const val TRIES = 24

        /** The frame a codec's buffer with the time [us] starts at. */
        fun frameOf(us: Long, rate: Int): Long = (us * rate + 500_000L) / 1_000_000L

        fun warmFrames(rate: Int): Long = WARM_US * rate / 1_000_000L

        /** FNV-1a of the first [n] bytes of [buf]; its position and limit are left alone. */
        fun hashOf(buf: java.nio.ByteBuffer, n: Int): Int {
            var h = -2128831035
            for (i in 0 until n) h = (h xor (buf.get(i).toInt() and 0xFF)) * 16777619
            return h
        }
    }
}
