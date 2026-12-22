package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

/** Fixes 8: how far a widened bar reaches, which bar goes and when, and an extractor that failed. */
class SampleIndexFixes8Test {
    private val rate = 44100
    private val au = 1152

    private fun music(i: Int) = i * -1640531527
    private fun secondsOf(samples: Int) = samples.toLong() * au * 1_000_000L / rate

    private fun bytesOf(v: Int) = ByteBuffer.allocate(4).putInt(0, v)
    private fun hashOf(v: Int) = SampleIndex.hashOf(bytesOf(v), 4)

    private inner class Cursor(val file: IntArray, val map: (Long) -> Long) : SampleCursor {
        var at = 0
        var broken = false  // throws, for good
        var dead = false    // what MediaExtractor most likely does at a read error: says it is at the end
        var released = 0
        private var basisUs = 0L
        private var basisAt = 0

        override fun seekTo(us: Long) {
            check(!broken) { "seek" }
            at = map(us).coerceIn(0L, file.size.toLong()).toInt()
            basisUs = us
            basisAt = at
        }
        override fun timeUs(): Long = if (dead || at >= file.size) -1L else basisUs + (at - basisAt) * au * 1_000_000L / rate
        override fun hash(): Int {
            check(!broken) { "hash" }
            return if (dead || at >= file.size) SampleIndex.hashOf(ByteBuffer.allocate(0), 0) else hashOf(file[at])
        }
        override fun advance() {
            check(!broken) { "advance" }
            if (!dead) at++
        }
        override fun release() {
            released++
        }
    }

    private fun field(o: Any, name: String): Any? = o.javaClass.getDeclaredField(name).also { it.isAccessible = true }.get(o)
    private fun set(o: Any, name: String, v: Any) = o.javaClass.getDeclaredField(name).also { it.isAccessible = true }.set(o, v)
    private fun call(o: Any, name: String, vararg args: Any) {
        o.javaClass.declaredMethods.first { it.name == name }.also { it.isAccessible = true }.invoke(o, *args)
    }

    /** What a [PcmDecoder] does with its [Checkpoints], on a file whose samples are the numbers in [file]. */
    private inner class Decoder(val file: IntArray, map: (Long) -> Long) {
        val opens = arrayListOf(Cursor(file, map))  // the decoder's own, then every probe opened
        val cp = Checkpoints(opens[0]) { Cursor(file, map).also { opens += it } }
        val main get() = cp.main as Cursor
        val index get() = field(cp, "index") as SampleIndex
        val open get() = opens.count { it.released == 0 }

        init {
            cp.keep()
        }

        fun feed() {
            cp.fed(bytesOf(file[main.at]), 4, main.timeUs())
            main.at++
        }

        fun fromStartTo(to: Int) {
            main.seekTo(0)
            cp.seeked(0)
            while (main.at < to) feed()
        }

        fun resume(sample: Int) = cp.resume(sample.toLong() * au, rate, -1)
    }

    // 3000..5500 is in the file again at 9000, unread, and a seek past sample 3000 lands on the copy. Four resumes of
    // one target in the copy, then seeks into the part below it, which is in the file once: all of them find a place.
    @Test fun aWidenedBarTakesNoPlaceFromWhatIsBelowTheCopy() {
        for (first in listOf(4_250, 3_900, 3_600, 3_300)) {
            val n = 16_000
            val file = IntArray(n) { music(if (it in 9_000 until 11_500) it - 6_000 else it) }
            val t3 = secondsOf(3_000)
            val d = Decoder(file) { us -> if (us < t3) us * n / secondsOf(n) else us * n / secondsOf(n) + 6_000 }
            d.fromStartTo(6_000)
            var astrays = 0
            repeat(4) {
                if (d.resume(first) >= 0) {
                    var k = 0
                    while (k++ < 4_000 && d.main.timeUs() >= 0 && !d.cp.astray) d.feed()
                    if (d.cp.astray) astrays++
                    d.fromStartTo(6_000)
                }
            }
            var notKnown = 0
            for (t in 700..2_990 step 10) {
                if (d.resume(t) < 0) notKnown++
                d.fromStartTo(6_000)
            }
            println("target $first: $astrays astrays, $notKnown of 230 NOT_KNOWN")
            assertTrue("target $first: $astrays astrays", astrays <= 2)
            assertEquals("target $first: good targets NOT_KNOWN", 0, notKnown)
        }
    }

    // The witness says it is at its end where the decoder's extractor still has a sample: nothing says that was a copy.
    @Test fun aWitnessAtItsEndBarsNothing() {
        val n = 16_000
        val d = Decoder(IntArray(n) { music(it) }) { us -> us * n / secondsOf(n) }
        d.fromStartTo(8_000)
        assertTrue("found", d.resume(1_500) >= 0)
        val witness = d.index.witness as Cursor
        witness.dead = true
        while (!d.cp.astray && d.main.at < 9_000) d.feed()
        assertTrue("astray", d.cp.astray)
        assertEquals("the witness is dropped", null, d.index.witness)
        assertEquals("nothing is remembered as a copy", 0, field(d.index, "xN"))
        d.fromStartTo(9_000)
        for (t in 1_600..7_900 step 50) {
            assertTrue("target $t", d.resume(t) >= 0)
            d.fromStartTo(9_000)
        }
        assertEquals("the failed one is released", 1, witness.released)
    }

