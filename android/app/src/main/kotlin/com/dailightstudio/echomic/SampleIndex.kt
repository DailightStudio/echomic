package com.dailightstudio.echomic

import kotlin.math.abs

/** The extractor as [SampleIndex] needs it (`MediaExtractor` in [PcmDecoder], a fake in tests). */
internal interface SampleCursor {
    fun seekTo(us: Long)

    /** The time the extractor gives the sample it is on; negative at the end. */
    fun timeUs(): Long

    /** A hash of the bytes of the sample it is on. */
    fun hash(): Int

    fun advance()

    /** Lets the extractor go: one that failed is not used again. */
    fun release() {}
}

/**
 * The checkpoints of a seek by decoding: what a decoder fed to its codec while it read the file in order from the
 * start, sample by sample (an MP3 frame, an AAC packet): a hash of the bytes, and the time in the timeline of that
 * read.
 *
 * The time alone cannot be a checkpoint. For a file whose container is wrong about its length, the extractor's
 * seek maps a time onto the bytes from that wrong length and then labels the sample it lands on with the time it
 * was asked for (AOSP's MP3 extractor). The bytes do tell: [resume] seeks a second extractor on the same file (the
 * probe), reads the hashes of [RUN] samples in a row and looks for that run in what was read before.
 *
 * The seek is a function of the time asked for alone (the same file, the same time, the same sample) and in
 * practice it does not go back as the time grows. So [resume] is a bracket search over the seek time `t`, and what
 * a probe learns is kept as an anchor for as long as the index lives (see [put]): "a seek to `t` lands on index
 * sample `p`", or "on some sample in lo..hi". A run that is in the index exactly once, whose [RUN] samples all
 * differ and whose first is not equal to the sample before it in the index, is a strong landing: of where the
 * seek landed, or one sample later (AOSP accepts a header at the landing without checking it, so the first
 * sample may be garbage). A first sample equal to the one before it is the end of a silence, and the place a seek
 * lands in a silence is no checkpoint. Anything else is weak: silence, a loop, or a run that was not read are
 * never evidence of place. A weak landing only moves the bracket where every sample it may be on agrees on the
 * direction, and a landing that may be on what was not read counts that as a candidate until an anchor above it
 * proves it was read. Where anchors contradict each other (the seek does go back) the answer is [NOT_KNOWN] and
 * the anchors are dropped.
 *
 * Where a probe says nothing (a weak landing whose candidates are on both sides of the target), the next seek
 * time is not aimed at the target: it is the middle of a gap (a gap probe) between the times that are known and
 * the ones that said nothing, in turns the gap on the lower bound, the one on the upper bound (where the
 * checkpoints are when the silence is before the target) and the largest, see [gapMode]. A resume makes at most
 * [PROBES_MAX] probes and [CURSOR_BUDGET] calls on both cursors, and stops at a checkpoint within [GOOD_US] of
 * the target. Late in a resume every other probe looks below a weak anchor, where the checkpoints may be, for a gap
 * that holds one (and the bracket above it, for the probe where that gap has no seek time left).
 *
 * What [resume] returns: the frame [WARM_US] after a checkpoint, or [NOT_KNOWN] with the decoder's extractor not
 * touched, or [LOST]. `g` is the last sample at least [WARM_US] before [frame]; a checkpoint is the strong anchor
 * with the latest time that is not after `g`, at most [DROP_MAX_US] before it, and past the decoder where that
 * is known. It is within [GOOD_US] of `g` where the search got there, and that is not promised: the nearest
 * checkpoint a seek can reach may be the run before a silence that covers `g`, which a seek lands on only in a
 * window of a few samples of seek time, and the other silences of the file can use up the [PROBES_MAX] probes
 * first. The checkpoint is then further before `g` (up to [DROP_MAX_US]), or [NOT_KNOWN].
 *
 * A run that is in the index once can still be in the file twice: the second copy of a part that is there twice
 * byte for byte, not read yet, is taken for the first. Nothing at the place itself can tell. What follows does:
 * [fed] compares every sample after a checkpoint with what followed it in the read from the start ([astray]),
 * and the caller knows where the file ends ([MrTransport]). One silent sample and then such a copy cannot be told
 * from a false sync and the first sample of the copy (the same bytes), so it is not taken for a place:
 * [NOT_KNOWN], and nothing was moved.
 *
 * A seek that is found to have landed on a copy (the extractor went [astray]) is remembered: the runs from its
 * landing, or from [COPY_REACH] before the sample that did not match where that is further back, are no strong anchor
 * again until the index is cut back or the whole stretch it matched is in the index a second time (the copy was read),
 * so the redo from 0 that a caller does does not meet the same copy again ([copied]).
 * Every sample a resumed extractor appends to the index is provisional until a read from 0 has been over it: the
 * checkpoint may be a copy of a stretch that runs on to the end of the index, and then what the extractor appends is what
 * follows the copy, not what follows the original. No run in the provisional samples is a strong anchor in the
 * meantime. Probes alone cannot settle it: put the extractor on an unread copy of a stretch that runs to the end of the
 * index, and every probe at a seek time above the start of the copy reads the same in the copy and in the original,
 * however far below the end the copy starts. Only a read from 0, or a read of the original across the end of the index,
 * proves the appended samples. So nothing inside this class makes it sound for every file and also lets ordinary seeks
 * find checkpoints in the appended samples (a few unsound shapes in 60000 remain, pinned in the tests). The next
 * [resume] that needs them makes a crossing confirmation ([cross]): one seek, aimed at the original a little before the
 * first provisional sample, that reads on across it and compares the bytes with the index. A match confirms them; a
 * mismatch or a landing that cannot be in the original drops them ([rejectRoot]), and the extractor is astray. The
 * anchor the appending resume was put on (the root) is not used while they are unconfirmed: it may be the copy. A seek
 * that is put on the right place and meets the provisional samples is astray too (the index is what is wrong there):
 * they are dropped, and the place is not remembered as a copy. The anchors are looked at again when the index grows,
 * but only for the runs that end in the new samples ([refresh]).
 *
 * A [witness] settles it where there is one: the extractor that read in order from 0 to the end of the index, left
 * standing there ([readToEnd]) while the caller put a second one on the place. Each sample the placed extractor appends
 * is compared with the witness's, which reads the file in order: equal, and it is the file's (appended, not
 * provisional); another, and the extractor was put on a copy ([astray], nothing appended, the copy remembered). With a
 * witness nothing is provisional, so the rules above (provisional samples, [cross]) apply only where there is none.
 * A witness that fails (it throws, or says it is at its end while the extractor has a sample: MediaExtractor most
 * likely reports a read error so) says nothing of what the extractor reads: it goes, and the extractor is astray, with
 * no copy remembered (a redo is better than a wrong sound). An extractor that failed, the witness or a probe that
 * threw or has no [RUN] samples at the start ([afterEmptyReads]), is released, and the next resume that needs one
 * opens another ([failed]).
 *
 * Never move without a witness: a plain seek of the decoder's extractor, to wherever, leaves the one that is at the
 * end of the index there first ([Checkpoints.seekTo]), and a resume puts the decoder on a place only where there is
 * such a one to compare with ([Checkpoints.resume]). And where the target of a resume is past the witness, nothing is
 * searched for: the decoder reads on with the witness itself ([takeWitness]), which is the read from the start.
 *
 * Belongs to one open decoder (so to the loaded source). [cap] bounds the memory: 12 bytes a sample. Past it
 * nothing is followed, so nothing could say that a place is wrong: a [full] index gives none, and a decoder on a
 * place that gets there is [astray]. Only [takeWitness] is left, which is a read from the start. A shortage of
 * memory lowers the cap to where the index stands until the next read from 0 ([atStart]). [lead]:
 * samples of the file the decoder had fed before the index was there; they are not in it.
 */
