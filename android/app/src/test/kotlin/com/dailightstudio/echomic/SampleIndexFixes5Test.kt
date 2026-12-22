package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Waveform search fixes 5 (.agent_handoff/waveform_search_fixes_5.md): what a resume does with the samples the
 * decoder appended after it, on seek maps that are not linear. The reviewer's repros of fixes 4 (Rev4, Rev4b).
 *
 * The tests of item 1 (Rev4 wobble, Rev4b sweep and stepBack) are in [SampleIndexFixes6Test]: they need the witness, and
 * on the two-cursor call without one they cannot pass (see "Fixes 6" in the handoff).
 */
class SampleIndexFixes5Test {
    private val rate = 44100
    private val au = 1152

    private fun music(i: Int) = i * -1640531527
    private fun secondsOf(samples: Int) = samples.toLong() * au * 1_000_000L / rate

    /** The extractor on a file of [count] samples; [map] is its seek, and a seek labels the landing with the time asked. */
    private inner class Cursor(val count: Int, val map: (Long) -> Long) : SampleCursor {
        var at = 0
        var seeks = 0
        private var basisUs = 0L
        private var basisAt = 0
        val probe by lazy { Cursor(count, map) }

        override fun seekTo(us: Long) {
            seeks++
            at = map(us).coerceIn(0L, count.toLong()).toInt()
            basisUs = us
            basisAt = at
        }
        override fun timeUs(): Long = if (at >= count) -1L else basisUs + (at - basisAt) * au * 1_000_000L / rate
        override fun hash(): Int = music(at)
        override fun advance() { at++ }

        /** Reads on in order, as a decoder does, up to sample [to]. */
        fun feed(index: SampleIndex, to: Int) {
            while (at < to) {
                index.fed(hash(), timeUs())
                at++
            }
        }

        /** The decoder plays on [k] samples from where the resume put it. */
        fun playOn(index: SampleIndex, k: Int) {
            repeat(k) {
                if (timeUs() >= 0 && !index.astray) {
                    index.fed(hash(), timeUs())
                    advance()
                }
            }
        }
    }

    private fun placeOf(got: Long) = if (got >= 0) ((got - SampleIndex.warmFrames(rate)) / au).toInt() else -1

    private fun assertRightPlace(what: String, got: Long, c: Cursor) {
        assertTrue("$what: NOT_KNOWN", got >= 0)
        assertEquals("$what: the extractor is not where the frame says", c.at, placeOf(got))
    }

    private fun field(ix: SampleIndex, name: String) = SampleIndex::class.java.getDeclaredField(name).also { it.isAccessible = true }.get(ix)

    /**
     * Item 2 and 4. A file of 12000 samples whose map is the line up to sample 1700 and 2.5 times as steep after it. The index
     * holds 2000, a forward seek is put on 1673 (so what is appended is provisional), the decoder plays on to 4173, and a
     * read from 0 goes over the provisional samples as far as 3200 (the provisional mark moves up to there, the root stays
     * at 1673). The next resume's crossing confirmation extrapolates the root's line, which is too flat here, lands past
     * the end of the index on a run that is nowhere in it, and takes the root for a copy: a false reject in a file that has none.
     */
    private fun falseReject(): Triple<Cursor, SampleIndex, Long> {
        val n = 12_000
        val tR = secondsOf(1_700)
        val map = { us: Long -> if (us <= tR) us * n / secondsOf(n) else (1_700 + (us - tR) * n / secondsOf(n) * 2.5).toLong() }
        val c = Cursor(n, map)
        val index = SampleIndex()
        c.feed(index, 2_000)
        assertRightPlace("first", index.resume(c.probe, c, 1_705L * au, rate, 2_000L * au), c)
        c.playOn(index, 2_500)
        assertEquals(4_173, index.size)
        c.seekTo(0)
        index.atStart()
        c.feed(index, 3_200)
        assertEquals(1_673, field(index, "rootP"))
        assertEquals(3_200, field(index, "provFrom"))
        val got = index.resume(c.probe, c, 3_300L * au, rate)
        return Triple(c, index, got)
    }

    // The reject drops what was appended (the index is 3200 again) and remembers a copy. The stretch of the copy is
    // taken from the end of what was dropped, not from the root: the root is 1500 samples below, matched all the way.
    @Test fun aFalseRejectBarsTheReachOfACopyAndNotTheWholeStretchFromTheRoot() {
        val (c, index, got) = falseReject()
        assertEquals("the reject dropped what was appended", 3_200, index.size)
        assertEquals(-1L, got)
        for (t in listOf(1_500, 2_200, 2_600)) {
            val g = index.resume(c.probe, c, t.toLong() * au, rate)
            assertRightPlace("target $t", g, c)
        }
    }

    // Item 4. The reject learned that the samples came from a copy: the extractor is astray (the transport redoes the seek from
    // 0 on its forward path), and what it reads on is not appended again from the same root.
    @Test fun aRejectedRootSetsAstrayAndAppendsNothingMore() {
        val (c, index, got) = falseReject()
        assertEquals(-1L, got)
        assertTrue("astray after the reject", index.astray)
        index.fed(c.hash(), c.timeUs())
        assertEquals("nothing is appended from a rejected root", 3_200, index.size)
        assertEquals("not provisional again", Int.MAX_VALUE, field(index, "provFrom"))
    }
}
