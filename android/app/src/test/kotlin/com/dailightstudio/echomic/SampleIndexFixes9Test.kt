package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

/** Fixes 9: a probe that reads nothing without throwing, a widened bar on a timeline that restarts, a failed extractor. */
class SampleIndexFixes9Test {
    private val rate = 44100
    private val au = 1152
    private val n = 16_000

    private fun music(i: Int) = i * -1640531527
    private fun secondsOf(samples: Int) = samples.toLong() * au * 1_000_000L / rate

    private fun bytesOf(v: Int) = ByteBuffer.allocate(4).putInt(0, v)
    private fun hashOf(v: Int) = SampleIndex.hashOf(bytesOf(v), 4)

    private inner class Cursor(val file: IntArray, val map: (Long) -> Long) : SampleCursor {
        var at = 0
        var dead = false     // says it is at the end, for good
        var deadSeeks = 0    // as many seeks from now on leave it saying so
        var throwing = false
        var released = 0
        var emptySeeks = 0   // seeks that landed past the end of the file
        private var atEnd = false
        private var basisUs = 0L
        private var basisAt = 0

        override fun seekTo(us: Long) {
            check(!throwing) { "seek" }
            atEnd = deadSeeks > 0
            if (atEnd) deadSeeks--
            at = map(us).coerceIn(0L, file.size.toLong()).toInt()
            if (at == file.size) emptySeeks++
            basisUs = us
            basisAt = at
        }
        private val none get() = dead || atEnd || at >= file.size
        override fun timeUs(): Long = if (none) -1L else basisUs + (at - basisAt) * au * 1_000_000L / rate
        override fun hash() = if (none) SampleIndex.hashOf(ByteBuffer.allocate(0), 0) else hashOf(file[at])
        override fun advance() {
            if (!dead && !atEnd) at++
        }
        override fun release() {
            released++
        }
    }

    private fun field(o: Any, name: String): Any? = o.javaClass.getDeclaredField(name).also { it.isAccessible = true }.get(o)
    private fun set(o: Any, name: String, v: Any) = o.javaClass.getDeclaredField(name).also { it.isAccessible = true }.set(o, v)
    private fun call(o: Any, name: String, vararg args: Any): Any? =
        o.javaClass.declaredMethods.first { it.name == name }.also { it.isAccessible = true }.invoke(o, *args)

    /** What a [PcmDecoder] does with its [Checkpoints], on a file whose samples are the numbers in [file]. */
    private inner class Decoder(val file: IntArray = IntArray(n) { music(it) }, map: (Long) -> Long = { us -> us * n / secondsOf(n) }) {
        val opens = arrayListOf(Cursor(file, map))  // the decoder's own, then every probe opened
        val cp = Checkpoints(opens[0]) { Cursor(file, map).also { opens += it } }
        val main get() = cp.main as Cursor
        val index get() = field(cp, "index") as SampleIndex
        val probe get() = field(cp, "probe") as Cursor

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

        /** The NOT_KNOWN of 40 resumes all over the file, each followed by a read from the start to [to]. */
        fun notKnownOf40(to: Int): Int {
            val rnd = java.util.Random(5)
            var k = 0
            repeat(40) {
                if (resume(1_200 + rnd.nextInt(to - 2_000)) < 0) k++
                fromStartTo(to)
            }
            return k
        }
    }

    /** A decoder on a file read to its end, with a witness and a probe. */
    private fun warm() = Decoder().also { d ->
        d.fromStartTo(n)
        d.resume(1_500)
        d.fromStartTo(n)
        d.resume(2_000)
        d.fromStartTo(n)
    }

    @Test fun aProbeThatGoesSilentForGoodIsReplaced() {
        val d = warm()
        val probe = d.probe
        probe.dead = true
        val notKnown = d.notKnownOf40(n)
        assertTrue("$notKnown of 40 NOT_KNOWN", notKnown <= 1)
        assertEquals("released once", 1, probe.released)
        assertEquals("one opened for it", 4, d.opens.size)
    }

    @Test fun oneBadSeekLeavesNoAnchorBehind() {
        for (bad in listOf(1, 3)) {
            val d = warm()
            d.probe.deadSeeks = bad
            val notKnown = d.notKnownOf40(n)
            assertTrue("$bad bad seeks: $notKnown of 40 NOT_KNOWN", notKnown <= 1)
        }
    }

    // The witness says nothing more while the checked read runs on, which is not seen; then it is the probe.
    @Test fun aSilentWitnessThatBecomesTheProbeIsReplaced() {
        val d = Decoder()
        d.fromStartTo(8_000)
        assertTrue("found", d.resume(1_500) >= 0)
        val witness = d.index.witness as Cursor
        d.fromStartTo(8_000)
        witness.dead = true
        d.fromStartTo(9_000)
        var notKnown = 0
        for (i in 1..20) {
            if (d.resume(1_500 + 300 * i) < 0) notKnown++
            d.fromStartTo(9_000)
        }
        assertTrue("$notKnown of 20 NOT_KNOWN", notKnown <= 1)
        assertEquals("released once", 1, witness.released)
    }

