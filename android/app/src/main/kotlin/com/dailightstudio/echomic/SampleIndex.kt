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
 * nothing. The bytes do: [resume] seeks, reads the hashes of [RUN] samples in a row and looks for that run in
 * what was read before. Found exactly once, the sample is that one and its time is known; found elsewhere than
 * wanted, the seek is tried again with the time corrected by how far off it was. Anything else is "lost": the
 * caller starts from 0, the one place every seek map agrees on.
 *
 * Belongs to one open decoder (so to the loaded source). [cap] bounds the memory: 12 bytes a sample.
 */
internal class SampleIndex(private val cap: Int = MAX_SAMPLES) {
    private var hashes = IntArray(0)
    private var times = LongArray(0)
    var size = 0
        private set
    private var next = 0       // the indexed sample the extractor is on; -1 = it is not known where it is
    private var offsetUs = 0L  // from the extractor's times to the timeline of the read from the start
    private val run = IntArray(RUN)

    /** The extractor was put back on the first sample. */
    fun atStart() {
        next = 0
        offsetUs = 0
    }

    /** The extractor was moved by a seek nothing checked. */
    fun lost() {
        next = -1
        offsetUs = 0
    }

    /**
     * The sample the extractor is on ([hash], and [timeUs] as the extractor gives it) goes to the codec. Returns
     * its time in the timeline of the read from the start.
     */
    fun fed(hash: Int, timeUs: Long): Long {
        val t = timeUs + offsetUs
        if (next >= 0) {
            if (next == size && size < cap) {
                if (size == hashes.size) {
                    val n = minOf(cap, maxOf(1024, size * 2))
                    hashes = hashes.copyOf(n)
                    times = times.copyOf(n)
                }
                hashes[size] = hash
                times[size] = t
                size++
            }
            // Past the cap, or not the sample that was read here before: no longer followed.
            next = if (next < size && hashes[next] == hash) next + 1 else -1
        }
        return t
    }

    /**
     * Puts [cursor] on a sample that was read before, [WARM_US] to [WARM_US] + [WINDOW_US] before [frame] (in
     * frames at [rate] of the read from the start). Returns the frame the decoder is to hand out first: at or
     * before [frame], [WARM_US] after that sample (the codec restarts cold: an MP3 frame leans on the ones before
     * it). [NOT_KNOWN]: nothing was read there, the cursor was not moved. [LOST]: the cursor was moved and is on
     * no known sample.
     */
    fun resume(cursor: SampleCursor, frame: Long, rate: Int): Long {
        val target = frame * 1_000_000L / rate - WARM_US
        if (size < RUN || target <= WINDOW_US || times[size - RUN] < target - WINDOW_US) return NOT_KNOWN
        val aim = target - WINDOW_US / 2
        var x = aim
        lost()
        repeat(TRIES) {
            cursor.seekTo(x)
            val j = locate(cursor)
            if (j >= 0 && times[j] <= target && times[j] >= target - WINDOW_US) {
                cursor.seekTo(x)  // the same place again: on the first sample of the run
                val t = cursor.timeUs()
                if (t < 0 || cursor.hash() != hashes[j]) return LOST
                next = j
                offsetUs = times[j] - t
                return frameOf(times[j], rate) + warmFrames(rate)
            }
            x = when {
                j < 0 -> x - x / 8  // past what was read (or on nothing that tells): try earlier
                times[j] <= 0 -> x * 2
                else -> (x.toDouble() * aim / times[j]).toLong()  // exact at once when the map is a straight line
            }
        }
        return LOST
    }

    /**
     * Reads [RUN] samples at the cursor. Where that run is in the index, when it is there exactly once and no two
     * of its samples are alike (silence is the same bytes over and over: it says nothing about where it is).
     */
    private fun locate(cursor: SampleCursor): Int {
        for (k in 0 until RUN) {
            if (cursor.timeUs() < 0) return -1
            val h = cursor.hash()
            for (m in 0 until k) if (run[m] == h) return -1
            run[k] = h
            cursor.advance()
        }
        var found = -1
        for (i in 0..size - RUN) {
            var k = 0
            while (k < RUN && hashes[i + k] == run[k]) k++
            if (k == RUN) {
                if (found >= 0) return -1
                found = i
            }
        }
        return found
    }

    companion object {
        const val NOT_KNOWN = -1L
        const val LOST = -2L

        /** 2^18 samples: 1.9 h of MP3 at 44.1 kHz, 3 MB. Past it the file is seeked from 0 as before. */
        const val MAX_SAMPLES = 1 shl 18

        /** Samples in a row that have to match. */
        const val RUN = 8

        /** How far before the target a checkpoint may be: what is left is decoded and dropped. */
        const val WINDOW_US = 4_000_000L
        const val WARM_US = 300_000L
        private const val TRIES = 8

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