internal class SampleIndex(
    cap: Int = MAX_SAMPLES,
    private val lead: Int = 0,
    private val grownTimes: (LongArray, Int) -> LongArray = LongArray::copyOf,  // for a test to run out of memory
    private val grownHashes: (IntArray, Int) -> IntArray = IntArray::copyOf,  // the same
) {
    private val maxCap = cap
    private var cap = cap  // under [maxCap]: there was no memory to grow (see [grow])
    private var hashes = IntArray(0)
    private var times = LongArray(0)
    var size = 0
        private set
    private var next = 0       // the indexed sample the extractor is on; -1 = it is not known where it is
    private var wait = 0       // after [atStart]: samples still to go by before the first indexed one
    private var offsetUs = 0L  // from the extractor's times to the timeline of the read from the start
    // After a resume, the times go by whole frames from the checkpoint (not by offsetUs, whose error would add up
    // over chained resumes): the frame [baseFrame] is at the extractor's time [baseExt]. snapRate 0: not used.
    private var snapRate = 0
    private var baseFrame = 0L
    private var baseExt = 0L
    private var checked = true // the extractor got where it is in order from the start, not from a checkpoint
    // Anchors (see [put]), sorted by the seek time. Strong: lo == hi, a checkpoint. Not strong: the landing is
    // somewhere in lo..hi (hi == INF: or in what was not read), and no more. lo == size: past what was read.
    private val aT = LongArray(ANCHORS)
    private val aLo = IntArray(ANCHORS)
    private val aHi = IntArray(ANCHORS)
    private val aSkip = ByteArray(ANCHORS)
    private val aStrong = BooleanArray(ANCHORS)
    private var aN = 0
    private var softSize = 0  // the size of the index the anchors were made at (and last checked at)
    private var usedT = -1L   // the seek time of the anchor the last [resume] put the extractor on; -1 = none
    private var usedP = -1    // the index sample of it
    // Copies, not read (see [copied]): no run that starts in xLo..xEnd - RUN is a checkpoint. The file holds the samples
    // xFrom until xEnd twice (an extractor put on xFrom matched them elsewhere), so once the index does too, the copy
    // has been read and the entry goes. In the order they were made or widened: the first is the next to go when full.
    private val xLo = IntArray(COPIES)
    private val xFrom = IntArray(COPIES)
    private val xEnd = IntArray(COPIES)
    private val xWide = IntArray(COPIES)  // times the entry was widened
    private var xN = 0
    // The samples from here on were added after a checkpoint, not in order from the start: they may be what followed
    // another place with the same bytes. No strong anchor leans on them until a read from the start has been over them.
    private var provFrom = INF
    private var rootT = -1L  // the seek time and index sample of the checkpoint the first provisional sample was appended from
    private var rootP = -1
    // The last [scan]: runs that match (all of them, and those within the bounds), the first, the first and last within.
    private var sCount = 0
    private var sFirst = -1
    private var sInN = 0
    private var sInMin = -1
    private var sInMax = -1
    private var wMax = INF  // by [settle], when a landing said nothing: the last place it may be on that is in the index
    private val emptyT = LongArray(PROBES_MAX)  // the seek times of the last [resume] that read fewer than [RUN] samples
    private var emptyN = 0
    private var pastT = 0L  // the lowest seek time known to be past what was read before the first of those
    private var keptT = Long.MAX_VALUE  // the lowest short read [afterEmptyReads] last kept anchors by; MAX: none
    private val meter = Meter()  // the calls of the last [resume]

    /**
     * A cursor that read the file in order as far as the end of the index and stands on the sample after its last: what
     * it reads is the file's. Set by the caller that left it there (see [readToEnd]); null: there is none. While there
     * is one, a sample appended by an extractor that a resume placed is compared with it: the same is the file's
     * (appended, not provisional), another means the extractor was put on a copy ([astray], nothing appended). A checked
     * read to the end has been over everything provisional, so nothing is provisional while there is a witness, and the
     * provisional cuts cannot run; only the checked cut can (the file is not what it was), and it drops the witness.
     * One that fails is dropped too (and is [failed]).
     */
    var witness: SampleCursor? = null

    /** The extractor that failed, the witness or a probe: whoever opened it is to release it and forget it. */
    var failed: SampleCursor? = null

    /** The decoder's extractor read in order from the start as far as the end of the index, and is on the sample after it. */
    val readToEnd: Boolean get() = checked && wait == 0 && next == size

    /** Nothing was appended: there is no index end for a witness to stand at. */
    val isEmpty: Boolean get() = size == 0

    /** The index is at its [cap], or there was no memory to grow it: what is read past it is not followed. */
    val full: Boolean get() = size >= cap

    /**
     * After [resume]: a sample that followed was not the one that follows that place in the read from the start.
     * The checkpoint was another place that holds the same bytes, and the frames counted from it are wrong.
     */
    var astray = false
        private set

    /** The extractor was put back on the first sample. */
    fun atStart() {
        // Memory may be there now: growth is tried once more by this read, not by every sample. No decoder is on a
        // place here (it reads from 0), so none that a full index could not give outlives the index being full.
        cap = maxCap
        inOrder()
    }

    /** The extractor is where it got in order from the start: what it reads is the file's. */
    private fun inOrder() {
        next = 0
        wait = lead
        offsetUs = 0
        snapRate = 0
        checked = true
        astray = false
        usedT = -1
        usedP = -1
    }

    /** The decoder's extractor is on the sample after the index's last, having read there in order ([readToEnd]). */
    fun atEnd() {
        inOrder()
        next = size
        wait = 0
    }

    /** The extractor was moved by a seek nothing checked. */
    fun lost() {
        next = -1
        offsetUs = 0
        snapRate = 0
        astray = false
        usedT = -1
        usedP = -1
    }

    /**
     * The sample the extractor is on ([hash], and [timeUs] as the extractor gives it) goes to the codec. Returns
     * its time in the timeline of the read from the start.
     */
    fun fed(hash: Int, timeUs: Long): Long {
        val t = if (snapRate > 0) (baseFrame + frameOf(timeUs - baseExt, snapRate)) * 1_000_000L / snapRate else timeUs + offsetUs
        if (next < 0) return t
        if (wait > 0) {
            wait--
            return t
        }
        if (next < size && hashes[next] != hash) {
            if (!checked) {
                astray = true
                if (next < provFrom) {
                    if (usedP >= 0) copiedAt(next)
                } else {
                    // In the provisional samples what is wrong may be the index, not the place: nothing is barred, and
                    // the samples that nothing confirmed go, with the anchors that may point into them.
                    size = provFrom
                    aN = 0
                    provFrom = INF
                    rootT = -1
                    rootP = -1
                    if (softSize > size) softSize = size
                }
                next = -1
                dropUsed()  // the place it was put on was not the one its bytes say
                return t
            }
            // In order from the start, this is the file. What the index holds from here on was added after a
            // checkpoint that was another place (see the class doc): it goes, and the anchors, which may
            // point into it.
            size = next
            witness = null
            aN = 0
            xN = 0
            provFrom = INF
            rootT = -1
            rootP = -1
            if (softSize > size) softSize = size
        } else if (checked && next >= provFrom) {
            provFrom = if (next + 1 >= size) INF else next + 1  // a read from the start has been over it
            if (provFrom == INF) {
                rootT = -1
                rootP = -1
            }
        }
        if (next == size) {
            if (size == hashes.size && size < cap) grow()
            if (size >= cap) {  // past the cap: no longer followed
                if (checked) next = -1 else goAstray()  // a place cannot be checked any further
                return t
            }
            val w = witness
            if (w != null && !checked) {
                // The witness is on the file's sample after the last of the index: an extractor that reads another one
                // there was put on a copy.
                val same = try {
                    if (w.timeUs() >= 0) w.hash() == hash else null  // at its end: it failed, see the class doc
                } catch (e: Exception) {
                    null
                }
                if (same != true) {
                    if (same == null) dropFailedWitness(w)  // nothing says it was a copy
                    else if (usedP >= 0) copiedAt(next)
                    goAstray()
                    return t
                }
            }
            hashes[size] = hash
            times[size] = t
            if (!checked && w == null && provFrom == INF) {
                provFrom = size
                rootT = usedT
                rootP = usedP
            }
            size++
            if (w != null) {
                try {
                    w.advance()
                } catch (e: Exception) {
                    dropFailedWitness(w)
                    if (!checked) {  // nothing to compare the next sample with
                        goAstray()
                        return t
                    }
                }
            }
        }
        next++
        return t
    }

    /** Room for more samples; where there is no memory for it, the index is [full] where it stands. */
    private fun grow() {
        val n = minOf(cap, maxOf(1024, size * 2))
        try {
            val h = grownHashes(hashes, n)
            val t = grownTimes(times, n)  // both or neither: nothing half grown stays held
            hashes = h
            times = t
        } catch (e: OutOfMemoryError) {
            cap = size
        }
    }

    private fun dropFailedWitness(w: SampleCursor) {
        witness = null
        failed = w
    }

    /**
     * Where [frame] is past the witness, it is the place to resume from: it read the file in order to the end of the
     * index, so the decoder reads on with it from there, with nothing to search for and nothing to compare. Returns
     * the frame to hand out first, [WARM_US] after the witness's sample; the caller gives the decoder that extractor
     * from now on, and there is no witness then. [NOT_KNOWN], and the witness stays: there is none, it has no sample,
     * [frame] is not [WARM_US] past it, or that is not past [from] (see [resume]). One that throws here is dropped, and
     * a decoder that was put on a place is [astray]: nothing is left to compare it with.
     */
    fun takeWitness(frame: Long, rate: Int, from: Long = -1): Long {
        val w = witness ?: return NOT_KNOWN
        val t = try {
            w.timeUs()
        } catch (e: Exception) {
            dropFailedWitness(w)
            if (!checked && next >= 0) goAstray()
            return NOT_KNOWN
        }
        if (t < 0) return NOT_KNOWN
        val at = frameOf(t, rate) + warmFrames(rate)
        if (at > frame || (from in 0..frame && at <= from)) return NOT_KNOWN
        witness = null
        atEnd()
        return at
    }

    private fun goAstray() {
        astray = true
        next = -1
        dropUsed()
    }

    /**
     * Puts [main] on a sample that was read before: the last one the search finds at least [WARM_US] before
     * [frame] (in frames at [rate] of the read from the start), at most [DROP_MAX_US] before the last sample that
     * is [WARM_US] before it (see the class doc). That is shortly before the target when the target was read, and
     * the end of what was read when it was not. Returns the frame the decoder is to hand out first: at or before [frame], [WARM_US]
     * after that sample (the codec restarts cold: an MP3 frame leans on the ones before it).
     *
     * No search at all (no call on either cursor) where the window before the target holds nothing to gain: it
     * starts at 0 or before, or before [from], the frame the decoder is on (-1 when that is not known). A
     * checkpoint that may be behind a decoder that is itself before the target is none.
     *
     * [NOT_KNOWN]: no such place was found, [main] was not moved. Only [probe] is, until the place is known.
     * [LOST]: [main] was moved and is not on the sample [probe] found. Only an extractor that disagrees with the
     * one that was probed gets there (the same seek, the same file), so there is no retry: the caller starts from
     * 0, which no seek map gets wrong, for a target ahead of the decoder too.
     */
    fun resume(probe: SampleCursor, main: SampleCursor, frame: Long, rate: Int, from: Long = -1): Long {
        emptyN = 0
        meter.calls = 0
        var at = LOST  // what it is where [place] throws
        try {
            at = place(probe, main, frame, rate, from)
        } finally {
            if (emptyN > 0) afterEmptyReads(probe, at)
        }
        return at
    }

    private fun place(probe: SampleCursor, main: SampleCursor, frame: Long, rate: Int, from: Long): Long {
        if (size < RUN || full) return NOT_KNOWN
        val targetUs = frame * 1_000_000L / rate
        var g = size - RUN  // the last sample a checkpoint may be
        while (g >= 0 && times[g] > targetUs - WARM_US) g--
        if (g < 0) return NOT_KNOWN
        val forward = from in 0..frame
        val fromUs = if (forward) from * 1_000_000L / rate else Long.MIN_VALUE
        val low = times[g] - WINDOW_US
        if (low <= 0 || (forward && low < fromUs)) return NOT_KNOWN
        refresh()
        crossUsed = 0
        if (provFrom < size && provFrom <= g + RUN) {
            try {
                cross(CountingCursor(probe, meter), meter)
            } catch (e: Exception) {
                return probeThrew(probe, meter)
            }
        }
        var pick = best(g, fromUs)
        if (pick < 0 || times[g] - times[aLo[pick]] > GOOD_US) {
            val agreed = try {
                search(CountingCursor(probe, meter), meter, g, fromUs)
            } catch (e: Exception) {
                return probeThrew(probe, meter)
            }
            if (!agreed) {
                aN = 0
                return NOT_KNOWN
            }
            pick = best(g, fromUs)
        }
        if (pick < 0) return NOT_KNOWN
        val p = aLo[pick]
        // The decoder's extractor, to the same place, and on the same sample of the run the probe read.
        next = -1
        astray = false
        val m = CountingCursor(main, meter)
        m.seekTo(aT[pick])
        repeat(aSkip[pick].toInt()) {
            if (m.timeUs() >= 0) m.advance()
        }
        val t = m.timeUs()
        if (t < 0 || m.hash() != hashes[p]) {
            aN = 0  // what the anchor said is not what the extractor does
            return LOST
        }
        next = p
        wait = 0
        offsetUs = times[p] - t
        snapRate = rate
        baseFrame = frameOf(times[p], rate)
        baseExt = t
        checked = false
        usedT = aT[pick]
        usedP = p
        return minOf(frameOf(times[p], rate) + warmFrames(rate), frame)
    }

    /**
     * A probe read fewer than [RUN] samples: its seek was past the end of the file or just before it, or it failed
     * without throwing (it says -1, for good or for one seek). The bytes of one read cannot tell these apart, and an
     * anchor that says "past what was read" for a seek that was not turns the good landings after it into the same.
     * So what was made from such a read goes, and so does every such anchor above the lowest of them that was not
     * there before the first (a probe that said nothing in a silence is settled to one by it, and the good ones above
     * turn into one). Unless a resume that found no place (only there is the probe sure not to be the decoder's
     * extractor) finds that the lowest reads short a second time and the start does not: then they are taken to be
     * past the end, and are kept for the later resumes. A probe that has no [RUN] samples at the start failed
     * ([failed]). Where the resume has no [CHECK_CALLS] left of its budget, the start is only asked for its first
     * sample, and they go. What is kept is not proven: a probe that cannot read one region for a while answers the
     * same. So the next [search] that has no checkpoint yet and whose bracket ends at one of them reads the lowest one
     * again (one seek, counted as a probe), and drops every weak "past what was read" anchor from there up if it reads
     * [RUN] samples.
     */
    private fun afterEmptyReads(probe: SampleCursor, at: Long) {
        var low = emptyT[0]
        for (j in 1 until emptyN) low = minOf(low, emptyT[j])
        if (at < 0) {
            val room = meter.calls + CHECK_CALLS <= CURSOR_BUDGET
            val n = if (room) RUN else 1
            // The start on both sides of the second read: bad reads in a row that end with it do not pass for the end.
            val again = room && readable(probe, 0, n) == n && readable(probe, low, n) < n
            if (readable(probe, 0, n) < n) failed = probe else if (again) {
                keptT = low
                return
            }
        }
        var k = 0
        for (i in 0 until aN) {
            var empty = aLo[i] >= size && aT[i] > low && aT[i] < pastT
            for (j in 0 until emptyN) if (aT[i] == emptyT[j]) empty = true
            if (empty && !aStrong[i]) continue
            if (k != i) copyAnchor(i, k)
            k++
        }
        aN = k
    }

    /** The samples, [max] at most, that [probe] reads after a seek to [t]. */
    private fun read(probe: SampleCursor, t: Long, max: Int): Int {
        probe.seekTo(t)
        var n = 0
        while (n < max && probe.timeUs() >= 0) {
            probe.advance()
            n++
        }
        return n
    }

    /** [read]; none where it throws. */
    private fun readable(probe: SampleCursor, t: Long, max: Int): Int = try {
        read(probe, t, max)
    } catch (e: Exception) {
        0
    }

    /** [keptT] reads after all: the anchors that say "past what was read" from there up were not true. */
    private fun dropKept() {
        var k = 0
        for (i in 0 until aN) {
            if (aLo[i] >= size && !aStrong[i] && aT[i] >= keptT) continue
            if (k != i) copyAnchor(i, k)
            k++
        }
        aN = k
        keptT = Long.MAX_VALUE
    }

    /** A probe that fails found nothing, and nothing was moved. It failed where it threw and not the budget. */
    private fun probeThrew(probe: SampleCursor, meter: Meter): Long {
        if (meter.calls <= CURSOR_BUDGET) failed = probe
        return NOT_KNOWN
    }

    private var crossUsed = 0  // 1 when [cross] made a seek, for [search] to count

    /**
     * The crossing confirmation (see the class doc). Seeks the probe to where the original should be a little before
     * [provFrom] (interpolated between the strong anchor below the root and the root), and reads across the first
     * provisional sample. A read that proves nothing changes nothing.
     */
    private fun cross(probe: SampleCursor, meter: Meter) {
        if (rootT < 0 || rootP < 0) return
        var lo = -1
        for (i in 0 until aN) if (aStrong[i] && aT[i] < rootT && aLo[i] + RUN <= provFrom && aLo[i] < rootP) { lo = i; break }
        val tL = if (lo >= 0) aT[lo] else 0L
        val xL = if (lo >= 0) aLo[lo] else 0
        val maxRead = (CURSOR_BUDGET / 2) / 3 - RUN - 2
        val aim = maxOf(xL, provFrom - maxRead)
        if (rootP <= xL) return
        val tc = if (aim < rootP) tL + ((aim - xL).toDouble() / (rootP - xL) * (rootT - tL)).toLong()
            else rootT + ((times[aim] - times[rootP]) * slope()).toLong()  // the root is nearer the end than the reach of the read
        if (tc <= tL && lo >= 0) return
        probe.seekTo(tc)
        crossUsed = 1
        val h = IntArray(RUN + 1)
        var n = 0
        while (n < RUN + 1 && probe.timeUs() >= 0) {
            h[n++] = probe.hash()
            probe.advance()
        }
        if (n < RUN + 1) return
        var c = -1
        var s = 0
        for (k in 0..1) {
            val q = strongAt(h, k)
            if (q >= 0) {
                c = q
                s = k
                break
            }
        }
        if (c < 0) {
            // A run that is nowhere in the index (and not in the lead) is no place the root could have been a copy of.
            var any = false
            for (k in 0..1) {
                scan(h, k, 0, -1)
                if (sCount > 0) any = true
            }
            if (!any && !inLead(h, n)) rejectRoot()
            return
        }
        if (aim < rootP && c > rootP + 1) {
            rejectRoot()
            return
        }
        var i = c + (n - s)
        val end = minOf(size, provFrom + RUN)
        while (i < end) {
            if (meter.calls + 3 > CURSOR_BUDGET / 2 + 40) return
            if (probe.timeUs() < 0) {
                if (i >= provFrom) rejectRoot()
                return
            }
            if (probe.hash() != hashes[i]) {
                if (i >= provFrom) rejectRoot()
                return
            }
            probe.advance()
            i++
        }
        provFrom = INF
        rootT = -1
        rootP = -1
    }

    /** The samples from [provFrom] on were appended from a copy: they go, with the anchors, and the copy is remembered. */
    private fun rejectRoot() {
        // Barred: not from the root, a root far below was matched sample by sample and nothing says all of that was a
        // copy. What the copy is known to hold, though, is what the extractor matched, from the root: a shorter stretch
        // can be in the file twice on its own (a silence, a loop), and reading that would forget a copy that was not read.
        copied(maxOf(0, provFrom - COPY_REACH), rootP, provFrom)
        size = provFrom
        aN = 0
        if (softSize > size) softSize = size
        // The extractor was on a copy as far as this tells: what it reads on is not the file at the place it is taken
        // for, and it appends nothing (from the same root again) until a read from 0.
        next = -1
        astray = true
        usedT = -1
        usedP = -1
        provFrom = INF
        rootT = -1
        rootP = -1
    }

    /** The strong anchor to use: the last sample that is a checkpoint for [g] and [fromUs]; -1 when there is none. */
    private fun best(g: Int, fromUs: Long): Int {
        var b = -1
        for (i in 0 until aN) {
            if (!aStrong[i] || aLo[i] > g) continue
            if (provFrom < size && rootT >= 0 && aT[i] == rootT) continue  // the root of what is not confirmed may be a copy
            val x = times[aLo[i]]
            if (times[g] - x > DROP_MAX_US || x < fromUs) continue
            if (b < 0 || x > times[aLo[b]]) b = i
        }
        return b
    }

    /**
     * The index grew since the anchors were made. Those that are not strong said what it did not hold yet: gone. A
     * strong one said its run is in the index once, which the new samples may have made untrue (the run was in a
     * part that was a copy of one not read yet): it is gone too, and a seek that lands on one of two places is not
     * a place. Only the runs that end in the new samples are looked at: the others were counted when the anchor was
     * made (or last looked at), and the index before [softSize] has not changed since (a cut back drops the anchors).
     */
    private fun refresh() {
        if (softSize == size) return
        var k = 0
        for (i in 0 until aN) {
            if (!aStrong[i] || again(aLo[i], RUN)) continue
            if (k != i) copyAnchor(i, k)
            k++
        }
        aN = k
        // A remembered copy whose matched stretch the new samples hold again has been read: its runs are in the index
        // twice. What was taken for a part of it before ([COPY_REACH]) is a place again.
        k = 0
        for (i in 0 until xN) {
            if (again(xFrom[i], xEnd[i] - xFrom[i])) continue
            copyEntry(i, k)
            k++
        }
        xN = k
        softSize = size
    }

    /** The [n] samples at [p] are in the index a second time, ending in what was added since [softSize]. */
    private fun again(p: Int, n: Int): Boolean {
        for (i in maxOf(0, softSize - n + 1)..size - n) {
            if (i == p) continue
            var m = 0
            while (m < n && hashes[i + m] == hashes[p + m]) m++
            if (m == n) return true
        }
        return false
    }

    /** The extractor a resume put on [usedP] matched the index up to [end] and read something else there. */
    private fun copiedAt(end: Int) =
        copied(minOf(usedP, maxOf(0, end - COPY_REACH)), usedP, maxOf(end, usedP + RUN))

    /**
     * The extractor put on a place by a resume went on to bytes that are not the ones that follow it: the samples
     * [from] until [end] are in the file twice, or may be, and where the copy starts is not known (an earlier landing in
     * it gives the same end), so the runs from [lo] on are taken for it. A seek that lands there again, at that time or
     * another, may be on the copy again, and the bytes cannot tell: those runs are no checkpoint, and no anchor on them
     * is kept. A copy longer than that shows by ending at the same sample again: the bar then reaches [DROP_MAX_US]
     * below the lowest landing that went astray, and twice as far each time the same bar is widened again. A seek to a
     * target that far above the bar's low end finds no checkpoint, so the same target does not go astray a third time;
     * seeks that step down through a long copy can, a few times, until the reach has grown to its length. The reach
     * does not go back over a restart of the times (a step back of more than [RESTART_US]), so neither holds for a
     * copy that has one in it. The price is that targets below the copy but within the reach find no checkpoint either
     * (the read starts from 0).
     */
    private fun copied(lo: Int, from: Int, end: Int) {
        var i = 0
        while (i < xN && xEnd[i] != end) i++
        var low = lo
        var landing = from
        var wide = 0
        if (i < xN) {
            val reach = DROP_MAX_US shl minOf(xWide[i], 16)  // 16: days, and no overflow
            wide = xWide[i] + 1
            landing = minOf(from, xFrom[i])
            var r = landing
            // Not back over a place where the times start again: before it, a smaller time is not nearer. A step back
            // of less than [RESTART_US] is jitter.
            while (r > 0 && times[r - 1] - times[r] <= RESTART_US && times[landing] - times[r - 1] <= reach) r--
            low = minOf(lo, xLo[i], r)
        }
        // The entry goes to the end, the newest: the one widened, or the oldest where there is no room for a new one.
        if (i < xN || xN == COPIES) {
            for (j in (if (i < xN) i else 0) + 1 until xN) copyEntry(j, j - 1)
            xN--
        }
        xLo[xN] = low
        xFrom[xN] = landing
        xEnd[xN] = end
        xWide[xN] = wide
        xN++
        var k = 0
        for (j in 0 until aN) {
            if (aStrong[j] && aLo[j] in low..end - RUN) continue
            if (k != j) copyAnchor(j, k)
            k++
        }
        aN = k
    }

    private fun isCopied(p: Int): Boolean {
        for (i in 0 until xN) if (p in xLo[i]..xEnd[i] - RUN) return true
        return false
    }

    private fun copyEntry(from: Int, to: Int) {
        xLo[to] = xLo[from]
        xFrom[to] = xFrom[from]
        xEnd[to] = xEnd[from]
        xWide[to] = xWide[from]
    }

    private fun copyAnchor(from: Int, to: Int) {
        aT[to] = aT[from]
        aLo[to] = aLo[from]
        aHi[to] = aHi[from]
        aSkip[to] = aSkip[from]
        aStrong[to] = aStrong[from]
    }

    /** The anchor the extractor was put on is not to be used again. */
    private fun dropUsed() {
        val t = usedT
        usedT = -1
        usedP = -1
        var k = 0
        for (i in 0 until aN) {
            if (aT[i] == t) continue
            if (k != i) copyAnchor(i, k)
            k++
        }
        aN = k
    }

    /** Probes the seek times that tell the place, until [best] is within [GOOD_US] of [g]. False: the anchors disagree. */
    private fun search(probe: SampleCursor, meter: Meter, g: Int, fromUs: Long): Boolean {
        val uT = LongArray(PROBES_MAX)  // the probes that said nothing yet: their times, and the hashes they read
        val uH = IntArray(PROBES_MAX * (RUN + 1))
        val uLen = IntArray(PROBES_MAX)
        val uMax = IntArray(PROBES_MAX)  // wMax of each
        var uN = 0
        val h = IntArray(RUN + 1)
        val xAim = times[g] - GOOD_US / 2
        var probes = crossUsed  // the seek of the crossing confirmation is one of them
        crossUsed = 0
        var lastT = -1L
        var lastR = R_OK
        var tALast = 0L
        var wLast = Long.MAX_VALUE
        var stall = 0  // decisive probes in a row that did not halve the bracket
        var unkRun = 0  // probes in a row that said nothing
        var noBelowAt = -1  // the probe number at which the gap below a weak anchor had no seek time left
        var recheck = keptT  // see [afterEmptyReads]: once a resume
        while (probes < PROBES_MAX && meter.calls + PROBE_CALLS <= CURSOR_BUDGET - 8) {
            val b = best(g, fromUs)
            if (b >= 0 && times[g] - times[aLo[b]] <= GOOD_US) break
            // The bracket: A is the last anchor that is surely at or before g, B the first that is surely past it.
            var iA = -1
            var iB = -1
            for (i in 0 until aN) {
                if (aHi[i] <= g) iA = i
                if (aLo[i] > g && iB < 0) iB = i
            }
            // After half of the probes, every other one looks below a weak anchor: between the last checkpoint before it
            // (or the start) and the anchor after that. The landing before a silence is weak and the checkpoint
            // nearest to g may be before it, which the bracket above it never looks at.
            var below = false
            if (probes != noBelowAt && probes >= PROBES_MAX / 2 && probes % 2 == 1 && iA >= 0 && !aStrong[iA]) {
                var iS = -1
                for (i in 0 until iA) if (aStrong[i] && aHi[i] <= g) iS = i
                if (aT[iS + 1] - (if (iS >= 0) aT[iS] else 0L) > 1) {
                    iA = iS
                    iB = iS + 1
                    below = true
                }
            }
            if (b < 0 && iB >= 0 && aLo[iB] >= size && aT[iB] >= recheck) {
                probes++
                if (read(probe, recheck, RUN) == RUN) dropKept()
                recheck = Long.MAX_VALUE
                continue
            }
            val tA = if (iA >= 0) aT[iA] else 0L
            val xA = if (iA >= 0) xOf(iA) else 0L
            val tB = if (iB >= 0) aT[iB] else Long.MAX_VALUE
            if (iB >= 0 && tB <= tA) return false  // the seek went back
            val w = if (iB >= 0) tB - tA else Long.MAX_VALUE
            if (iB >= 0 && w <= 1) break
            if (probes > 0 && w < wLast) stall = if (w > wLast / 2) stall + 1 else 0
            val fromLast = lastR == R_OK && iA >= 0 && aT[iA] == lastT

            // The middle of a gap between what is known and what said nothing: the one on A, the one on B (where
            // the checkpoints are, when the silence is before the target), or the largest.
            fun gap(mode: Int): Long {
                val pts = LongArray(uN + aN + 2)
                var k = 0
                var top = tA
                pts[k++] = tA
                for (j in 0 until uN) {
                    if (uT[j] > tA && uT[j] < tB) {
                        pts[k++] = uT[j]
                        if (uT[j] > top) top = uT[j]
                    }
                }
                // A weak anchor between them that may be at or before g is a place to look next to as well.
                for (i in 0 until aN) {
                    if (aT[i] > tA && aT[i] < tB && aLo[i] <= g) {
                        pts[k++] = aT[i]
                        if (aT[i] > top) top = aT[i]
                    }
                }
                if (iB >= 0) top = tB else if (top > tA) top = tA + 2 * (top - tA)
                if (top <= tA) return -1L
                pts[k++] = top
                java.util.Arrays.sort(pts, 0, k)
                var bj = 0
                if (mode == 1) bj = k - 2
                if (mode == 2) for (j in 1 until k - 1) if (pts[j + 1] - pts[j] > pts[bj + 1] - pts[bj]) bj = j
                return pts[bj] + (pts[bj + 1] - pts[bj]) / 2
            }

            // Where the seek has to go for the sample to be at xAim: from the slope of the last anchors.
            var t = if (lastR == R_UNKNOWN) gap(gapMode(uT, uMax, uN, tA, tB, g, unkRun)) else -1L
            if (t < 0 || used(t, uT, uN)) {
                val bPast = iB >= 0 && aLo[iB] >= size
                if (iB < 0 || bPast) {
                    t = tA + maxOf(((xAim - xA) * slope()).toLong(), MIN_STEP_US)
                    if (iB < 0) {
                        if (fromLast) t = maxOf(t, tA + 2 * (tA - tALast))
                    } else {
                        t = t.coerceIn(tA + w / 8, tB - w / 8)
                    }
                } else {
                    val xB = xOf(iB)
                    t = if (xB > xA) tA + ((xAim - xA).toDouble() / (xB - xA) * w).toLong() else tA + w / 2
                    t = t.coerceIn(tA + w / 8, tB - w / 8)
                }
                if (iB >= 0 && stall >= 1) t = tA + w / 2
                if (iB >= 0) t = t.coerceIn(tA + 1, tB - 1)
                // The same seek time as one that said nothing: a gap instead.
                val first = gapMode(uT, uMax, uN, tA, tB, g, unkRun)
                for (k in 0..2) if (t <= tA || used(t, uT, uN)) t = gap((first + k) % 3)
            }
            if (iB >= 0) t = t.coerceIn(tA + 1, tB - 1)
            if (t <= tA || used(t, uT, uN)) {
                if (below) {  // the gap below the weak anchor has no seek time left: the bracket above it, for this probe
                    noBelowAt = probes
                    continue
                }
                break
            }

            probes++
            lastT = t
            tALast = tA
            wLast = w
            probe.seekTo(t)
            var n = 0
            while (n < RUN && probe.timeUs() >= 0) {
                h[n++] = probe.hash()
                probe.advance()
            }
            if (n < RUN) {
                if (emptyN == 0) {
                    pastT = Long.MAX_VALUE
                    for (i in aN - 1 downTo 0) if (aLo[i] >= size) pastT = aT[i]
                }
                emptyT[emptyN++] = t
            }
            // One sample more, only when the landing is not strong by itself (its first may be a garbage one).
            if (n == RUN && strongAt(h, 0) < 0 && probe.timeUs() >= 0) h[n++] = probe.hash()
            lastR = settle(t, h, n, g)
            unkRun = if (lastR == R_UNKNOWN) unkRun + 1 else 0
            if (lastR == R_CONFLICT) return false
            if (lastR == R_UNKNOWN) {
                uT[uN] = t
                uLen[uN] = n
                uMax[uN] = wMax
                System.arraycopy(h, 0, uH, uN * (RUN + 1), n)
                uN++
                continue
            }
            // A new anchor may say what the probes that said nothing landed on.
            var again = true
            while (again) {
                again = false
                var j = 0
                while (j < uN) {
                    System.arraycopy(uH, j * (RUN + 1), h, 0, uLen[j])
                    val r = settle(uT[j], h, uLen[j], g)
                    if (r == R_CONFLICT) return false
                    if (r == R_OK) {
                        uN--
                        uT[j] = uT[uN]
                        uLen[j] = uLen[uN]
                        uMax[j] = uMax[uN]
                        System.arraycopy(uH, uN * (RUN + 1), uH, j * (RUN + 1), RUN + 1)
                        again = true
                    } else {
                        uMax[j] = wMax
                        j++
                    }
                }
            }
        }
        return true
    }

    /**
     * Which gap to look in after a probe said nothing: 0 on A, 1 on B, 2 the largest. Where the first that said
     * nothing may be on a silence that goes past [g], the checkpoints are before it; where the last is on one that
     * ends before [g], they are after it. Where it is on both sides of [g] (the candidates are before it and after it),
     * the gap on A is tried first. After more than four probes in a row that said nothing, the three take turns.
     */
    private fun gapMode(uT: LongArray, uMax: IntArray, uN: Int, tA: Long, tB: Long, g: Int, run: Int): Int {
        if (run > 4) return (run + 2) % 3
        var lo = -1
        var hi = -1
        for (j in 0 until uN) {
            if (uT[j] <= tA || uT[j] >= tB) continue
            if (lo < 0 || uT[j] < uT[lo]) lo = j
            if (hi < 0 || uT[j] > uT[hi]) hi = j
        }
        return when {
            lo < 0 || uMax[lo] > g -> 0
            uMax[hi] <= g -> 1
            else -> 2
        }
    }

    /** [t] is the time of an anchor or of a probe that said nothing, or so near it that it is the same sample. */
    private fun used(t: Long, uT: LongArray, uN: Int): Boolean {
        for (i in 0 until aN) if (abs(aT[i] - t) < SAME_US) return true
        for (j in 0 until uN) if (abs(uT[j] - t) < SAME_US) return true
        return false
    }

    /** The time of the sample an anchor says the seek lands on (the middle of lo..hi when it is not one). */
    private fun xOf(i: Int): Long = when {
        aLo[i] >= size -> times[size - 1]
        aHi[i] >= size -> times[aLo[i]]
        else -> times[(aLo[i] + aHi[i]) ushr 1]
    }

    /** Seek time by time of the sample it lands on, from the last two strong anchors (and the start); 1 when unknown. */
    private fun slope(): Double {
        var t2 = 0L
        var x2 = 0L
        var t1 = 0L
        var x1 = 0L
        var found = 0
        for (i in aN - 1 downTo 0) {
            if (!aStrong[i]) continue
            if (found == 0) {
                t2 = aT[i]
                x2 = times[aLo[i]]
            } else {
                t1 = aT[i]
                x1 = times[aLo[i]]
            }
            if (++found == 2) break
        }
        if (found == 0 || x2 == x1) return 1.0
        return ((t2 - t1).toDouble() / (x2 - x1)).coerceIn(1.0 / 16, 16.0)
    }

    /**
     * Makes an anchor of what a seek to [t] read: [n] hashes in [h] (the run, and one more where it was read).
     * Strong: the run is in the index once and its samples differ, from the first sample or the second. Weak: the
     * run is there, but it says nothing alone: the seek may be on any place it matches that the anchors around it
     * leave, or on what was not read ([INF]). Not there: past what was read, when an anchor before it says the
     * seek is in the index at all.
     */
    private fun settle(t: Long, h: IntArray, n: Int, g: Int): Int {
        wMax = INF
        for (s in 0..1) {
            if (n < s + RUN) break
            val p = strongAt(h, s)
            if (p >= 0) return strong(t, p, s)
        }
        val lo = loBound(t)
        val hi = hiBound(t)
        for (s in 0..1) {
            if (n < s + RUN) break
            scan(h, s, lo, hi)
            if (sCount > 0) return weak(t, hi == INF, g)
        }
        return unmatched(t, h, n)
    }

    private fun strong(t: Long, p: Int, s: Int): Int {
        var unread = false
        for (i in 0 until aN) {
            if (aT[i] < t && aLo[i] > p + 1) {
                // An anchor before it is further on in the index: the seek went back, or that one may be on what
                // was not read, and this is a copy of what was read.
                if (aHi[i] == INF) unread = true else return R_CONFLICT
            } else if (aT[i] > t && aHi[i] != INF && aHi[i] + 1 < p) {
                return R_CONFLICT
            }
        }
        if (unread) return past(t)
        put(t, p, p, s, true)
        return R_OK
    }

    private fun weak(t: Long, inf: Boolean, g: Int): Int {
        if (sInN == 0) return if (inf) past(t) else R_UNKNOWN
        when {
            sInMin > g -> put(t, sInMin, if (inf) INF else sInMax, 0, false)
            !inf && sInMax <= g -> put(t, sInMin, sInMax, 0, false)
            else -> {
                wMax = sInMax
                return R_UNKNOWN
            }
        }
        return R_OK
    }

    private fun unmatched(t: Long, h: IntArray, n: Int): Int {
        var below = false
        var above = false
        for (i in 0 until aN) {
            if (aT[i] < t) below = true
            if (aT[i] > t && aHi[i] < size) above = true
        }
        // A full run that is nowhere in the index and not in the lead is past what was read, whatever is above it.
        if (above && n >= RUN && !inLead(h, n)) {
            var nowhere = true
            for (s in 0..1) {
                if (n < s + RUN) break
                scan(h, s, 0, -1)
                if (sCount > 0) nowhere = false
            }
            if (nowhere) return past(t)
        }
        if (above) return R_UNKNOWN
        // With none before it, it may be on the samples the decoder fed before the index was there.
        return if (below || !inLead(h, n)) past(t) else R_UNKNOWN
    }

    /** The run [h] may start in the first [lead] samples, which are not in the index: its tail is the index's head. */
    private fun inLead(h: IntArray, n: Int): Boolean {
        if (n < RUN) return false
        for (d in 1..lead) {
            var m = 0
            while (d + m < RUN && m < size && h[d + m] == hashes[m]) m++
            if (d + m >= RUN) return true
        }
        return false
    }

    /** The seek to [t] lands past what was read; so does every seek after it. */
    private fun past(t: Long): Int {
        put(t, size, INF, 0, false)
        for (i in 0 until aN) {
            if (aT[i] > t && aHi[i] != INF) {
                aLo[i] = size
                aHi[i] = INF
                aSkip[i] = 0
                aStrong[i] = false
            }
        }
        return R_OK
    }

    private fun loBound(t: Long): Int {
        var m = 0
        for (i in 0 until aN) if (aT[i] <= t && aLo[i] > m) m = aLo[i]
        return m
    }

    private fun hiBound(t: Long): Int {
        var m = INF
        for (i in 0 until aN) if (aT[i] >= t && aHi[i] < m) m = aHi[i]
        return m
    }

    /** The anchor "a seek to [t] lands in [lo]..[hi]", [skip] samples before the one the probe read; replaces one at [t]. */
    private fun put(t: Long, lo: Int, hi: Int, skip: Int, strong: Boolean) {
        var i = 0
        while (i < aN && aT[i] < t) i++
        if (i == aN || aT[i] != t) {
            if (aN == ANCHORS) {  // full: they start again
                aN = 0
                i = 0
            }
            for (k in aN downTo i + 1) {
                aT[k] = aT[k - 1]
                aLo[k] = aLo[k - 1]
                aHi[k] = aHi[k - 1]
                aSkip[k] = aSkip[k - 1]
                aStrong[k] = aStrong[k - 1]
            }
            aN++
        }
        aT[i] = t
        aLo[i] = lo
        aHi[i] = hi
        aSkip[i] = skip.toByte()
        aStrong[i] = strong
    }

    /** The place of the run [h] from [s] when it is a strong landing (see the class doc); else -1. */
    private fun strongAt(h: IntArray, s: Int): Int {
        for (a in 0 until RUN) for (b in a + 1 until RUN) if (h[s + a] == h[s + b]) return -1
        scan(h, s, 0, -1)
        // Not the last sample of a stretch of alike ones: that stretch is silence, and no place in it is a checkpoint.
        if (sCount != 1 || (sFirst > 0 && hashes[sFirst - 1] == hashes[sFirst])) return -1
        // Not a run that is in the file twice (see [copied]), nor one that ends in samples a read from the start has not confirmed.
        return if (isCopied(sFirst) || sFirst + RUN > provFrom) -1 else sFirst
    }

    /** Looks for the run [h] from [s] in the index: every place, and the first and last of those in [lo]..[hi]. */
    private fun scan(h: IntArray, s: Int, lo: Int, hi: Int) {
        sCount = 0
        sFirst = -1
        sInN = 0
        sInMin = -1
        sInMax = -1
        for (i in 0..size - RUN) {
            var m = 0
            while (m < RUN && hashes[i + m] == h[s + m]) m++
            if (m < RUN) continue
            if (sCount++ == 0) sFirst = i
            if (i in lo..hi) {
                if (sInN++ == 0) sInMin = i
                sInMax = i
            }
        }
    }

    private class Meter {
        var calls = 0
    }

    /** A cursor that counts its calls on a [Meter] both cursors of a resume share, and stops at [CURSOR_BUDGET]. */
    private class CountingCursor(private val c: SampleCursor, private val m: Meter) : SampleCursor {
        private fun tick() {
            if (++m.calls > CURSOR_BUDGET) throw IllegalStateException("cursor budget")
        }

        override fun seekTo(us: Long) {
            tick()
            c.seekTo(us)
        }

        override fun timeUs(): Long {
            tick()
            return c.timeUs()
        }

        override fun hash(): Int {
            tick()
            return c.hash()
        }

        override fun advance() {
            tick()
            c.advance()
        }
    }

    companion object {
        const val NOT_KNOWN = -1L
        const val LOST = -2L

        // What a probe that landed on a run said, as [settle] answers it.
        private const val R_OK = 0        // an anchor was made
        private const val R_UNKNOWN = 1   // nothing the bracket can use
        private const val R_CONFLICT = 2  // the anchors disagree

        /** An anchor's upper bound where the seek may be on what was not read. */
        private const val INF = Int.MAX_VALUE

        /** 2^21 samples: 15 h of MP3 at 44.1 kHz, 14 h at 48 kHz, 24 MB (32 MB while it grows the last time). */
        const val MAX_SAMPLES = 1 shl 21

        /** Samples in a row that have to match. */
        const val RUN = 8

        /** How far before the target a checkpoint may be to be worth a search at all: what is left is decoded and dropped. */
        const val WINDOW_US = 4_000_000L
        const val WARM_US = 300_000L

        /** A checkpoint this close before the target ends the search. */
        const val GOOD_US = 1_000_000L

        /** The farthest before the target a checkpoint may be. */
        const val DROP_MAX_US = 12_000_000L

        /** A step back of the times by more than this is where they start again (see [copied]). */
        private const val RESTART_US = 1_000_000L

        /** Probes for one resume, and the calls on both cursors it may make. */
        const val PROBES_MAX = 32
        const val CURSOR_BUDGET = 1024

        /** Anchors kept; a full table starts again. */
        const val ANCHORS = 64

        /** How far before the end of an unread copy a run may be taken for it: copies are not long (a repeated bar). */
        private const val COPY_REACH = 600

        /** Stretches of runs known to be in the file twice that are kept; the one longest not made or widened goes first. */
        private const val COPIES = 16

        /** A probe: the seek, and nine samples of timeUs, hash and advance. */
        private const val PROBE_CALLS = 1 + 3 * (RUN + 1)

        /** The three reads of [afterEmptyReads]. */
        private const val CHECK_CALLS = 3 * (1 + 2 * RUN)

        /** Seek times this near are the same to a seek: a sample is 26 ms of a file. */
        private const val SAME_US = 10_000L

        /** The least a seek time moves from an anchor when the sample it aims at is not past it. */
        private const val MIN_STEP_US = 100_000L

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
 * [main]: the decoder's own extractor at the start; after a [resume] that found a place it may be the one that was the
 * probe (see [SampleIndex.witness]: the one that read in order to the end of the index stays there), and after a
 * [seekTo] or a [resume] that reads on with the witness it is another one too. [openProbe]:
 * opens the second one, at the first [resume] or [seekTo] that finds something indexed, and a third after the first rotation:
 * from then on the one that stayed before is the next probe. Three extractors at most: the decoder's, the witness, the probe. One that
 * failed ([SampleIndex.failed]) is released by the next [resume] or [seekTo], which opens another where it needs one.
 */
internal class Checkpoints(
    main: SampleCursor,
    private val cap: Int = SampleIndex.MAX_SAMPLES,
    private val openProbe: () -> SampleCursor,
) {
    /** The cursor of the extractor the decoder reads: after a [seekTo] or a [resume] it may be another than before. */
    var main: SampleCursor = main
        private set
    private var index: SampleIndex? = null
    private var probe: SampleCursor? = null
    private var witness: SampleCursor? = null  // the one left at the end of the index (see SampleIndex.witness)
    private var fedFromStart = 0  // samples fed since the first of the file; -1 after a seek to anywhere else

    /** Set by [keep] only: nothing else makes the index. */
    val hasCheckpoints: Boolean get() = index != null
    val probing: Boolean get() = probe != null
    val astray: Boolean get() = index?.astray == true

    /** From the sample the extractor is on: the ones the codec had before are not in the index ([lead]). */
    fun keep() {
        if (index == null && fedFromStart >= 0) index = SampleIndex(cap, fedFromStart)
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

    /**
     * The only plain seek of the decoder's extractor, to [us]. Whoever asks and wherever to, one that is in order at
     * the end of the index is not moved: it stays as the witness ([holdWitness]) and [main] is another from now on.
     */
    fun seekTo(us: Long) {
        holdWitness()
        main.seekTo(us)
        fedFromStart = if (us == 0L) 0 else -1
        if (us == 0L) index?.atStart() else index?.lost()
    }

    /**
     * The decoder's extractor, in order at the end of the index, stays there as the witness, and another is [main].
     * Nothing changes where nothing is indexed yet, where there is a witness already, where the decoder's is not at
     * the end of the index (there is a witness then, unless an extractor failed or could not be opened), or where no
     * other extractor is to be had.
     */
    private fun holdWitness() {
        val ix = index ?: return
        if (ix.witness != null || ix.isEmpty || !ix.readToEnd) return
        releaseFailed(ix)
        val other = spare() ?: return
        ix.witness = main
        probe = witness  // one the index dropped, if any: the next probe (three extractors at most)
        witness = main
        main = other
    }

    /** An extractor for the decoder: the probe if it still has a sample, else a new one; null: none is to be had. */
    private fun spare(): SampleCursor? {
        probe?.let {
            val sound = try {
                it.seekTo(0)
                it.timeUs() >= 0
            } catch (e: Exception) {
                false
            }
            if (sound) return it
            it.release()
            probe = null
        }
        var opened: SampleCursor? = null
        return try {
            // One with no sample where it was opened would give the decoder the end of the file.
            openProbe().also { opened = it; check(it.timeUs() >= 0) }
        } catch (e: Exception) {
            opened?.release()
            null
        }
    }

    private fun releaseFailed(ix: SampleIndex) {
        val it = ix.failed ?: return  // not the decoder's: the witness or the probe
        it.release()
        if (witness === it) witness = null
        if (probe === it) probe = null
        ix.failed = null
    }

    /**
     * [SampleIndex.takeWitness] where the target is past the witness, else [SampleIndex.resume];
     * [SampleIndex.NOT_KNOWN] with nothing moved when there is no index, no second extractor, or nothing that could
     * check the place: no witness, and the decoder's extractor not at the end of the index, to be left as one.
     */
    fun resume(frame: Long, rate: Int, from: Long): Long {
        val ix = index ?: return SampleIndex.NOT_KNOWN
        releaseFailed(ix)
        val w = ix.witness
        if (w != null) {
            val at = ix.takeWitness(frame, rate, from)
            if (at >= 0) {
                if (probe == null) probe = main else main.release()
                main = w
                witness = null
                fedFromStart = -1
                return at
            }
            releaseFailed(ix)  // the witness itself may have failed
        }
        if (ix.full) return SampleIndex.NOT_KNOWN  // no place to give: no probe is opened for it
        // Only where an extractor failed or could not be opened; the caller reads in order, which needs no witness.
        if (ix.witness == null && !ix.readToEnd) return SampleIndex.NOT_KNOWN
        val p = probe ?: try {
            openProbe().also { probe = it }
        } catch (e: Exception) {
            return SampleIndex.NOT_KNOWN
        }
        // The decoder's extractor read in order to the end of the index: it stays there, and what is appended after
        // this resume is compared with what it reads. The probe is put on the place and is the decoder's from now on.
        val stays = ix.readToEnd
        val at = try {
            ix.resume(p, if (stays) p else main, frame, rate, from)
        } catch (e: Exception) {
            if (stays) ix.failed = p
            SampleIndex.LOST  // the extractor that was to be put on the place failed on the way
        }
        if (stays && at >= 0) {
            val dropped = witness  // the one that stayed before, if any: the next probe (three extractors at most)
            ix.witness = main
            witness = main
            main = p
            probe = dropped
        }
        // [main] was the probe then: the decoder's was not moved, and is still the one for the next seek to leave.
        if (stays && at == SampleIndex.LOST) ix.atEnd()
        if (at >= 0) fedFromStart = -1
        return at
    }
}
