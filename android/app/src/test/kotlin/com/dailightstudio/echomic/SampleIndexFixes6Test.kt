package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Random

/** Fixes 6 prototype: the repros of fixes 5 item 1, with the extractor that read to the end left there as the witness. */
class SampleIndexFixes6Test {
    private val rate = 44100
    private val au = 1152

    private fun music(i: Int) = i * -1640531527
    private fun secondsOf(samples: Int) = samples.toLong() * au * 1_000_000L / rate

    private inner class Cursor(val count: Int, val map: (Long) -> Long, val bytes: (Int) -> Int) : SampleCursor {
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
        override fun timeUs(): Long = if (at >= count) -1L else basisUs + (at - basisAt) * au * 1_000_000L / rate
        override fun hash(): Int = bytes(at)
        override fun advance() { at++ }
    }

    /** The extractors of a decoder, as Checkpoints keeps them: the one that read in order to the end of the index stays there. */
    private inner class Deck(val count: Int, val map: (Long) -> Long, val bytes: (Int) -> Int = { music(it) }) {
        var main = Cursor(count, map, bytes)
        var probe = Cursor(count, map, bytes)
        var opened = 2
        val index = SampleIndex()
        val at get() = main.at

        fun feed(to: Int) {
            while (main.at < to) {
                index.fed(main.hash(), main.timeUs())
                main.at++
            }
        }

        fun playOn(k: Int) {
            repeat(k) {
                if (main.timeUs() >= 0 && !index.astray) {
                    index.fed(main.hash(), main.timeUs())
                    main.advance()
                }
            }
        }

        fun resume(frame: Long, from: Long = -1): Long {
            val stays = index.witness == null && index.readToEnd
            val got = index.resume(probe, if (stays) probe else main, frame, rate, from)
            if (stays && got >= 0) {
                index.witness = main
                main = probe
                probe = Cursor(count, map, bytes)
                opened++
            }
            return got
        }
    }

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

    private fun assertRightPlace(what: String, got: Long, d: Deck) {
        assertTrue("$what: NOT_KNOWN", got >= 0)
        assertEquals("$what: the extractor is not where the frame says", d.at, placeOf(got))
    }

    private fun field(ix: SampleIndex, name: String) = SampleIndex::class.java.getDeclaredField(name).also { it.isAccessible = true }.get(ix)

    @Test fun whatIsAppendedAfterAResumeFarBelowTheEndOfTheIndexIsAPlaceOnAWobblingMap() {
        val count = 23_000
        val wobble = { us: Long -> (us / 30_000.0 + 500 * Math.sin(us / 6e7)).toLong() }
        val d = Deck(count, wobble)
        d.feed(8_000)
        assertRightPlace("first", d.resume(1_000L * au), d)
        d.playOn(9_000 - d.at)
        assertEquals(9_000, d.index.size)
        assertEquals("nothing provisional", Int.MAX_VALUE, field(d.index, "provFrom"))
        for (t in listOf(8_900, 1_300, 4_500, 7_300, 7_800)) {
            assertRightPlace("target $t", d.resume(t.toLong() * au), d)
        }
    }

    @Test fun aResumeInTheReadPartThenPlayingOnPastItIsFoundOnTableOfContentsMaps() {
        var cases = 0
        var nk = 0
        var wrong = 0
        for (seed in 1..2000) {
            val rnd = Random(seed.toLong())
            val n = 8000 + rnd.nextInt(10000)
            val claimed = secondsOf(n) * (90 + rnd.nextInt(21)) / 100
            val map = if (rnd.nextBoolean()) toc(claimed, n, rnd) else { us: Long -> us * n / claimed }
            val d = Deck(n, map)
            val read = n / 3 + rnd.nextInt(n / 3)
            d.feed(read)
            val r0 = 600 + rnd.nextInt(read - 1200)
            if (d.resume(r0.toLong() * au) < 0) continue
            d.playOn((read - d.at) + 1000 + rnd.nextInt(2000))
            if (d.index.size < read + 1000) continue
            val target = read + 600 + rnd.nextInt(d.index.size - read - 600)
            cases++
            val got = d.resume(target.toLong() * au)
            if (got < 0) nk++ else if (placeOf(got) != d.at) wrong++
        }
        println("sweep: $cases cases, $nk NOT_KNOWN, $wrong wrong")
        assertTrue("only $cases cases", cases >= 1900)
        assertEquals("wrong place", 0, wrong)
        assertTrue("$nk of $cases NOT_KNOWN", nk <= cases / 100)
    }

