package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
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
                val got = index.resume(c, sec * rate, rate)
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
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c, 100L * rate, rate))
        c.feed(index, 3_000)  // 78 s
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c, 100L * rate, rate))
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c, 2L * rate, rate))  // as near the start as 0 is
        assertEquals(3_000, c.at)
        assertEquals(0, c.seeks)
        assertOnTheFrameItSays(c, index.resume(c, 70L * rate, rate), 70L * rate)
    }

    // A seek that lands in a part that was not read holds nothing the index knows: never taken for a place.
    @Test fun aLandingPastWhatWasReadIsTriedAgainEarlier() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) * 58 / 66, count))  // lands 14 % late
        val index = SampleIndex()
        c.feed(index, 2_000)  // 52 s
        assertOnTheFrameItSays(c, index.resume(c, 51L * rate, rate), 51L * rate)
    }

    @Test fun silenceSaysNothingAboutWhereItIs() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) * 2, count), bytes = { 7 })
        val index = SampleIndex()
        c.feed(index, count)
        assertEquals(SampleIndex.LOST, index.resume(c, 300L * rate, rate))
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

    @Test fun theIndexIsBounded() {
        val c = Cursor(10_000, linear(secondsOf(10_000), 10_000))
        val index = SampleIndex(cap = 4_000)
        c.feed(index, 10_000)
        assertEquals(4_000, index.size)
        assertOnTheFrameItSays(c, index.resume(c, 60L * rate, rate), 60L * rate)
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c, 200L * rate, rate))
    }
}