    // The container says half of the true length per sample: a probe for the later targets lands past the end of the
    // file. It reads nothing and is as good as before.
    @Test fun aSeekPastTheEndOpensNoExtractorAgain() {
        val d = Decoder { us -> 2 * us * n / secondsOf(n) }
        d.fromStartTo(n)
        for (t in 15_500 downTo 1_500 step 500) {
            d.resume(t)
            d.fromStartTo(n)
        }
        assertTrue("some seek landed past the end", d.opens.sumOf { it.emptySeeks } > 0)
        assertTrue("${d.opens.size} opened", d.opens.size <= 3)
        assertEquals(0, d.opens.sumOf { it.released })
    }

    // Every seek past the middle lands past the end: a resume there finds nothing, and the probe is not the worse.
    @Test fun aResumeThatFindsNoPlacePastTheEndKeepsItsProbe() {
        val half = secondsOf(n / 2)
        val d = Decoder { us -> if (us > half) n.toLong() else us * n / secondsOf(n) }
        d.fromStartTo(n)
        d.resume(1_500)
        d.fromStartTo(n)
        d.resume(2_000)
        d.fromStartTo(n)
        val probe = d.probe
        repeat(3) {
            assertEquals(SampleIndex.NOT_KNOWN, d.resume(12_000))
            d.fromStartTo(n)
        }
        assertTrue("landed past the end", probe.emptySeeks > 0)
        assertTrue("found below", d.resume(3_000) >= 0)
        assertEquals("not released", 0, probe.released)
        assertEquals("none opened", 3, d.opens.size)
    }

    // The times start again at 0 at sample 2800: a widened bar does not go back over that.
    @Test fun aWidenedBarStopsWhereTheTimesStartAgain() {
        val ix = SampleIndex()
        for (i in 0 until 5_000) ix.fed(hashOf(music(i)), secondsOf(if (i < 2_800) i else i - 2_800))
        call(ix, "refresh")
        call(ix, "copied", 3_000, 3_000, 3_600)
        call(ix, "copied", 3_000, 3_000, 3_600)
        val lo = (field(ix, "xLo") as IntArray)[0]
        assertEquals("barred from where the times start again", 2_800, lo)
    }

    // 3000..12000 (235 s) is in the file again at 14000, unread, and a seek past sample 3000 lands on the copy. Seeks
    // that step back 10 s from the end of the part that is below the copy, each played on: the bar reaches further
    // each time, and only the first few go astray (20 of 23 with a reach that does not grow).
    @Test fun aBarThatIsWidenedAgainReachesFurther() {
        val off = 11_000
        val file = IntArray(25_000) { music(if (it in 3_000 + off until 12_000 + off) it - off else it) }
        val d = Decoder(file) { us ->
            val x = us * file.size / secondsOf(file.size)
            if (x < 3_000) x else x + off
        }
        d.fromStartTo(12_500)
        var seeks = 0
        var astrays = 0
        for (t in 11_900 downTo 3_051 step 400) {
            seeks++
            if (d.resume(t) >= 0) {
                var k = 0
                while (k++ < 20_000 && d.main.timeUs() >= 0 && !d.cp.astray) d.feed()
                if (d.cp.astray) astrays++
            }
            d.fromStartTo(12_500)
        }
        assertTrue("$astrays of $seeks astray", astrays <= 8)
    }

    // Two bars, the second widened twice, then the first: the second's reach is still the third one, 24 s.
    @Test fun aBarThatMovesInTheListKeepsItsReach() {
        val ix = SampleIndex()
        for (i in 0 until 9_000) ix.fed(hashOf(music(i)), secondsOf(i))
        call(ix, "refresh")
        fun low() = call(ix, "copied", 5_000, 5_000, 6_000)
        fun other() = call(ix, "copied", 300, 300, 600)
        low()
        other()
        low()
        other()
        low()
        val lo = (field(ix, "xLo") as IntArray)[(field(ix, "xN") as Int) - 1]
        assertEquals("24 s below the landing", 5_000 - 918, lo)
    }

    // The extractor that was the probe is put on the place with no probe read and fails there: it is not used again.
    @Test fun anExtractorThatFailsOnItsWayToThePlaceIsReleased() {
        val d = Decoder()
        d.fromStartTo(8_000)
        assertTrue("found", d.resume(1_500) >= 0)
        d.fromStartTo(8_000)
        assertTrue("found again", d.resume(1_500) >= 0)
        d.fromStartTo(8_000)
        val probe = d.probe
        probe.throwing = true
        assertEquals(SampleIndex.LOST, d.resume(1_500))
        probe.throwing = false
        d.fromStartTo(8_000)
        assertTrue("found with another", d.resume(1_500) >= 0)
        assertEquals("released once", 1, probe.released)
    }

    // A probe stopped by the budget of calls did not fail. No resume gets that far (each loop stops before), so the
    // two cases are asked for directly.
    @Test fun aProbeStoppedByTheBudgetIsNotFailed() {
        val meter = Class.forName("com.dailightstudio.echomic.SampleIndex\$Meter")
            .getDeclaredConstructor().also { it.isAccessible = true }.newInstance()
        val probe = Cursor(IntArray(1)) { it }
        val ix = SampleIndex()
        set(meter, "calls", SampleIndex.CURSOR_BUDGET + 1)
        call(ix, "probeThrew", probe, meter)
        assertEquals("out of budget", null, ix.failed)
        set(meter, "calls", SampleIndex.CURSOR_BUDGET)
        call(ix, "probeThrew", probe, meter)
        assertTrue("it threw", ix.failed === probe)
    }
}
