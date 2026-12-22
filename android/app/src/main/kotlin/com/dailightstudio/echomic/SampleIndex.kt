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
 *  - the run tells nothing (a loop is there twice): the place may well be the right one, so the next probe is a
 *    fraction of a second beside it, inside the window.
 * Silence is never evidence of place (round 10): the same bytes over and over, it matches any silence that was
 * read. A probe that lands in a run of alike samples goes on, to the first sample that differs ([MAX_ALIKE] at
 * most), and the run that starts there is what is looked for; the checkpoint is that sample, never one inside the
 * silence. When the silence outlasts the bound, it is unread unless the index holds as long a silence itself.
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
     * A window in which the probe finds nothing (silence all over it, a loop) is followed by the one before it, up
     * to [WINDOWS] of them: the drop is 4 s longer for each, rather than a read from the start.
     *
     * [from]: the frame the decoder is on, -1 when that is not known. A checkpoint that may be behind a decoder
     * that is itself before the target is none.
     *
     * [NOT_KNOWN]: no such place was found, [main] was not moved. Only [probe] is, until the place is known.
     * [LOST]: [main] was moved and is not on the sample [probe] found. Only an extractor that disagrees with the
     * one that was probed gets there (the same seek, the same file), so there is no retry: the caller starts from
     * 0, which no seek map gets wrong, for a target ahead of the decoder too.
     */
    fun resume(probe: SampleCursor, main: SampleCursor, frame: Long, rate: Int, from: Long = -1): Long {
        if (size < RUN) return NOT_KNOWN
        var top = minOf(frame * 1_000_000L / rate - WARM_US, times[size - RUN])
        var x = -1L
        for (w in 0 until WINDOWS) {
            val low = top - WINDOW_US
            if (low <= 0 || (from in 0..frame && low < from * 1_000_000L / rate)) return NOT_KNOWN
            x = try {
                search(probe, low, top)
            } catch (e: Exception) {
                return NOT_KNOWN  // a probe that fails found nothing, and nothing was moved
            }
            if (x >= 0) break
            // The window says nothing (silence or a loop covers it): one that ends before it, and a longer drop.
            top = low
        }
        if (x < 0) return NOT_KNOWN
        val j = found
        // The decoder's extractor, to the same place: on the first sample of the run, past the silence the probe
        // went by. That sample is checked, and it is not one of a run of alike samples: any silence matches any.
        next = -1
        astray = false
        main.seekTo(x)
        repeat(foundSkip) {
            if (main.timeUs() >= 0) main.advance()
        }
        val t = main.timeUs()
        if (t < 0 || main.hash() != hashes[j]) return LOST
        next = j
        wait = 0
        offsetUs = times[j] - t
        checked = false
        return frameOf(times[j], rate) + warmFrames(rate)
    }

    private var found = -1      // by [search]: the indexed sample the run starts at
    private var foundSkip = 0   // by [search]: the alike samples the probe went by from where the seek landed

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
                    foundSkip = skipped
                    return x
                }
                if (t < low) before = maxOf(before, x) else past = minOf(past, x)
                if (skipped > 0) {
                    // The sample after the silence says little of where the seek landed: between the two.
                    x = if (t < low) before else past
                } else {
                    if (t > 0) slope = x.toDouble() / t
                    x = if (t > 0) (aim * slope).toLong() else x * 2  // exact at once when the map is a straight line
                }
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

    private var skipped = 0  // by [locate]: the alike samples it went by before the run it answers for

    /**
     * Looks for the run that starts at the cursor in the index, always: a run that is not in the index is unread, as
     * any other. A cursor on samples that are alike (silence) goes on to the first that differs, [skipped] samples
     * on, and the run is the one that starts there (at most [MAX_ALIKE] of them: past that, silence is unread unless
     * the index holds a silence as long, which says nothing). [UNREAD]: the file ends here, or the run is not in the
     * index. [AMBIGUOUS]: the run is there more than once, or two of its samples are alike and it is there: it says
     * nothing about where it is. Otherwise the index of the run's first sample.
     */
    private fun locate(cursor: SampleCursor): Int {
        skipped = 0
        if (cursor.timeUs() < 0) return UNREAD
        val first = cursor.hash()
        var n = 0
        while (n < MAX_ALIKE && cursor.timeUs() >= 0 && cursor.hash() == first) {
            n++
            cursor.advance()
        }
        if (cursor.timeUs() < 0) return UNREAD
        if (n >= MAX_ALIKE) return if (longestStretchOf(first) >= MAX_ALIKE) AMBIGUOUS else UNREAD
        var k = 0
        if (n == 1) {  // not alike with the next: the first sample is the run's own
            run[0] = first
            k = 1
        } else {
            skipped = n
        }
        var alike = false
        while (k < RUN) {
            if (cursor.timeUs() < 0) return UNREAD
            val h = cursor.hash()
            for (m in 0 until k) if (run[m] == h) alike = true
            run[k++] = h
            cursor.advance()
        }
        var at = UNREAD
        for (i in 0..size - RUN) {
            var m = 0
            while (m < RUN && hashes[i + m] == run[m]) m++
            if (m == RUN) {
                if (at >= 0) return AMBIGUOUS
                at = i
            }
        }
        return if (alike && at >= 0) AMBIGUOUS else at
    }

    /** The most samples in a row in the index that have the hash [h]. */
    private fun longestStretchOf(h: Int): Int {
        var best = 0
        var cur = 0
        for (i in 0 until size) {
            cur = if (hashes[i] == h) cur + 1 else 0
            if (cur > best) best = cur
        }
        return best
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

        /** Alike samples a probe goes by to the first that differs: 107 s of MP3 at 44.1 kHz. */
        const val MAX_ALIKE = 4096

        /** How far before the target a checkpoint may be: what is left is decoded and dropped. */
        const val WINDOW_US = 4_000_000L
        const val WARM_US = 300_000L

        /** Windows tried for one target, each ending where the one before it began. */
        const val WINDOWS = 3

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

/**
 * What a decoder keeps for a seek by decoding, and nothing until [keep] is called: no index (12 bytes and a hash of
 * every input byte per sample), no second extractor. [PcmDecoder] holds one and only forwards to it, so what it
 * does when it is not asked is what this class does (the JVM cannot build a [PcmDecoder], `MediaExtractor` is
 * not there; this can be built, and is, in SampleIndexTest).
 *
 * [main]: the decoder's own extractor. [openProbe]: opens the second one, at the first [resume] that has an index.
 */
internal class Checkpoints(private val main: SampleCursor, private val openProbe: () -> SampleCursor) {
    private var index: SampleIndex? = null
    private var probe: SampleCursor? = null
    private var fedFromStart = 0  // samples fed since the first of the file; -1 after a seek to anywhere else

    /** Set by [keep] only: nothing else makes the index. */
    val hasCheckpoints: Boolean get() = index != null
    val probing: Boolean get() = probe != null
    val astray: Boolean get() = index?.astray == true

    /** From the sample the extractor is on: the ones the codec had before are not in the index ([lead]). */
    fun keep() {
        if (index == null && fedFromStart >= 0) index = SampleIndex(lead = fedFromStart)
    }

    /**
     * The first [n] bytes of [buf] go to the codec as the sample at [timeUs] (the extractor's). Returns the time to
     * give the codec: that of the read from the start where there is an index, [timeUs] where there is none.
     */
    fun fed(buf: java.nio.ByteBuffer, n: Int, timeUs: Long): Long {
        val ix = index
        val t = if (ix == null) timeUs else ix.fed(SampleIndex.hashOf(buf, n), timeUs)
        if (fedFromStart >= 0) fedFromStart++
        return t
    }

    /** The extractor was moved by a seek to [us]. */
    fun seeked(us: Long) {
        fedFromStart = if (us == 0L) 0 else -1
        if (us == 0L) index?.atStart() else index?.lost()
    }

    /** [SampleIndex.resume]; [SampleIndex.NOT_KNOWN] with nothing moved when there is no index or no second extractor. */
    fun resume(frame: Long, rate: Int, from: Long): Long {
        val ix = index ?: return SampleIndex.NOT_KNOWN
        val p = probe ?: try {
            openProbe().also { probe = it }
        } catch (e: Exception) {
            return SampleIndex.NOT_KNOWN
        }
        val at = try {
            ix.resume(p, main, frame, rate, from)
        } catch (e: Exception) {
            SampleIndex.LOST  // the decoder's own extractor failed on the way to the place
        }
        if (at >= 0) fedFromStart = -1
        return at
    }
}
