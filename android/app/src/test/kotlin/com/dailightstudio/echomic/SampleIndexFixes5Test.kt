package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Ignore
import org.junit.Test
import java.util.Random

/**
 * Waveform search fixes 5 (.agent_handoff/waveform_search_fixes_5.md): what a resume does with the samples the
 * decoder appended after it, on seek maps that are not linear. The reviewer's repros of fixes 4 (Rev4, Rev4b).
 *
 * The tests of item 1 are ignored: the change that makes them pass (what is appended is the file's once the extractor has
 * matched COPY_REACH samples of the index) makes two shapes with a long copy unsound, see "Fixes 5 results" in the handoff
 * and [SampleIndexPropertyTest.searchWithCopiesLongerThanTheCopyReach]. They fail at 66a850a and pass with that change.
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

    /** A table of contents of 100 knots that never goes back, the sample drawn per knot from [rnd]. */
    private fun toc(claimedUs: Long, n: Int, rnd: Random): (Long) -> Long {
        val knots = 100
        val w = DoubleArray(knots - 1) { 0.6 + rnd.nextDouble() * 0.8 }
        val sum = w.sum()
        val ts = LongArray(knots) { it * claimedUs / (knots - 1) }
        val ss = LongArray(knots)
        var acc = 0.0
        for (k in 1 until knots) {
            acc += w[k - 1]
            ss[k] = (acc / sum * n).toLong()
        }
        return { us ->
            var k = 1
            while (k < knots - 1 && us >= ts[k]) k++
            ss[k - 1] + (us - ts[k - 1]) * (ss[k] - ss[k - 1]) / (ts[k] - ts[k - 1])
        }
    }

    private fun placeOf(got: Long) = if (got >= 0) ((got - SampleIndex.warmFrames(rate)) / au).toInt() else -1

    private fun assertRightPlace(what: String, got: Long, c: Cursor) {
        assertTrue("$what: NOT_KNOWN", got >= 0)
        assertEquals("$what: the extractor is not where the frame says", c.at, placeOf(got))
    }

    private fun field(ix: SampleIndex, name: String) = SampleIndex::class.java.getDeclaredField(name).also { it.isAccessible = true }.get(ix)

    // Item 1 (Rev4, "wobble, much appended"). A resume 7000 samples below the end of the index, and the decoder plays on 1000
    // samples. The map wobbles about its line, so the crossing confirmation, which aims along the root's line of seek times,
    // misses by hundreds of samples and runs out of budget: every seek after it was NOT_KNOWN (the decoder redid it from 0).
    // The checkpoint is far from the end of the index: the extractor matched 7000 samples of it, and what it appends is the file's.
    @Ignore("item 1 held back: unsound with copies longer than COPY_REACH")
    @Test fun whatIsAppendedAfterAResumeFarBelowTheEndOfTheIndexIsAPlaceOnAWobblingMap() {
        val count = 23_000
        val wobble = { us: Long -> (us / 30_000.0 + 500 * Math.sin(us / 6e7)).toLong() }
        val c = Cursor(count, wobble)
        val index = SampleIndex()
        c.feed(index, 8_000)
        assertRightPlace("first", index.resume(c.probe, c, 1_000L * au, rate), c)
        c.playOn(index, 9_000 - c.at)
        assertEquals(9_000, index.size)
        for (t in listOf(8_900, 1_300, 4_500, 7_300, 7_800)) {
            assertRightPlace("target $t", index.resume(c.probe, c, t.toLong() * au, rate), c)
        }
    }

    private class Sweep(val cases: Int, val notKnown: Int, val wrong: Int)

    // Item 1 (Rev4b.sweep). 2000 seeded files of 8000 to 18000 samples, a container 90 to 110 % of the file, a linear map or a
    // table of contents. Read a third to two thirds, a resume somewhere in it, the decoder plays on to the end of the read part
    // and 1000 to 3000 past it, and a resume at a place that was played on.
    private fun sweep(seeds: Int): Sweep {
        var cases = 0
        var nk = 0
        var wrong = 0
        for (seed in 1..seeds) {
            val rnd = Random(seed.toLong())
            val n = 8000 + rnd.nextInt(10000)
            val claimed = secondsOf(n) * (90 + rnd.nextInt(21)) / 100
            val map = if (rnd.nextBoolean()) toc(claimed, n, rnd) else { us: Long -> us * n / claimed }
            val c = Cursor(n, map)
            val index = SampleIndex()
            val read = n / 3 + rnd.nextInt(n / 3)
            c.feed(index, read)
            val r0 = 600 + rnd.nextInt(read - 1200)
            if (index.resume(c.probe, c, r0.toLong() * au, rate) < 0) continue
            c.playOn(index, (read - c.at) + 1000 + rnd.nextInt(2000))
            if (index.size < read + 1000) continue
            val target = read + 600 + rnd.nextInt(index.size - read - 600)
            cases++
            val got = index.resume(c.probe, c, target.toLong() * au, rate)
            if (got < 0) nk++ else if (placeOf(got) != c.at) wrong++
        }
        return Sweep(cases, nk, wrong)
    }

    @Ignore("item 1 held back: unsound with copies longer than COPY_REACH")
    @Test fun aResumeInTheReadPartThenPlayingOnPastItIsFoundOnTableOfContentsMaps() {
        val r = sweep(2000)
        println("sweep: ${r.cases} cases, ${r.notKnown} NOT_KNOWN, ${r.wrong} wrong")
        assertTrue("only ${r.cases} cases", r.cases >= 1900)
        assertEquals("wrong place", 0, r.wrong)
        assertTrue("${r.notKnown} of ${r.cases} NOT_KNOWN", r.notKnown <= r.cases / 100)
    }

    // Item 1 (Rev4b.stepBack). A rewind of 60 s, three minutes of listening, and the "back 5 s" button, on a table of contents.
    @Ignore("item 1 held back: unsound with copies longer than COPY_REACH")
    @Test fun backFiveSecondsAfterThreeMinutesOfPlayingOnIsFound() {
        var nk = 0
        var wrong = 0
        var tot = 0
        for (seed in 1..500) {
            val rnd = Random(seed.toLong())
            val n = 12_000
            val c = Cursor(n, toc(secondsOf(n), n, rnd))
            val index = SampleIndex()
            c.feed(index, 4_000)
            if (index.resume(c.probe, c, (4_000 - 2_300).toLong() * au, rate, 4_000L * au) < 0) continue
            c.playOn(index, 4_000 + 6_900 - c.at)
            val at = c.at
            tot++
            val got = index.resume(c.probe, c, (at - 190).toLong() * au, rate, at.toLong() * au)
            if (got < 0) nk++ else if (placeOf(got) != c.at) wrong++
        }
        println("stepBack: $nk of $tot NOT_KNOWN, $wrong wrong")
        assertTrue("only $tot cases", tot >= 450)
        assertEquals("wrong place", 0, wrong)
        assertTrue("$nk of $tot NOT_KNOWN", nk <= tot / 100)
    }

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
