package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import java.nio.ByteBuffer
import org.junit.Test

/** The checkpoints of a seek by decoding, against extractors whose seek does not land where it says. */
class SampleIndexTest {
    private val rate = 44100
    private val au = 1152

    /**
     * A file of [count] samples of 1152 frames. [map]: the sample a seek to a time lands on. The sample it lands
     * on is given the time that was asked for, as AOSP's MP3 extractor does. [bytes]: what a sample holds.
     * [garbage]: for a seek to such a time the first sample after the landing is a false sync (AOSP takes a header
     * at the landing without checking it): its bytes are in no sample, and the reader goes on to the next one.
     * [calls]: every call on the cursor, to hold a resume to its budget.
     */
    private inner class Cursor(
        val count: Int,
        val map: (Long) -> Long,
        val bytes: (Int) -> Int = { music(it) },
        val garbage: (Long) -> Boolean = { false },
    ) : SampleCursor {
        var at = 0
        var seeks = 0
        var calls = 0
        private var junk = false
        private var basisUs = 0L
        private var basisAt = 0

        /** A second extractor on the same file. */
        val probe by lazy { Cursor(count, map, bytes, garbage) }

        override fun seekTo(us: Long) {
            calls++
            seeks++
            at = map(us).coerceIn(0L, count.toLong()).toInt()
            basisUs = us
            basisAt = at
            junk = garbage(us)
        }
        override fun timeUs(): Long {
            calls++
            return if (at >= count) -1L else basisUs + (at - basisAt) * au * 1_000_000L / rate
        }
        override fun hash(): Int {
            calls++
            return if (junk) FALSE_SYNC else bytes(at)
        }
        override fun advance() {
            calls++
            if (junk) junk = false else at++
        }

        /** Reads on in order, as a decoder does, up to sample [to]. */
        fun feed(index: SampleIndex, to: Int) {
            val before = calls
            while (at < to) {
                index.fed(hash(), timeUs())
                at++
            }
            calls = before
        }
    }

    private fun music(i: Int) = i * -1640531527
    private val FALSE_SYNC = 0x5ca1ab1e

    private fun linear(claimedUs: Long, count: Int): (Long) -> Long = { us -> us * count / claimedUs }

    /** A table of contents: monotone, piecewise linear through the (time, sample) [knots], and on the last slope after. */
    private fun toc(vararg knots: Pair<Long, Long>): (Long) -> Long = { us ->
        var k = 1
        while (k < knots.size - 1 && us >= knots[k].first) k++
        val (t0, s0) = knots[k - 1]
        val (t1, s1) = knots[k]
        s0 + (us - t0) * (s1 - s0) / (t1 - t0)
    }

    /** A VBRI-like map: [k] segments of the same time, and a seek lands on the start of the one it is in. */
    private fun steps(claimedUs: Long, count: Int, k: Int): (Long) -> Long = { us ->
        (us * k / claimedUs) * count / k
    }

    /** A map that goes back as the time grows: a table of contents nobody checked. */
    private fun nonMonotone(claimedUs: Long, count: Int): (Long) -> Long = { us -> count - 1 - us * count / claimedUs }

    private fun secondsOf(samples: Int) = samples.toLong() * au * 1_000_000L / rate

