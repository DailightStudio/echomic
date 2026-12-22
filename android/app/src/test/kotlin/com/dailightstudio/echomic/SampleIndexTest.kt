package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The checkpoints of a seek by decoding, against extractors whose seek does not land where it says. */
class SampleIndexTest {
    private val rate = 44100
    private val au = 1152

    /**
     * A file of [count] samples of 1152 frames. [map]: the sample a seek to a time lands on. The sample it lands
     * on is given the time that was asked for, as AOSP's MP3 extractor does. [bytes]: what a sample holds.
     */
    private inner class Cursor(
        val count: Int,
        val map: (Long) -> Long,
        val bytes: (Int) -> Int = { it * -1640531527 },
    ) : SampleCursor {
        var at = 0
        var seeks = 0
        private var basisUs = 0L
        private var basisAt = 0

        /** A second extractor on the same file. */
        val probe by lazy { Cursor(count, map, bytes) }

        override fun seekTo(us: Long) {
            seeks++
            at = map(us).coerceIn(0L, count.toLong()).toInt()
            basisUs = us
            basisAt = at
        }
        override fun timeUs() = if (at >= count) -1L else basisUs + (at - basisAt) * au * 1_000_000L / rate
        override fun hash() = bytes(at)
        override fun advance() { at++ }

        /** Reads on in order, as a decoder does, up to sample [to]. */
        fun feed(index: SampleIndex, to: Int) {
            while (at < to) {
                index.fed(hash(), timeUs())
                at++
            }
        }
    }

    private fun linear(claimedUs: Long, count: Int): (Long) -> Long = { us -> us * count / claimedUs }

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
}