    @Test fun aWitnessThatFailedIsReleasedAndANewProbeOpened() {
        val n = 16_000
        val d = Decoder(IntArray(n) { music(it) }) { us -> us * n / secondsOf(n) }
        d.fromStartTo(8_000)
        assertTrue("found", d.resume(1_500) >= 0)
        val witness = d.index.witness as Cursor
        witness.broken = true
        while (!d.cp.astray && d.main.at < 9_000) d.feed()
        assertTrue("astray", d.cp.astray)
        d.fromStartTo(9_000)
        for (i in 1..5) {
            assertTrue("resume $i after the failure", d.resume(2_000 + 300 * i) >= 0)
            assertTrue("${d.open} extractors open", d.open <= 3)
            d.fromStartTo(9_000)
        }
        assertEquals("released once", 1, witness.released)
    }

    @Test fun aProbeThatThrowsIsReleasedAndANewOneOpened() {
        val n = 16_000
        val d = Decoder(IntArray(n) { music(it) }) { us -> us * n / secondsOf(n) }
        d.fromStartTo(8_000)
        assertTrue("found", d.resume(1_500) >= 0)
        d.fromStartTo(9_000)
        assertTrue("found, with a third extractor", d.resume(2_000) >= 0)
        d.fromStartTo(9_000)
        val probe = field(d.cp, "probe") as Cursor
        probe.broken = true
        assertEquals(SampleIndex.NOT_KNOWN, d.resume(5_000))
        for (i in 1..3) {
            assertTrue("resume $i after the failure", d.resume(2_000 + 300 * i) >= 0)
            assertTrue("${d.open} extractors open", d.open <= 3)
            d.fromStartTo(9_000)
        }
        assertEquals("released once", 1, probe.released)
    }

    private fun indexOf(file: IntArray, to: Int) = SampleIndex().also { ix ->
        for (i in 0 until to) ix.fed(hashOf(file[i]), secondsOf(i))
    }

    private fun readOn(ix: SampleIndex, file: IntArray, to: Int) {
        for (i in ix.size until to) ix.fed(hashOf(file[i]), secondsOf(i))
        call(ix, "refresh")
    }

    // The stretch 1300..1600 matched is at 5000 too, and what is read of it in two goes is read all the same.
    @Test fun aCopyReadInTwoGoesIsForgotten() {
        val file = IntArray(9_000) { music(if (it in 5_000 until 5_300) it - 3_700 else it) }
        val ix = indexOf(file, 3_000)
        call(ix, "refresh")
        call(ix, "copied", 1_300, 1_300, 1_600)
        readOn(ix, file, 5_150)
        assertEquals("half of the copy read", 1, field(ix, "xN"))
        readOn(ix, file, 5_300)
        assertEquals("all of it read", 0, field(ix, "xN"))
    }

    // What the entry matched is from the lowest landing on: the last 200 samples of it read again are not the stretch.
    @Test fun aWidenedBarKeepsTheLongestStretchThatWasMatched() {
        val file = IntArray(9_000) { music(if (it in 4_000 until 4_200) it - 2_600 else it) }
        val ix = indexOf(file, 3_000)
        call(ix, "refresh")
        call(ix, "copied", 1_300, 1_300, 1_600)
        call(ix, "copied", 1_400, 1_400, 1_600)
        readOn(ix, file, 5_000)
        assertEquals("still remembered", 1, field(ix, "xN"))
    }

    // The provisional samples go and the copy is remembered from the root: 8 samples before them read again (a silence,
    // a loop) are not the stretch that was matched.
    @Test fun whatWasMatchedFromTheRootIsNotForgottenForItsLastRun() {
        val file = IntArray(9_000) { music(if (it in 4_000 until 4_000 + SampleIndex.RUN) it - 2_400 - SampleIndex.RUN else it) }
        val ix = indexOf(file, 3_000)
        call(ix, "refresh")
        set(ix, "provFrom", 1_600)
        set(ix, "rootP", 1_300)
        call(ix, "rejectRoot")
        assertEquals(1, field(ix, "xN"))
        ix.atStart()
        for (i in 0 until 5_000) ix.fed(hashOf(file[i]), secondsOf(i))
        call(ix, "refresh")
        assertEquals("still remembered", 1, field(ix, "xN"))
    }

    // 16 bars are kept. The first is widened, which makes it the newest: the next new one evicts the second.
    @Test fun aWidenedBarIsNotTheFirstToGo() {
        val ix = indexOf(IntArray(3_000) { music(it) }, 3_000)
        for (i in 0 until 16) call(ix, "copied", 100 * i + 700, 100 * i + 700, 100 * i + 750)
        call(ix, "copied", 690, 690, 750)
        call(ix, "copied", 2_500, 2_500, 2_600)
        val ends = (field(ix, "xEnd") as IntArray).take(field(ix, "xN") as Int)
        assertEquals(16, ends.size)
        assertTrue("the widened one is kept: $ends", 750 in ends)
        assertTrue("the oldest one not widened went: $ends", 850 !in ends)
    }
}