    @Test fun backFiveSecondsAfterThreeMinutesOfPlayingOnIsFound() {
        var nk = 0
        var wrong = 0
        var tot = 0
        for (seed in 1..500) {
            val rnd = Random(seed.toLong())
            val n = 12_000
            val d = Deck(n, toc(secondsOf(n), n, rnd))
            d.feed(4_000)
            if (d.resume((4_000 - 2_300).toLong() * au, 4_000L * au) < 0) continue
            d.playOn(4_000 + 6_900 - d.at)
            val at = d.at
            tot++
            val got = d.resume((at - 190).toLong() * au, at.toLong() * au)
            if (got < 0) nk++ else if (placeOf(got) != d.at) wrong++
        }
        println("stepBack: $nk of $tot NOT_KNOWN, $wrong wrong")
        assertTrue("only $tot cases", tot >= 450)
        assertEquals("wrong place", 0, wrong)
        assertTrue("$nk of $tot NOT_KNOWN", nk <= tot / 100)
    }

    // A long copy (2500 samples: the stretch 3000..5500 is in the file again at 9000) and a map that lands a seek past
    // sample 3000 on the copy. The index holds 5000, so the copy runs on 500 samples past its end as the original does.
    // The extractor matched the index to its end, and the first 500 samples it appends are the file's too; the next one
    // is not, and the witness says so.
    @Test fun aCopyThatRunsOnPastTheEndOfTheIndexIsFoundOutAtItsFirstOtherSample() {
        val n = 16_000
        val bytes = { i: Int -> if (i in 9_000 until 11_500) music(i - 6_000) else music(i) }
        val t3 = secondsOf(3_000)
        val map = { us: Long -> if (us < t3) us * n / secondsOf(n) else us * n / secondsOf(n) + 6_000 }
        val d = Deck(n, map, bytes)
        d.feed(5_000)
        val got = d.resume(3_600L * au)
        assertTrue("found", got >= 0)
        val p = placeOf(got)
        assertEquals("on the copy of the place", p + 6_000, d.at)
        d.playOn(5_000 - p + 500)
        assertTrue("not astray while the copy is what the original is", !d.index.astray)
        assertEquals(5_500, d.index.size)
        d.playOn(1)
        assertTrue("astray at the first sample that is not the file's", d.index.astray)
        assertEquals("the sample was not appended", 5_500, d.index.size)
        val hashes = field(d.index, "hashes") as IntArray
        for (i in 0 until d.index.size) assertEquals("index sample $i", music(i), hashes[i])
    }

    // A read from the start that finds the file is not what the index holds cuts the index back there: a witness that
    // stood at the old end is no longer on the sample after the last, and goes.
    @Test fun aReadFromTheStartThatCutsTheIndexDropsTheWitness() {
        val n = 4_000
        val d = Deck(n, { us -> us * n / secondsOf(n) })
        d.feed(2_000)
        assertRightPlace("resume", d.resume(1_000L * au), d)
        assertTrue("a witness was left", d.index.witness != null)
        d.index.atStart()
        for (i in 0 until 1_200) d.index.fed(if (i == 1_100) 7 else music(i), secondsOf(i))
        assertEquals("cut at the other sample, and read on", 1_200, d.index.size)
        assertEquals("the witness is dropped", null, d.index.witness)
    }
}