    /** The frame [resume] answers must be the frame the cursor is really on, plus the warm-up. */
    private fun assertOnTheFrameItSays(c: Cursor, got: Long, target: Long) {
        assertEquals(c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
        assertTrue("$got is not within 4 s before $target", got <= target && got >= target - 4 * rate - au)
    }

    // A B A C: 52 s, 78 s, the same 52 s again byte for byte, 52 s. The container says 52.7 s for all of it.
    private val copyAt = 5000
    private val withACopy = { i: Int -> (if (i in copyAt until copyAt + 2000) i - copyAt else i) * -1640531527 }
    private fun fileWithACopy() = Cursor(9000, linear(secondsOf(2016), 9000), withACopy)

    @Test fun findsTheSampleWhateverTheSeekMapSays() {
        val count = 23_000  // 10 minutes
        val maps = mapOf(
            "0.5 s too long" to linear(secondsOf(count) + 500_000, count),
            "twice too long" to linear(secondsOf(count) * 2, count),
            "an eighth too short" to linear(secondsOf(count) * 58 / 66, count),
            "right" to linear(secondsOf(count), count),
            "not a straight line" to { us: Long -> (us / 30_000.0 + 500 * Math.sin(us / 6e7)).toLong() },
        )
        for ((name, map) in maps) {
            val c = Cursor(count, map)
            val index = SampleIndex()
            c.feed(index, count)
            for (sec in listOf(540L, 541L, 536L, 60L, 5L, 598L)) {
                val got = index.resume(c.probe, c, sec * rate, rate)
                assertTrue("$name, $sec s: $got", got >= 0)
                assertOnTheFrameItSays(c, got, sec * rate)
                // The times that follow are those of the read from the start, not the extractor's.
                assertEquals(c.at.toLong() * au * 1_000_000L / rate, index.fed(c.hash(), c.timeUs()))
            }
        }
    }

    @Test fun whatWasNotReadIsNotKnownAndNothingIsMoved() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) * 2, count))
        val index = SampleIndex()
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 100L * rate, rate))
        c.feed(index, 3_000)  // 78 s
        val here = 3_000L * au
        // Ahead of the decoder, and nothing was read past the decoder: where it is is the nearest place there is.
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 100L * rate, rate, here))
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 2L * rate, rate, here))  // as near the start as 0 is
        assertEquals(3_000, c.at)
        assertEquals(0, c.seeks)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 70L * rate, rate, here), 70L * rate)
    }

    // Round 8, item 3. The nearest checkpoint before a target that was not read is the end of what was read. It
    // was "not known", and the decoder read its way there from wherever it was.
    @Test fun aTargetPastWhatWasReadResumesWhereTheReadingStopped() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) + 500_000, count))
        val index = SampleIndex()
        c.feed(index, 20_800)  // 543 s
        for (from in listOf(60L * rate, -1L)) {  // a decoder that went back to 60 s; one that does not know where it is
            val got = index.resume(c.probe, c, 550L * rate, rate, from)
            assertEquals("from $from", c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
            assertTrue("from $from: sample ${c.at}", c.at in 20_800 - 8 - 4 * rate / au - 1..20_800 - 8)
        }
        // A decoder that is in those last seconds itself gains nothing.
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 550L * rate, rate, 541L * rate))
    }

    // A seek that lands in a part that was not read holds nothing the index knows: never taken for a place.
    @Test fun aLandingPastWhatWasReadIsTriedAgainEarlier() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) * 58 / 66, count))  // lands 14 % late
        val index = SampleIndex()
        c.feed(index, 2_000)  // 52 s
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 51L * rate, rate), 51L * rate)
    }

    // Round 8, item 1. A target 2 to 4 s past what was read: the first probe aimed past the last sample of the
    // index, found nothing, and "try earlier" and the correction took turns until the tries were used up.
    @Test fun aTargetJustPastWhatWasReadIsFoundInWhatWasRead() {
        val count = 23_000
        for ((name, map) in mapOf(
            "0.5 s too long" to linear(secondsOf(count) + 500_000, count),
            "twice too long" to linear(secondsOf(count) * 2, count),
            "an eighth too short" to linear(secondsOf(count) * 58 / 66, count),
        )) {
            val c = Cursor(count, map)
            val index = SampleIndex()
            c.feed(index, 20_800)  // 543.3 s
            for (sec in listOf(546L, 547L, 545L)) {
                val got = index.resume(c.probe, c, sec * rate, rate, 60L * rate)
                assertEquals("$name, $sec s", c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
                assertTrue("$name, $sec s: sample ${c.at}", c.at in 20_800 - 8 - 4 * rate / au - 1..20_800 - 8)
            }
        }
    }

    // Silence is the same bytes over and over: no place in it is a checkpoint. The decoder is left where it is.
    @Test fun silenceSaysNothingAboutWhereItIs() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) * 2, count), bytes = { 7 })
        val index = SampleIndex()
        c.feed(index, count)
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 300L * rate, rate))
        assertEquals(count, c.at)
        assertEquals(0, c.seeks)
    }

    // Round 8, item 2. A second of silence where the first probe lands: it said nothing, which was read as "past
    // what was read", and the search went round until the file was read from 0.
    @Test fun aProbeThatLandsInSilenceStepsOutOfIt() {
        val count = 23_000
        val silent = (297L * rate / au).toInt()..(298L * rate / au).toInt()
        val bytes = { i: Int -> if (i in silent) 7 else i * -1640531527 }
        for ((name, claimed) in mapOf("0.5 s too long" to secondsOf(count) + 500_000, "twice too long" to secondsOf(count) * 2)) {
            val c = Cursor(count, linear(claimed, count), bytes)
            val index = SampleIndex()
            c.feed(index, count)
            val got = index.resume(c.probe, c, 300L * rate, rate)
            assertTrue("$name: $got", got >= 0)
            assertOnTheFrameItSays(c, got, 300L * rate)
            assertFalse("$name: sample ${c.at}", c.at in silent)
        }
    }

    // Round 9, item 1. The index ends at 261 s, 52 s of silence follow, and the container is 14 % short: the first
    // probe for a target just past the end lands in the silence. That is a run of samples that are alike, which was
    // answered "says nothing about where it is" before the index was looked at; the index does not hold it, and
    // that is the answer: past what was read, earlier.
    @Test fun silenceThatWasNotReadIsUnreadAndNotAmbiguous() {
        val count = 29_974  // 783 s
        val readTo = 10_000  // 261 s
        val silent = readTo until readTo + 1_990  // 52 s
        val c = Cursor(count, linear(secondsOf(count) * 86 / 100, count), { i -> if (i in silent) 7 else i * -1640531527 })
        val index = SampleIndex()
        c.feed(index, readTo)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 60L * rate, rate), 60L * rate)
        val got = index.resume(c.probe, c, 264L * rate, rate)
        assertTrue("$got", got >= 0)
        assertEquals(c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
        assertTrue("dropped ${264L * rate - got} frames", got <= 264L * rate && 264L * rate - got < 8L * rate)
    }

    // The same for the shapes around it: how far the container is off, how long the silence, how far past.
    @Test fun silenceRightPastTheEndOfWhatWasReadNeverLosesTheSearch() {
        val count = 29_974
        val readTo = 10_000
        for (percent in listOf(80, 86, 95, 100, 110, 200)) for (silenceS in listOf(3, 12, 52)) for (past in listOf(1, 3, 6)) {
            val silent = readTo until readTo + (silenceS * rate / au)
            val c = Cursor(count, linear(secondsOf(count) * percent / 100, count), { i -> if (i in silent) 7 else i * -1640531527 })
            val index = SampleIndex()
            c.feed(index, readTo)
            val target = (secondsOf(readTo) / 1_000_000L + past) * rate
            val name = "container at $percent %, $silenceS s of silence, $past s past"
            val got = index.resume(c.probe, c, target, rate)
            assertTrue("$name: $got", got >= 0)
            assertEquals(name, c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
            assertTrue("$name: dropped ${target - got} frames", got <= target && target - got < 8L * rate)
        }
    }

    // Round 10, item 1. Silence is the same bytes everywhere: a run of it matched any silence that was read (a 0.21 s
    // silent intro is enough), so the search was AMBIGUOUS inside silence that was not read, never learnt that it
    // was past the end, and gave up. The round 9 case, with silent samples at the start of the file.
    @Test fun silenceThatWasNotReadIsUnreadWhateverSilenceWasReadBefore() {
        val count = 29_974  // 783 s
        val readTo = 10_000  // 261 s
        val silent = readTo until readTo + 1_990  // 52 s
        for (intro in listOf(0, 8, 40)) {
            val c = Cursor(count, linear(secondsOf(count) * 86 / 100, count), { i ->
                if (i < intro || i in silent) 7 else i * -1640531527
            })
            val index = SampleIndex()
            c.feed(index, readTo)
            assertOnTheFrameItSays(c, index.resume(c.probe, c, 60L * rate, rate), 60L * rate)
            val got = index.resume(c.probe, c, 264L * rate, rate)
            assertTrue("$intro silent samples at the start: $got", got >= 0)
            assertEquals("$intro", c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
            assertTrue("$intro: dropped ${264L * rate - got} frames", got <= 264L * rate && 264L * rate - got < 8L * rate)
        }
    }

    // Silence that is in the read part and goes on past its end: the probe lands in what was not read, and the
    // silence that was read is no evidence of where. Also silence that is read, with music after it.
    @Test fun silenceBothInsideTheReadPartAndPastItsEndIsFoundByTheMusicBeforeIt() {
        val count = 29_974
        val readTo = 10_000
        for (inside in listOf(8, 38, 76)) for (percent in listOf(86, 100, 200)) for (intro in listOf(0, 40)) {
            val silent = readTo - inside until readTo + 1_990
            val c = Cursor(count, linear(secondsOf(count) * percent / 100, count), { i ->
                if (i < intro || i in silent) 7 else i * -1640531527
            })
            val index = SampleIndex()
            c.feed(index, readTo)
            val name = "$inside silent samples read, container at $percent %, $intro at the start"
            val got = index.resume(c.probe, c, 264L * rate, rate)
            assertTrue("$name: $got", got >= 0)
            assertEquals(name, c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
            assertFalse("$name: sample ${c.at}", c.at in silent)
            assertTrue("$name: dropped ${264L * rate - got} frames", got <= 264L * rate && 264L * rate - got < 13L * rate)
        }
    }

    // Round 9, item 2. Silence over the whole window before the target (296 s to 299.5 s, the window is 295.7 s to
    // 299.7 s): every step beside the first probe lands in it, and the answer was "not known", which the transport
    // turns into a read from 0. A window that ends before the silence is tried next, up to [SampleIndex.WINDOWS]
    // of them: the drop is longer, by 4 s a window, and that is the bound (here: three windows, 12.3 s).
    @Test fun silenceOverTheWholeWindowFindsACheckpointBeforeIt() {
        val count = 23_000
        val silent = (296L * rate / au).toInt()..(299_500_000L * rate / au / 1_000_000L).toInt()
        val bytes = { i: Int -> if (i in silent) 7 else i * -1640531527 }
        for ((name, claimed) in mapOf("0.5 s too long" to secondsOf(count) + 500_000, "twice too long" to secondsOf(count) * 2)) {
            val c = Cursor(count, linear(claimed, count), bytes)
            val index = SampleIndex()
            c.feed(index, 20_800)  // 543 s
            val got = index.resume(c.probe, c, 300L * rate, rate)
            assertTrue("$name: $got", got >= 0)
            assertEquals(name, c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
            assertFalse("$name: sample ${c.at}", c.at in silent)
            assertTrue("$name: dropped ${300L * rate - got} frames", 300L * rate - got <= 13L * rate)
        }
    }

    // Round 8, item 4. The probe lands in the second A, which was not read yet, on bytes the index has once: from
    // the first. Nothing there can tell. What follows the copy is not what followed the original.
    @Test fun aCopyOfAPartThatWasReadIsFoundOutByWhatFollowsIt() {
        val c = fileWithACopy()
        val index = SampleIndex()
        c.feed(index, 2_411)  // 63 s: A and the start of B
        val got = index.resume(c.probe, c, 40L * rate, rate)
        assertTrue("sample ${c.at}", c.at >= copyAt)
        assertEquals((c.at - copyAt).toLong() * au + SampleIndex.warmFrames(rate), got)  // taken for the first A
        c.feed(index, copyAt + 2000)  // to the end of the copy: as it was after the original
        assertFalse(index.astray)
        c.feed(index, copyAt + 2001)  // C, where B was
        assertTrue(index.astray)
        assertEquals(2_411, index.size)
        c.seekTo(0)
        index.atStart()
        assertFalse(index.astray)
    }

    // The same, but the index ended inside A: what followed the copy was added to it as what follows A. The next
    // read in order from the start is the file, and takes that out again.
    @Test fun aReadFromTheStartPutsRightWhatAWrongCheckpointAdded() {
        val c = fileWithACopy()
        val index = SampleIndex()
        c.feed(index, 1_500)
        index.resume(c.probe, c, 38L * rate, rate)
        assertTrue("sample ${c.at}", c.at >= copyAt)
        c.feed(index, copyAt + 2500)  // into C
        assertFalse(index.astray)  // there was nothing to compare it with
        assertEquals(2_500, index.size)
        c.seekTo(0)
        index.atStart()
        c.feed(index, 9000)
        assertEquals(9000, index.size)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 100L * rate, rate), 100L * rate)  // in B
    }

    // The place is looked for with a second extractor: one that fails found nothing.
    @Test fun aProbeThatFailsMovesNothing() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count), count))
        val index = SampleIndex()
        c.feed(index, count)
        val broken = object : SampleCursor {
            override fun seekTo(us: Long) = throw IllegalStateException("released")
            override fun timeUs() = 0L
            override fun hash() = 0
            override fun advance() {}
        }
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(broken, c, 300L * rate, rate))
        assertEquals(0, c.seeks)
        // And the index still follows the decoder.
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 300L * rate, rate), 300L * rate)
    }

    @Test fun aSeekNothingCheckedEndsTheCount() {
        val count = 5_000
        val c = Cursor(count, linear(secondsOf(count) * 2, count))
        val index = SampleIndex()
        c.feed(index, 1_000)
        c.seekTo(secondsOf(4_000))  // lands on sample 2000
        index.lost()
        c.feed(index, 2_500)
        assertEquals(1_000, index.size)
    }

    // Round 8, item 5. The index is made when the transport asks for it, after the decoder fed its first samples
    // to open the file: those are not in it, and a read from the start goes by them again.
    @Test fun anIndexThatStartsAfterTheFirstSamplesFindsItsCheckpoints() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) + 500_000, count))
        c.at = 6
        val index = SampleIndex(lead = 6)
        c.feed(index, count)
        assertEquals(count - 6, index.size)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 300L * rate, rate), 300L * rate)
        c.seekTo(0)
        index.atStart()
        c.feed(index, count)
        assertEquals(count - 6, index.size)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 60L * rate, rate), 60L * rate)
    }

    // Past the cap nothing is added: the last checkpoint is where the index ends.
    @Test fun theIndexIsBounded() {
        val c = Cursor(10_000, linear(secondsOf(10_000), 10_000))
        val index = SampleIndex(cap = 4_000)
        c.feed(index, 10_000)
        assertEquals(4_000, index.size)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 60L * rate, rate), 60L * rate)
        val got = index.resume(c.probe, c, 200L * rate, rate)
        assertEquals(c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
        assertTrue("sample ${c.at}", c.at in 4_000 - 8 - 4 * rate / au - 1..4_000 - 8)
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 200L * rate, rate, 150L * rate))
    }

    // Round 9, item 5. What a decoder does when it is not asked: [Checkpoints] is the part of PcmDecoder that holds
    // the index and the second extractor, and PcmDecoder only forwards to it (the JVM cannot build a PcmDecoder).
    // The peaks pass and file echo read the file once, in order: no index (12 bytes and a hash of every byte per
    // sample), no second extractor, no seek, whatever they are asked to resume.
    @Test fun aDecoderThatWasNotAskedKeepsNoIndexAndOpensNoSecondExtractor() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count), count), { SampleIndex.hashOf(sampleBytes(it), 4) })
        var opened = 0
        val cp = Checkpoints(c) { opened++; c.probe }
        while (c.timeUs() >= 0) {
            assertEquals(c.timeUs(), cp.fed(sampleBytes(c.at), 4, c.timeUs()))
            c.advance()
        }
        cp.seekTo(0)
        assertFalse(cp.hasCheckpoints)
        assertEquals(SampleIndex.NOT_KNOWN, cp.resume(300L * rate, rate, -1))
        assertEquals(SampleIndex.NOT_KNOWN, cp.resume(10L * rate, rate, 400L * rate))
        assertFalse(cp.probing)
        assertEquals(0, opened)
        assertEquals("the plain seek only", 1, c.seeks)
        assertEquals(0, c.probe.seeks)
    }

    // ... and when it is asked, from the sample it is on: the ones before were fed without a hash, and a read from
    // the start goes by them. The second extractor is opened by the first [resume], not before. The decoder's own,
    // which read to the end of the index, stays there (the witness) and the second becomes the decoder's.
    @Test fun aDecoderThatWasAskedKeepsTheIndexAndOpensTheSecondExtractorWhenItResumes() {
        val count = 23_000
        val bytes = { i: Int -> SampleIndex.hashOf(sampleBytes(i), 4) }
        val map = linear(secondsOf(count) + 500_000, count)
        val c = Cursor(count, map, bytes)
        var opened = 0
        val opens = ArrayList<Cursor>()
        val cp = Checkpoints(c) { opened++; Cursor(count, map, bytes).also { opens += it } }
        c.at = 6
        repeat(6) { cp.fed(sampleBytes(it), 4, 0) }  // what the open fed
        cp.keep()
        assertTrue(cp.hasCheckpoints)
        while (c.timeUs() >= 0) {
            cp.fed(sampleBytes(c.at), 4, c.timeUs())
            c.advance()
        }
        assertFalse(cp.probing)
        assertEquals(0, opened)
        assertTrue(cp.main === c)
        val got = cp.resume(300L * rate, rate, -1)
        assertOnTheFrameItSays(opens[0], got, 300L * rate)
        assertEquals(1, opened)
        assertTrue("the decoder's extractor is the one that was the probe", cp.main === opens[0])
        assertTrue("the old one stays at the end of the index", c.at == count && c.seeks == 0)
        assertTrue(opens[0].seeks > 0)
    }

    @Test fun aThirdResumeAddsNoExtractor() {
        val count = 23_000
        val bytes = { i: Int -> SampleIndex.hashOf(sampleBytes(i), 4) }
        val map = linear(secondsOf(count) + 500_000, count)
        val c = Cursor(count, map, bytes)
        var opened = 0
        val cp = Checkpoints(c) { opened++; Cursor(count, map, bytes) }
        cp.keep()
        while (c.timeUs() >= 0) {
            cp.fed(sampleBytes(c.at), 4, c.timeUs())
            c.advance()
        }
        var got = cp.resume(300L * rate, rate, -1)
        assertEquals(1, opened)
        assertOnTheFrameItSays(cp.main as Cursor, got, 300L * rate)
        got = cp.resume(60L * rate, rate, -1)
        assertEquals(2, opened)
        assertOnTheFrameItSays(cp.main as Cursor, got, 60L * rate)
        assertTrue("two resumes left no witness behind", c.at == count)
        got = cp.resume(200L * rate, rate, -1)
        assertEquals(2, opened)
        assertOnTheFrameItSays(cp.main as Cursor, got, 200L * rate)
        // A decoder that was moved by a seek nothing checked has no start to count from.
        val moved = Checkpoints(c) { c }
        moved.seekTo(5_000_000L)
        moved.keep()
        assertFalse(moved.hasCheckpoints)
    }

    // A resume that finds no place moves nothing the decoder reads with: the extractor stays the decoder's.
    @Test fun aResumeThatFindsNoPlaceLeavesTheDecodersExtractorTheDecoders() {
        val count = 23_000
        val bytes = { i: Int -> SampleIndex.hashOf(sampleBytes(i), 4) }
        val map = linear(secondsOf(count), count)
        val c = Cursor(count, map, bytes)
        val cp = Checkpoints(c) { Cursor(count, map, bytes) }
        cp.keep()
        while (c.timeUs() >= 0) {
            cp.fed(sampleBytes(c.at), 4, c.timeUs())
            c.advance()
        }
        val seeks = c.seeks
        assertEquals(SampleIndex.NOT_KNOWN, cp.resume(300L * rate, rate, 300L * rate))  // the decoder is on the target: no place behind it to go to
        assertTrue(cp.main === c)
        assertEquals(count, c.at)
        assertEquals(seeks, c.seeks)
    }

    // The decoder's extractor, put by a resume on a long copy, is astray at the first sample that is not the file's.
    @Test fun anExtractorPutOnALongCopyIsAstrayAtTheFirstSampleThatIsNotTheFiles() {
        val n = 16_000
        val shown = { i: Int -> if (i in 9_000 until 11_500) i - 6_000 else i }  // the stretch 3000..5500 is in the file again at 9000
        val bytes = { i: Int -> SampleIndex.hashOf(sampleBytes(shown(i)), 4) }
        val t3 = secondsOf(3_000)
        val map = { us: Long -> if (us < t3) us * n / secondsOf(n) else us * n / secondsOf(n) + 6_000 }
        val c = Cursor(n, map, bytes)
        val cp = Checkpoints(c) { Cursor(n, map, bytes) }
        cp.keep()
        while (c.at < 5_000) {
            cp.fed(sampleBytes(c.at), 4, c.timeUs())
            c.advance()
        }
        val got = cp.resume(3_600L * au, rate, -1)
        assertTrue("found", got >= 0)
        val d = cp.main as Cursor
        val p = ((got - SampleIndex.warmFrames(rate)) / au).toInt()
        assertEquals("on the copy of the place", p + 6_000, d.at)
        repeat(5_000 - p + 500) {
            assertFalse("astray inside what the copy shares", cp.astray)
            cp.fed(sampleBytes(shown(d.at)), 4, d.timeUs())
            d.advance()
        }
        assertFalse(cp.astray)
        cp.fed(sampleBytes(shown(d.at)), 4, d.timeUs())
        assertTrue("astray at the sample that is not the file's", cp.astray)
    }

    // ---- The redesign of the search (.agent_handoff/waveform_search_redesign.md): the review of round 10. ----

    private fun frames(us: Long) = us * rate / 1_000_000L
    private fun samples(us: Long) = (frames(us) / au).toInt()

    /** The checkpoint is a sample at most [boundUs] before the target, and the frame says which (plus a sample's rounding). */
    private fun assertDropAtMost(name: String, c: Cursor, got: Long, target: Long, boundUs: Long) {
        assertEquals(name, c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
        assertTrue("$name: $got is past $target", got in 1..target)
        assertTrue("$name: dropped ${target - got} frames", target - got <= frames(boundUs) + au + 2)
    }

    // Review item 1. The probe lands in silence that was not read, and the music after it is a byte for byte copy of
    // music that was read: walked through, it was taken for the place that was copied. Silence is no evidence, and
    // an unread part cannot be told from a read one by what it holds; it was the music before it that tells.
    @Test fun unreadSilenceThenACopyOfReadMusicIsNeverEvidenceOfPlace() {
        val read = 6_000
        val target = (read - 100).toLong() * au
        val targetUs = secondsOf(read - 100)
        for (silence in listOf(1, 40, 2000)) for (early in listOf(1L, 5L, 30L)) {
            val copy = read + silence
            val bytes = { i: Int ->
                when (i) {
                    in read until copy -> 7
                    in copy until copy + 300 -> music(read / 4 + i - copy)
                    else -> music(i)
                }
            }
            // The seeks that aim at the target land in the silence: the table of contents is a ramp over it.
            val tA = targetUs - early * 1_000_000L
            val tB = tA + (early + 5) * 1_000_000L
            val map = toc(0L to 0L, tA to read.toLong(), tB to copy.toLong(), tB + 10_000_000L to copy + samples(10_000_000L).toLong())
            val c = Cursor(copy + 300 + 2_000, map, bytes)
            val index = SampleIndex()
            c.feed(index, read)
            val name = "$silence silent samples, the ramp starts $early s before the target"
            val got = index.resume(c.probe, c, target, rate)
            if (silence == 1) {
                // One silent sample and then the copy cannot be told from a false sync (the first sample of a
                // landing may be a sample no place has) and the copy's own start: the same bytes. What is asked
                // of it is that it is not taken for a place: not found where it is not, and nothing moved.
                assertTrue("$name: $got", got == SampleIndex.NOT_KNOWN || (got > 0 && c.at < read))
                if (got == SampleIndex.NOT_KNOWN) assertEquals(name, 0, c.seeks)
                continue
            }
            assertTrue("$name: $got", got >= 0)
            assertOnTheFrameItSays(c, got, target)
            assertTrue("$name: sample ${c.at} was not read", c.at < read)
        }
    }

    // Review item 2. Silence that was read, ending shortly before the target: the search walked on through it a step
    // at a time. A map that is right finds the place in 3 seeks, and silence costs a few more, never a creep.
    @Test fun readSilenceDoesNotCreep() {
        val count = 23_000
        val targetSample = 11_000
        val target = targetSample.toLong() * au
        for (len in listOf(1, 8, 200, 1000, 5000)) for (endsBeforeUs in listOf(500_000L, 2_000_000L)) for (percent in listOf(50, 86, 100, 200)) {
            val end = targetSample - samples(endsBeforeUs)
            val silent = end - len until end
            val c = Cursor(count, linear(secondsOf(count) * percent / 100, count), { i -> if (i in silent) 7 else music(i) })
            val index = SampleIndex()
            c.feed(index, count)
            val name = "$len silent samples ending ${endsBeforeUs / 1000} ms before the target, container at $percent %"
            val got = index.resume(c.probe, c, target, rate)
            assertTrue("$name: $got", got >= 0)
            assertDropAtMost(name, c, got, target, SampleIndex.GOOD_US)
            // 5000 samples of silence, and a window of 7 samples of music at the end of it for the checkpoint: a
            // bisection of 5000 down to 7 is 10 probes by itself, and the two that find the silence's far side are
            // 2 more. 12 is for the rest.
            val most = if (len == 5000 && endsBeforeUs == 500_000L) 14 else 12
            assertTrue("$name: ${c.probe.seeks} seeks", c.probe.seeks <= most)
        }
        for (percent in listOf(50, 86, 100, 200)) {
            val c = Cursor(count, linear(secondsOf(count) * percent / 100, count))
            val index = SampleIndex()
            c.feed(index, count)
            val got = index.resume(c.probe, c, target, rate)
            assertDropAtMost("no silence, container at $percent %", c, got, target, SampleIndex.GOOD_US)
            assertTrue("no silence, container at $percent %: ${c.probe.seeks} seeks", c.probe.seeks <= 3)
        }
    }

    private inner class Case(val name: String, val c: Cursor, val readTo: Int)

    /** Shapes of file and of seek map that took the old search for as many calls as it liked. */
    private fun zoo(garbage: (Long) -> Boolean): List<Case> {
        val count = 23_000
        val claimed = secondsOf(count)
        val files = mapOf(
            "all silent" to ({ _: Int -> 7 } to count),
            "music islands" to ({ i: Int -> if (i % 2 == 0) 7 else music(i) } to count),
            "unread silence to the end" to ({ i: Int -> if (i >= 10_000) 7 else music(i) } to 10_000),
            "music" to ({ i: Int -> music(i) } to count),
            "silence in the read part" to ({ i: Int -> if (i in 9_000..14_000) 7 else music(i) } to count),
            "a copy" to ({ i: Int -> if (i in 12_000 until 14_000) music(i - 12_000) else music(i) } to 12_500),
        )
        val maps = mapOf(
            "100 %" to linear(claimed, count),
            "86 %" to linear(claimed * 86 / 100, count),
            "200 %" to linear(claimed * 2, count),
            "steps(4)" to steps(claimed, count, 4),
            "going back" to nonMonotone(claimed, count),
        )
        return files.flatMap { (fileName, file) ->
            maps.map { (mapName, map) -> Case("$fileName, container $mapName", Cursor(count, map, file.first, garbage), file.second) }
        }
    }

    private val targetsS = listOf(30L, 60L, 250L, 300L, 500L, 590L)

    // Review item 3. The old search had no bound on the calls it made: a walk through silence is a call a sample.
    @Test fun aResumeNeverExceedsTheCursorBudget() {
        for (garbage in listOf<(Long) -> Boolean>({ false }, { it > 0 })) for (case in zoo(garbage)) {
            val c = case.c
            val index = SampleIndex()
            c.feed(index, case.readTo)
            for (from in listOf(-1L, 20L * rate)) for (sec in targetsS) {
                c.calls = 0
                c.probe.calls = 0
                try {
                    index.resume(c.probe, c, sec * rate, rate, from)
                } catch (e: IllegalStateException) {
                    // the budget itself stops the main cursor: the caller turns that into LOST
                }
                assertTrue(
                    "${case.name}, $sec s from $from: ${c.calls} + ${c.probe.calls} calls",
                    c.calls + c.probe.calls <= SampleIndex.CURSOR_BUDGET,
                )
            }
        }
    }

    // Review item 5. A silence of 12 s or more in the read part: the search gave up at a limit of the walk.
    @Test fun readSilenceOf12sOrLongerDoesNotStopTheSearch() {
        val count = 23_000
        val targetSample = 11_000
        val target = targetSample.toLong() * au
        for (lenS in listOf(12L, 30L, 130L)) for (percent in listOf(86, 100, 200)) {
            val claimed = secondsOf(count) * percent / 100
            val len = samples(lenS * 1_000_000L)
            fun cursor(begins: Int) = Cursor(count, linear(claimed, count), { i -> if (i in begins until begins + len) 7 else music(i) })
            // (i) The silence ends 1 to 3 s before the target: there is music in the window.
            for (endsBeforeS in listOf(1L, 2L, 3L)) {
                val c = cursor(targetSample - samples(endsBeforeS * 1_000_000L) - len)
                val index = SampleIndex()
                c.feed(index, count)
                val name = "(i) $lenS s of silence ending $endsBeforeS s before the target, container at $percent %"
                val got = index.resume(c.probe, c, target, rate)
                assertTrue("$name: $got", got >= 0)
                assertDropAtMost(name, c, got, target, SampleIndex.GOOD_US)
            }
            // (ii) The silence covers the target, and the music ended at most 10 s before it.
            for (endedBeforeS in listOf(5L, 10L)) {
                val begins = targetSample - samples(endedBeforeS * 1_000_000L)
                val c = cursor(begins)
                val index = SampleIndex()
                c.feed(index, count)
                val name = "(ii) $lenS s of silence from $endedBeforeS s before the target, container at $percent %"
                val got = index.resume(c.probe, c, target, rate)
                assertTrue("$name: $got", got >= 0)
                assertDropAtMost(name, c, got, target, SampleIndex.DROP_MAX_US)
                assertTrue("$name: sample ${c.at} is in the silence", c.at < begins)
            }
            // (iii) The silence covers the target, and the music ended more than 12 s before it (a silence of
            // 12 s cannot cover a target that is 13 s past the last music: it is left out).
            if (lenS > 14) {
                val c = cursor(targetSample - samples(13_000_000L))
                val index = SampleIndex()
                c.feed(index, count)
                val before = c.at
                val name = "(iii) $lenS s of silence from 13 s before the target, container at $percent %"
                assertEquals(name, SampleIndex.NOT_KNOWN, index.resume(c.probe, c, target, rate))
                assertEquals(name, 0, c.seeks)
                assertEquals(name, before, c.at)
            }
        }
    }

    // A resume for the target of the one before it asks nothing of the file: what the probes learned stays.
    @Test fun aSecondResumeNearTheFirstUsesItsAnchors() {
        val count = 23_000
        for ((name, percent) in mapOf("twice too long" to 200, "an eighth too short" to 88, "right" to 100)) {
            val c = Cursor(count, linear(secondsOf(count) * percent / 100, count))
            val index = SampleIndex()
            c.feed(index, count)
            val first = index.resume(c.probe, c, 300L * rate, rate)
            assertOnTheFrameItSays(c, first, 300L * rate)
            val seeks = c.probe.seeks
            assertTrue("$name: no probe was made", seeks > 0)
            assertEquals(name, first, index.resume(c.probe, c, 300L * rate, rate))
            assertEquals("$name: probes for the same target", seeks, c.probe.seeks)
        }
    }

    // AOSP takes a header at the landing as it is: the first sample may be a false sync. Both cursors skip it.
    @Test fun aFalseSyncLandingIsSkippedOnBothCursors() {
        val count = 23_000
        val claimed = mapOf(
            "twice too long" to secondsOf(count) * 2,
            "an eighth too short" to secondsOf(count) * 88 / 100,
            "right" to secondsOf(count),
            "0.5 s too long" to secondsOf(count) + 500_000,
        )
        for ((name, us) in claimed) {
            val c = Cursor(count, linear(us, count), garbage = { it > 0 })
            val index = SampleIndex()
            c.feed(index, count)
            val got = index.resume(c.probe, c, 300L * rate, rate)
            assertTrue("$name: $got", got >= 0)
            assertOnTheFrameItSays(c, got, 300L * rate)
            assertTrue(c.probe.seeks > 0)
            assertEquals(name, c.at.toLong() * au * 1_000_000L / rate, index.fed(c.hash(), c.timeUs()))
            assertFalse(name, index.astray)
        }
    }

    // A map that goes back as the time grows: two places that each say where, and disagree.
    @Test fun aStrongConflictIsNotKnownAndMovesNothing() {
        val count = 6_000
        val c = Cursor(count, nonMonotone(secondsOf(count), count))
        val index = SampleIndex()
        c.feed(index, count)
        val at = c.at
        for (round in 1..2) {
            val probed = c.probe.seeks
            assertEquals("round $round", SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 100L * rate, rate))
            assertEquals(0, c.seeks)
            assertEquals(at, c.at)
            // The anchors that disagreed are gone: each round asks the file again (fixes 1, item 2).
            assertTrue("round $round: ${c.probe.seeks - probed} probes", c.probe.seeks - probed >= 2)
        }
    }

    // A main extractor that lands one sample off the probe's (the same seek, the same file, and not the same sample):
    // LOST, and what the anchors said is not what the extractor does, so they are gone (fixes 1, item 2).
    @Test fun aMainExtractorOffByOneIsLostAndTheAnchorsAreGone() {
        val count = 23_000
        val linear = linear(secondsOf(count), count)
        val probe = Cursor(count, linear)
        val main = Cursor(count, { us -> linear(us) + 1 })
        val index = SampleIndex()
        probe.feed(index, count)
        for (round in 1..2) {
            val probed = probe.seeks
            assertEquals("round $round", SampleIndex.LOST, index.resume(probe, main, 300L * rate, rate))
            assertTrue("round $round: the anchors were used again, ${probe.seeks - probed} probes", probe.seeks - probed > 0)
        }
    }

    // Nothing but a lost main cursor leads to a read from 0, and a read from 0 is the frame 0.
    @Test fun aForwardSeekNeverReturnsZero() {
        for (garbage in listOf<(Long) -> Boolean>({ false }, { it > 0 })) for (case in zoo(garbage)) {
            val c = case.c
            val index = SampleIndex()
            c.feed(index, case.readTo)
            for (from in listOf(-1L, 20L * rate, 200L * rate)) for (sec in targetsS) {
                val got = index.resume(c.probe, c, sec * rate, rate, from)
                assertTrue("${case.name}, $sec s from $from: $got", got != 0L)
            }
        }
    }

    // Fixes 1, item 1. 394 samples from 464 are copied to 2511 (a file of 6725), a container that says 54 % of its
    // length, and only the first 2510 samples are read. A resume for a target at sample 1392 makes its first probe
    // land in the copy, which reads a run that is in the index once: a strong anchor (the extractor is on the copy,
    // which the bytes cannot tell from the original). A resume for sample 600 then uses it. When the file has been
    // read from 0 the run is in the index twice: a seek to that time lands on one of two places, no checkpoint. The
    // anchor was used again for each resume near it, every one astray, for good.
    private val count = 6_725
    private val copyFrom = 464
    private val copyTo = 2_511
    private val copyLen = 394
    private val copied = { i: Int -> music(if (i in copyTo until copyTo + copyLen) i - (copyTo - copyFrom) else i) }
    private fun fileWithAnUnreadCopy() = Cursor(count, linear(secondsOf(count) * 54 / 100, count), copied)

    /** The unread copy: the index of the first [copyTo] - 1 samples, and the anchor made in the copy is used. */
    private fun anAnchorInTheUnreadCopy(): Pair<Cursor, SampleIndex> {
        val c = fileWithAnUnreadCopy()
        val index = SampleIndex()
        c.feed(index, copyTo - 1)
        index.resume(c.probe, c, 1_392L * au, rate)
        val got = index.resume(c.probe, c, 600L * au, rate)
        assertTrue("$got", got >= 0)
        assertTrue("the seek did not land in the copy: ${c.at}", c.at in copyTo until copyTo + copyLen)
        return c to index
    }

    @Test fun aStrongAnchorWhoseRunTheIndexNowHoldsTwiceIsNotUsed() {
        val (c, index) = anAnchorInTheUnreadCopy()
        c.seekTo(0)
        index.atStart()
        c.feed(index, count)  // the whole file is read now: where resume puts the extractor is where the frame says
        assertEquals(count, index.size)
        for (sample in 600..640 step 4) {
            val got = index.resume(c.probe, c, sample.toLong() * au, rate)
            if (got < 0) continue
            val p = ((got - SampleIndex.warmFrames(rate)) / au).toInt()
            assertEquals("target sample $sample: the frame says $p", p, c.at)
        }
    }

    // The place a resume put the extractor on was another place with the same bytes: the anchor is not used again.
    @Test fun anAnchorThatEndedAstrayIsProbedAgain() {
        val (c, index) = anAnchorInTheUnreadCopy()
        while (!index.astray && c.at < count) {  // read on, in the copy and past it
            index.fed(c.hash(), c.timeUs())
            c.advance()
        }
        assertTrue(index.astray)
        val seeks = c.probe.seeks
        index.resume(c.probe, c, 600L * au, rate)
        assertTrue("the anchor that ended astray was used again", c.probe.seeks > seeks)
    }

    /**
     * A seek map that is told where each seek lands: the first seek time asked lands on [landings][0], the next new
     * one on [landings][1] and so on, then on [rest]; a time asked twice lands where it did. (What a probe asks is up to
     * the search; where it lands is up to the file.)
     */
    private fun scripted(vararg landings: Int, rest: Int): (Long) -> Long {
        val seen = HashMap<Long, Int>()
        return { us -> seen.getOrPut(us) { if (seen.size < landings.size) landings[seen.size] else rest }.toLong() }
    }

    // Fixes 1, item 2. A file of 6000 samples, of which 4000 are read: a silence of 10 samples at 800 and, unread, one
    // of 100 at 4000 and a copy of 700..798 at 4200. The first probe lands in the unread silence (it matches the read
    // one at 800: a weak anchor whose upper bound is what was not read), the second on sample 690. For a target
    // further on the next probe lands, at a later seek time, in the copy: a run that is in the index once, at 790,
    // behind an anchor that is further on (800) and may be unread: the seek is on the copy, not at 790.
    private val scriptBytes = { i: Int ->
        when (i) {
            in 800 until 810, in 4000 until 4100 -> 7
            in 4200 until 4299 -> music(i - 4200 + 700)
            else -> music(i)
        }
    }

    @Test fun aStrongRunBehindAnAnchorThatMayBeUnreadIsACopyAndNotAPlace() {
        val c = Cursor(6_000, scripted(4_050, 690, 4_290, rest = 6_000), scriptBytes)
        val index = SampleIndex()
        c.feed(index, 4_000)
        val first = index.resume(c.probe, c, 712L * au, rate)
        assertTrue("first: $first", first >= 0)
        assertEquals(690, c.at)
        val got = index.resume(c.probe, c, 862L * au, rate)
        if (got >= 0) {
            val p = ((got - SampleIndex.warmFrames(rate)) / au).toInt()
            assertEquals("the frame says $p", p, c.at)
        }
    }

    // Fixes 1, item 2. The seek times and where they land do not agree here (a map that goes back, which a table of
    // contents nobody checked may do): a seek to 608 lands on 835, and one to 585 (before it) on the copy, which is
    // unread (the anchor of the silence is further on, and may be unread). What is later than a landing that is past
    // what was read is past as well: the anchor at 835 is not a checkpoint any more, and the next resume does not take it.
    @Test fun anAnchorAfterALandingPastWhatWasReadIsNotACheckpointAnyMore() {
        val c = Cursor(6_000, scripted(4_050, 590, 835, 4_285, rest = 6_000), scriptBytes)
        val index = SampleIndex()
        c.feed(index, 4_000)
        assertTrue(index.resume(c.probe, c, 612L * au, rate) >= 0)  // t1: the silence, unread; t2: 590
        assertTrue(index.resume(c.probe, c, 882L * au, rate) >= 0)  // 835
        assertEquals(835, c.at)
        index.resume(c.probe, c, 842L * au, rate)  // the copy
        val got = index.resume(c.probe, c, 882L * au, rate)
        if (got >= 0) {
            val p = ((got - SampleIndex.warmFrames(rate)) / au).toInt()
            assertEquals("the frame says $p", p, c.at)
            assertTrue("the anchor at 835 was used", p != 835)
        }
    }

    // Fixes 1, item 2. The first probe lands in the unread silence: it matches the read one at 800, and may be on what
    // was not read, so the places it matches (800..802) are no upper bound. A seek to an earlier time lands on 850,
    // which is in the index, once, past all of them: that is no conflict (the first one is on what was not read), and
    // the search goes on to the place at 690.
    @Test fun aSilenceThatMayBeUnreadSetsNoUpperBoundOnTheLandingsBeforeIt() {
        val c = Cursor(6_000, scripted(4_050, 850, 690, rest = 6_000), scriptBytes)
        val index = SampleIndex()
        c.feed(index, 4_000)
        val target = 712L * au
        val got = index.resume(c.probe, c, target, rate)
        assertTrue("$got", got >= 0)
        assertEquals(690, c.at)
        assertOnTheFrameItSays(c, got, target)
    }

    // Fixes 1, item 2. The decoder fed 3 samples before the index began ([lead]); a table of contents that says the
    // first 30 s are the first samples (flat) sends the first probe to one of them. Its run is not in the index, but
    // its tail is the index's head: it is not "past what was read", and the seeks after 30 s are still to be tried.
    @Test fun aLandingInTheSamplesBeforeTheIndexIsNotPastWhatWasRead() {
        val count = 4_000
        val flatUs = 30_000_000L
        val map = { us: Long -> if (us < flatUs) us * 2 / flatUs else 3 + (us - flatUs) * rate / (au * 1_000_000L) }
        val c = Cursor(count, map)
        val index = SampleIndex(lead = 3)
        index.atStart()
        c.feed(index, count)
        assertEquals(count - 3, index.size)
        val target = 700L * au
        val got = index.resume(c.probe, c, target, rate)
        assertTrue("$got", got >= 0)
        assertOnTheFrameItSays(c, got, target)
    }

    // Fixes 2, item 1. The anchor that ended astray is dropped, and the seek that made it, at that time or another,
    // lands on the copy again (the same file, the same seek map): the run it reads is in the index once and is a
    // strong landing again, every resume, every one astray, for as long as the copy is not read. A run that was on a
    // copy is no checkpoint: the resumes after it are on the sample they say, or none.
    @Test fun aSeekThatEndedAstrayOnACopyIsNotTakenForAPlaceAgain() {
        val (c, index) = anAnchorInTheUnreadCopy()
        var astrays = 0
        for (round in 1..4) {
            while (!index.astray && c.at < count) {  // read on, in the copy and past it
                index.fed(c.hash(), c.timeUs())
                c.advance()
            }
            if (round == 1) assertTrue("the copy did not end astray", index.astray)
            if (index.astray) astrays++
            c.seekTo(0)  // the decoder redoes the seek from 0, as far as the target, and not as far as the copy
            index.atStart()
            c.feed(index, copyTo - 1)
            for (sample in listOf(600, 604, 612, 628, 640, 700)) {
                val got = index.resume(c.probe, c, sample.toLong() * au, rate)
                if (got < 0) continue
                assertEquals("round $round, sample $sample: the frame says", c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
                assertTrue("round $round, sample $sample: on the copy at ${c.at}", c.at < copyTo)
            }
        }
        assertEquals("the same copy ended astray again", 1, astrays)
    }

    // Fixes 2, item 2. The anchors after the index grew are the ones a scan of the whole index keeps.
    @Test fun refreshKeepsTheStrongAnchorsAFullScanKeeps() {
        fun field(name: String) = SampleIndex::class.java.getDeclaredField(name).also { it.isAccessible = true }
        val aT = field("aT")
        val aLo = field("aLo")
        val aHi = field("aHi")
        val aStrong = field("aStrong")
        val aN = field("aN")
        val softSize = field("softSize")
        val refresh = SampleIndex::class.java.getDeclaredMethod("refresh").also { it.isAccessible = true }
        val run = SampleIndex.RUN
        var kept = 0
        var dropped = 0
        for (seed in 1..300) {
            val rnd = java.util.Random(seed.toLong())
            val n = 300 + rnd.nextInt(1200)
            val file = IntArray(n) { music(it) }
            repeat(1 + rnd.nextInt(4)) {  // parts that are there twice, so that the index growing makes a run a copy
                val len = run + rnd.nextInt(40)
                val dst = len + rnd.nextInt(n - 2 * len)
                val src = rnd.nextInt(dst - len + 1)
                for (i in 0 until len) file[dst + i] = file[src + i]
            }
            val index = SampleIndex()
            var size = 20 + rnd.nextInt(n / 2)
            for (i in 0 until size) index.fed(file[i], i * 26_122L)
            fun count(p: Int, upTo: Int): Int {
                var c = 0
                for (i in 0..upTo - run) {
                    var m = 0
                    while (m < run && file[i + m] == file[p + m]) m++
                    if (m == run) c++
                }
                return c
            }
            var anchors = (0..size - run).filter { count(it, size) == 1 }.shuffled(rnd).take(SampleIndex.ANCHORS).sorted()
            aN.setInt(index, anchors.size)
            softSize.setInt(index, size)
            for ((k, p) in anchors.withIndex()) {
                (aT.get(index) as LongArray)[k] = k * 1_000L
                (aLo.get(index) as IntArray)[k] = p
                (aHi.get(index) as IntArray)[k] = p
                (aStrong.get(index) as BooleanArray)[k] = true
            }
            while (size < n) {  // it grows in steps, and refresh looks at each
                val to = minOf(n, size + 1 + rnd.nextInt(n / 3))
                for (i in size until to) index.fed(file[i], i * 26_122L)
                size = to
                refresh.invoke(index)
                val left = (0 until aN.getInt(index)).map { (aLo.get(index) as IntArray)[it] }
                val expected = anchors.filter { count(it, size) == 1 }
                assertEquals("seed $seed, size $size", expected, left)
                kept += expected.size
                dropped += anchors.size - expected.size
                anchors = expected
            }
        }
        assertTrue("the anchors that were dropped: $dropped, kept: $kept", dropped > 20 && kept > 1000)
    }

    // Fixes 2, item 4 (seed 65 of the property test). A part of 100 samples at 1000 is there twice, the copy at 3000, and
    // the index ends where the original does. A resume lands in the copy, 15 samples before the end of the index (the
    // bytes cannot tell it from the original), and the decoder reads on: past the end of the original, which is the end
    // of the index, so nothing is compared and the samples of the copy's end are appended to the index as if they
    // followed the original. They are not what follows it, and nothing can say so: until a read from 0 has been over
    // them no run in them is a place.
    private val provCopy = { i: Int -> music(if (i in 3000 until 3100) i - 2000 else i) }

    @Test fun samplesAppendedAfterACopyAreNoCheckpointUntilAReadFromTheStart() {
        val c = Cursor(4_000, scripted(3_085, 3_185, rest = 6_000), provCopy)
        val index = SampleIndex()
        c.feed(index, 1_100)
        val first = index.resume(c.probe, c, 1_105L * au, rate)
        assertTrue("first: $first", first >= 0)
        assertEquals(3_085, c.at)  // the copy: the extractor is on 3085, the frame says 1085
        for (i in 0 until 130) {  // read on: past the copy's end, the index grows by what follows the copy
            index.fed(c.hash(), c.timeUs())
            c.advance()
        }
        assertEquals(1_215, index.size)
        assertFalse(index.astray)
        // The probe lands at 3185, which the index holds once now, at 1185: not a place the frame can be taken from.
        // (The first landing is still the anchor at 1085, a copy that the index alone cannot tell from the original.)
        val got = index.resume(c.probe, c, 1_200L * au, rate)
        if (got >= 0) {
            val p = ((got - SampleIndex.warmFrames(rate)) / au).toInt()
            assertTrue("the frame says $p, the extractor is on ${c.at}", p == 1_085 || p == c.at)
        }
    }

    // Fixes 3, item 5 (seed 19959 of the session sim). The same file, and the decoder was put on the copy and read on: the
    // index holds what follows the copy from 1100 on. A seek then lands on the right place, 1030, and the decoder reads
    // on to 1100, where the index is wrong. That is astray (the index is not the file), but the place is no copy: it is
    // not remembered as one, and a seek to it is probed again.
    @Test fun aRightPlaceThatMeetsTheProvisionalSamplesIsNoCopy() {
        val c = Cursor(4_000, scripted(3_085, 1_030, rest = 6_000), provCopy)
        val index = SampleIndex()
        c.feed(index, 1_100)
        assertTrue(index.resume(c.probe, c, 1_105L * au, rate) >= 0)
        assertEquals(3_085, c.at)
        playOn(c, index, 130)
        assertEquals(1_215, index.size)
        val got = index.resume(c.probe, c, 1_050L * au, rate)
        assertTrue("$got", got >= 0)
        assertEquals(1_030, c.at)
        playOn(c, index, 100)
        assertTrue("the index is wrong from 1100 on", index.astray)
        val xN = SampleIndex::class.java.getDeclaredField("xN").also { it.isAccessible = true }
        assertEquals("a place that met wrong samples is no copy", 0, xN.getInt(index))
        assertEquals("what nothing confirmed is dropped", 1_100, index.size)
    }

    // Fixes 3, item 4. What the index remembers of the copies that went astray is of the index as it was: a read from 0 that
    // finds it wrong from some sample on (the provisional samples of the file above) cuts it back, and the memory goes with
    // it. (A second copy, 400..500 at 2000, that a seek lands on and ends astray, is remembered.)
    @Test fun theMemoryOfCopiesGoesWhenTheIndexIsCutBack() {
        val bytes = { i: Int -> music(if (i in 3000 until 3100) i - 2000 else if (i in 2000 until 2100) i - 1600 else i) }
        val c = Cursor(4_000, scripted(3_085, 2_050, rest = 6_000), bytes)
        val index = SampleIndex()
        c.feed(index, 1_100)
        assertTrue(index.resume(c.probe, c, 1_105L * au, rate) >= 0)
        playOn(c, index, 130)
        assertEquals(1_215, index.size)
        assertTrue(index.resume(c.probe, c, 465L * au, rate) >= 0)
        assertEquals(2_050, c.at)
        playOn(c, index, 100)
        assertTrue(index.astray)
        val xN = SampleIndex::class.java.getDeclaredField("xN").also { it.isAccessible = true }
        assertEquals("the copy that went astray is remembered", 1, xN.getInt(index))
        index.atStart()
        Cursor(4_000, linear(secondsOf(4_000), 4_000), bytes).feed(index, 1_300)  // the read from 0: the index is wrong from 1100 on, and is cut back there
        assertEquals(1_300, index.size)
        assertEquals("the index was cut back, and what it remembered of the copies goes", 0, xN.getInt(index))
    }

    private fun playOn(c: Cursor, index: SampleIndex, n: Int) {
        for (i in 0 until n) {
            if (c.timeUs() < 0 || index.astray) break
            index.fed(c.hash(), c.timeUs())
            c.advance()
        }
    }

    // Fixes 3, item 1. A forward seek far from the end of the index, 500 samples before it, and the decoder plays on from
    // 1468 to 25000: the samples played on are provisional (the root is 500 samples below the end of the index), and the first
    // seek back makes the crossing confirmation from where the root's line of seek times says the original is, and the
    // checkpoints are found in what was played on. (Without it every seek back was NOT_KNOWN, and the decoder redid it from 0.)
    @Test fun whatWasPlayedOnAfterAForwardSeekIsFoundAgain() {
        val n = 30_000
        val c = Cursor(n, linear(secondsOf(n), n))
        val index = SampleIndex()
        c.feed(index, 2_000)
        assertTrue(index.resume(c.probe, c, 1_500L * au, rate, 2_000L * au) >= 0)
        playOn(c, index, 25_000 - c.at)
        for (t in listOf(24_000, 22_000, 15_000, 5_000)) {
            val seeks = c.probe.seeks
            val got = index.resume(c.probe, c, t.toLong() * au, rate, c.at.toLong() * au)
            assertTrue("target $t: $got", got >= 0)
            assertOnTheFrameItSays(c, got, t.toLong() * au)
            assertTrue("target $t: ${c.probe.seeks - seeks} probes", c.probe.seeks - seeks <= 6)
            playOn(c, index, 100)
        }
    }

    // Fixes 3, item 2. The copy of the unread-copy file went astray (the redo from 0 reads the file in the index), the
    // index has grown past the copy, and the copy is no longer to be remembered: the seeks before and in the original that
    // were barred for it find their checkpoints again (the figures of the version that did not remember copies at all).
    @Test fun aCopyThatWentAstrayIsForgottenOnceTheIndexHoldsIt() {
        val (c, index) = anAnchorInTheUnreadCopy()
        while (!index.astray && c.at < count) {
            index.fed(c.hash(), c.timeUs())
            c.advance()
        }
        assertTrue(index.astray)
        c.seekTo(0)
        index.atStart()
        c.feed(index, count)
        for ((t, atLeast) in listOf(470 to 439, 600 to 463, 800 to 463, 860 to 463)) {
            val got = index.resume(c.probe, c, t.toLong() * au, rate)
            assertTrue("target $t: $got", got >= 0)
            val p = ((got - SampleIndex.warmFrames(rate)) / au).toInt()
            assertEquals("target $t", p, c.at)
            assertTrue("target $t: the checkpoint $p is before $atLeast", p >= atLeast)
        }
    }

    @Test fun samplesAppendedAfterACheckpointAreAPlaceOnceAReadFromTheStartHasBeenOverThem() {
        val count = 4_000
        val c = Cursor(count, linear(secondsOf(count), count))
        val index = SampleIndex()
        c.feed(index, 1_000)
        val first = index.resume(c.probe, c, 900L * au, rate)
        assertTrue("first: $first", first >= 0)
        for (i in 0 until 400) {  // read on from the checkpoint, past the end of the index
            index.fed(c.hash(), c.timeUs())
            c.advance()
        }
        c.seekTo(0)
        index.atStart()
        c.feed(index, index.size)  // the read from the start
        val got = index.resume(c.probe, c, 1_300L * au, rate)
        assertTrue("$got", got >= 0)
        assertOnTheFrameItSays(c, got, 1_300L * au)
        assertTrue("a sample past the old end of the index is the checkpoint", c.at > 1_000)
    }

    // Fixes 4, step 2. Each resume takes its times from the index; the extractor's microsecond truncation, always the
    // same way, must not add up over chained resumes (it was 1471 samples a frame off after 30 hops).
    @Test fun chainedResumesKeepTheTimesOnTheFrameGrid() {
        val count = 40_000
        val c = Cursor(count, linear(secondsOf(count), count), bytes = { it * -1640531527 + 7 })
        val index = SampleIndex(lead = 0)
        val timesField = SampleIndex::class.java.getDeclaredField("times").also { it.isAccessible = true }
        c.feed(index, 2_000)
        for (hop in 1..30) {
            val got = index.resume(c.probe, c, (index.size - 50).toLong() * au + 17, rate)
            assertTrue("hop $hop: $got", got >= 0)
            c.feed(index, c.at + 400)
            val times = timesField.get(index) as LongArray
            for (i in 0 until index.size) {
                assertEquals("hop $hop sample $i", i.toLong() * au, SampleIndex.frameOf(times[i], rate))
            }
        }
    }

    // Fixes 4, step 6. Repros of the review of fixes 3 (R4, armingThenRewind, residue). The numbers below are what the
    // provisional mechanism of step 7 must reach; where HEAD is not there yet, the assert holds HEAD to what it does
    // now (so a gate that is looser than HEAD's fails), and step 7 tightens it to the target.

    /** The sample the index put the extractor on, from the frame [resume] answered. */
    private fun placeOf(got: Long) = if (got >= 0) ((got - SampleIndex.warmFrames(rate)) / au).toInt() else -1

    /** The redo from 0 that [MrTransport] does after a seek that found nothing. */
    private fun redoFromZero(c: Cursor, index: SampleIndex, to: Int) {
        c.seekTo(0)
        index.atStart()
        c.feed(index, to)
    }

    /**
     * Fixes 3, item 1, as the review measured it (R4). The decoder is at the end of the index, the user goes back
     * about 10 s and plays a second, then skips past what was read; the decoder plays on 4000 samples, and seeks
     * back 200, 1000, 2500 and 3800 samples. A skip past what was read is not a copy that ends where the index does,
     * so the samples played on after it are places: 0 of 288 seeks back are NOT_KNOWN (the crossing confirmation
     * confirms them; HEAD, whose provisional mark stayed on after such a skip: 72).
     */
    @Test fun skipPastAfterRewind() {
        val n = 30_000
        var total = 0
        var notKnown = 0
        var wrong = 0
        for (pct in listOf(100, 54, 180)) for (front in listOf(2_000, 5_000, 11_111)) for (ahead in listOf(50, 100, 300, 1000)) for (fromKnown in listOf(true, false)) {
            val c = Cursor(n, { us -> us * n / (secondsOf(n) * pct / 100) })
            val index = SampleIndex()
            c.feed(index, front)
            val rewound = index.resume(c.probe, c, (front - 400).toLong() * au, rate, front.toLong() * au)
            assertTrue("rewind $pct $front: $rewound", rewound >= 0)
            playOn(c, index, 40)
            val skipped = index.resume(c.probe, c, (front + ahead).toLong() * au, rate, if (fromKnown) c.at.toLong() * au else -1L)
            if (skipped < 0) continue
            playOn(c, index, 4_000)
            val end = c.at
            for (back in listOf(200, 1000, 2500, 3800)) {
                val t = end - back
                val got = index.resume(c.probe, c, t.toLong() * au, rate, end.toLong() * au)
                total++
                if (got < 0) notKnown++ else if (placeOf(got) != c.at) wrong++
                if (got >= 0) playOn(c, index, 50) else redoFromZero(c, index, t)
            }
        }
        println("skipPastAfterRewind: $notKnown of $total seeks back NOT_KNOWN, $wrong wrong place")
        assertEquals("seeks back", 288, total)
        assertEquals("a place that is not where the extractor is", 0, wrong)
        assertEquals("seeks back that are NOT_KNOWN (HEAD: 72)", 0, notKnown)
    }

    /**
     * Fixes 3, item 1. Decoder at the end of the index (2000), then either a step back inside the ring, or a rewind
     * to 1500 and a skip to 2400, then play on to 25000. Seeks back to 24800, 24000, 22000, 15000 and 5000 are each
     * found within 1 s (both cases; a39d6d9 and HEAD find case 0; HEAD, case 1: 5 of them are not).
     */
    @Test fun armingThenRewind() {
        val n = 30_000
        val notKnown = IntArray(2)
        for (case in 0..1) {
            val c = Cursor(n, linear(secondsOf(n), n))
            val index = SampleIndex()
            c.feed(index, 2_000)
            val first = if (case == 0) index.resume(c.probe, c, 1_985L * au, rate, 2_000L * au)
            else {
                index.resume(c.probe, c, 1_500L * au, rate, 2_000L * au)
                playOn(c, index, 30)
                index.resume(c.probe, c, 2_400L * au, rate, c.at.toLong() * au)
            }
            assertTrue("case $case: $first", first >= 0)
            playOn(c, index, 25_000 - c.at)
            for (t in listOf(24_800, 24_000, 22_000, 15_000, 5_000)) {
                val got = index.resume(c.probe, c, t.toLong() * au, rate, c.at.toLong() * au)
                if (got < 0) {
                    notKnown[case]++
                    continue
                }
                assertEquals("case $case target $t", c.at, placeOf(got))
                assertTrue("case $case target $t: ${t - placeOf(got)} samples back", (t - placeOf(got)).toLong() * au <= rate)
                playOn(c, index, 100)
            }
        }
        println("armingThenRewind: NOT_KNOWN case 0 ${notKnown[0]}, case 1 ${notKnown[1]}")
        assertEquals("case 0", 0, notKnown[0])
        assertEquals("case 1 (HEAD: 5)", 0, notKnown[1])
    }

    /**
     * Fixes 3, residue. The provisional test's file (a copy of 1000..1100 at 3000..3100), the index end moved from 1100
     * to 1099, 1095 and 1090. The first seek lands on the copy, the decoder plays on, a second seek goes by what was
     * played. Whatever it says must be where the extractor is: no WRONG PLACE (HEAD: 4 of 4; now NOT_KNOWN for
     * those: the root is no anchor while it is unconfirmed).
     */
    @Test fun residue() {
        val provCopy = { i: Int -> music(if (i in 3000 until 3100) i - 2000 else i) }
        var wrong = 0
        for ((end, land) in listOf(1_100 to 3_085, 1_099 to 3_050, 1_095 to 3_040, 1_090 to 3_020)) {
            val c = Cursor(4_000, scriptedLandings(land, land + 135, rest = 6_000), provCopy)
            val index = SampleIndex()
            c.feed(index, end)
            index.resume(c.probe, c, (land - 2000 + 20).toLong() * au, rate)
            playOn(c, index, 250)
            val got = index.resume(c.probe, c, (land - 2000 + 135 + 30).toLong() * au, rate)
            val isWrong = got >= 0 && placeOf(got) != c.at
            println("residue end $end: second -> p ${placeOf(got)} on ${c.at}${if (isWrong) " WRONG PLACE" else ""}")
            if (isWrong) wrong++
        }
        assertEquals("WRONG PLACE of 4 (HEAD: 4)", 0, wrong)
    }

    /** A map that lands the first seeks (each time asked for once) on [landings], and every later one on [rest]. */
    private fun scriptedLandings(vararg landings: Int, rest: Int): (Long) -> Long {
        val seen = HashMap<Long, Int>()
        return { us -> seen.getOrPut(us) { if (seen.size < landings.size) landings[seen.size] else rest }.toLong() }
    }

    private fun sampleBytes(i: Int): ByteBuffer = ByteBuffer.allocate(4).putInt(0, i * -1640531527)
}
