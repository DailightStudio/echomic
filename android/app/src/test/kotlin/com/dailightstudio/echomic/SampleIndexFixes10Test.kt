package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

/**
 * Fixes 10: a bar over timestamps that jitter, what a bad read leaves behind (also where the extractor then throws),
 * a probe that stops short, and what seeks past the end of the file cost from one resume to the next.
 */
class SampleIndexFixes10Test {
    private val rate = 44100
    private val au = 1152
    private val n = 16_000

    private fun music(i: Int) = i * -1640531527
    private fun secondsOf(samples: Int) = samples.toLong() * au * 1_000_000L / rate
    private fun sampleAt(us: Long) = (us * rate / (au * 1_000_000L)).toInt()
    private fun bytesOf(v: Int) = ByteBuffer.allocate(4).putInt(0, v)

    private inner class Cursor(val file: IntArray, val times: LongArray, val map: (Long) -> Int) : SampleCursor {
        var at = 0
        var seeks = 0
        var badSeeks = IntRange.EMPTY  // the seeks of these numbers read nothing
        var throwAt = -1      // the seek of this number throws
        var maxRead = Int.MAX_VALUE  // samples read after a seek before it says it is at the end
        var released = 0
        private var bad = false
        private var read = 0
        private var shiftUs = 0L

        override fun seekTo(us: Long) {
            seeks++
            bad = seeks in badSeeks
            check(seeks != throwAt) { "seek" }
            read = 0
            at = map(us).coerceIn(0, file.size)
            shiftUs = if (us == 0L || at >= file.size) 0 else us - times[at]
        }
        private val none get() = bad || at >= file.size || read >= maxRead
        override fun timeUs(): Long = if (none) -1L else times[at] + shiftUs
        override fun hash() = if (none) SampleIndex.hashOf(ByteBuffer.allocate(0), 0) else SampleIndex.hashOf(bytesOf(file[at]), 4)
        override fun advance() {
            if (!none) {
                at++
                read++
            }
        }
        override fun release() {
            released++
        }
    }

    private fun field(o: Any, name: String): Any? = o.javaClass.getDeclaredField(name).also { it.isAccessible = true }.get(o)

    /** What a [PcmDecoder] does with its [Checkpoints], on a file whose samples are the numbers in [file]. */
    private inner class Decoder(
        val file: IntArray = IntArray(n) { music(it) },
        times: LongArray = LongArray(file.size) { secondsOf(it) },
        map: (Long) -> Int = { sampleAt(it) },
    ) {
        val opens = arrayListOf(Cursor(file, times, map))  // the decoder's own, then every probe opened
        val cp = Checkpoints(opens[0]) { Cursor(file, times, map).also { opens += it } }
        val main get() = cp.main as Cursor
        val probe get() = field(cp, "probe") as Cursor
        val seeks get() = opens.sumOf { it.seeks }

        init {
            cp.keep()
        }

        fun feed() {
            cp.fed(bytesOf(file[main.at]), 4, main.timeUs())
            main.at++
        }

        fun fromStartTo(to: Int = file.size) {
            main.seekTo(0)
            cp.seeked(0)
            while (main.at < to) feed()
        }

        fun resume(sample: Int) = cp.resume(sample.toLong() * au, rate, -1)

        /** A file read to [to], with a witness and a probe. */
        fun warm(to: Int = file.size) = apply {
            fromStartTo(to)
            resume(1_500)
            fromStartTo(to)
            resume(2_000)
            fromStartTo(to)
        }

        /** The NOT_KNOWN of resumes at [targets], each followed by a read from the start. */
        fun notKnown(targets: IntArray) = targets.count { t -> (resume(t) < 0).also { fromStartTo() } }

        fun notKnownOf40(): Int {
            val rnd = java.util.Random(5)
            return notKnown(IntArray(40) { 1_200 + rnd.nextInt(file.size - 2_000) })
        }
    }

    // 3000..12000 is in the file again at 14000, unread, and a seek past sample 3000 lands on the copy. Every tenth
    // timestamp is 1 us behind the one before it: no restart, so the widened bar reaches over it all the same.
    @Test fun aStepBackOfMicrosecondsDoesNotStopAWidenedBar() {
        val off = 11_000
        val file = IntArray(25_000) { music(if (it in 3_000 + off until 12_000 + off) it - off else it) }
        val times = LongArray(file.size) { if (it % 10 == 0 && it > 0) secondsOf(it - 1) - 1 else secondsOf(it) }
        val d = Decoder(file, times) { us -> sampleAt(us).let { if (it < 3_000) it else it + off } }
        d.fromStartTo(12_500)
        var astrays = 0
        repeat(20) {
            if (d.resume(11_000) >= 0) {
                var k = 0
                while (k++ < 20_000 && d.main.timeUs() >= 0 && !d.cp.astray) d.feed()
                if (d.cp.astray) astrays++
            }
            d.fromStartTo(12_500)
        }
        assertTrue("$astrays of 20 astray", astrays <= 2)
    }

    // A file with silences, all of it read, and one seek of the probe that reads nothing. A probe that said nothing in
    // a silence is later taken for "past what was read" by that empty read below it: it must not stay as an anchor.
    @Test fun oneBadSeekOnAFileWithSilencesLeavesNoAnchorBehind() {
        val r = java.util.Random(35)
        val file = IntArray(12_000) { music(it) }
        repeat(6) {
            val a = 500 + r.nextInt(file.size - 1_500)
            for (i in a until a + 100 + r.nextInt(700)) file[i] = 7
        }
        val targets = IntArray(20) { 1_200 + r.nextInt(file.size - 1_400) }
        val healthy = Decoder(file).warm().notKnown(targets)
        for (bad in 1..8) {
            val d = Decoder(file).warm()
            d.probe.badSeeks = d.probe.seeks + bad..d.probe.seeks + bad
            val k = d.notKnown(targets)
            assertTrue("bad seek $bad: $k of 20 NOT_KNOWN, $healthy when healthy", k <= healthy + 3)
        }
    }

    // One empty read, then the same extractor throws on its way to the place the search found.
    @Test fun aThrowOnTheWayToThePlaceLeavesNoAnchorBehind() {
        val dry = Decoder().warm()
        val used = dry.probe.seeks.let { before ->
            val probe = dry.probe
            probe.badSeeks = before + 1..before + 1
            assertTrue("found", dry.resume(9_000) >= 0)
            probe.seeks - before
        }
        val d = Decoder().warm()
        d.probe.badSeeks = d.probe.seeks + 1..d.probe.seeks + 1
        d.probe.throwAt = d.probe.seeks + used
        assertEquals(SampleIndex.LOST, d.resume(9_000))
        d.fromStartTo()
        val k = d.notKnownOf40()
        assertTrue("$k of 40 NOT_KNOWN", k <= 1)
    }

    // Bad reads in a row from a resume's first probe on, of every length up to 40: one of them ends with the read that
    // asks the lowest empty seek a second time, and the start is read on both sides of that.
    @Test fun badReadsInARowLeaveNoAnchorBehind() {
        for (target in listOf(4_000, 9_000, 12_000, 15_000)) for (bad in 1..40) {
            val d = Decoder().warm()
            val probe = d.probe
            probe.badSeeks = probe.seeks + 1..probe.seeks + bad
            d.resume(target)
            d.fromStartTo()
            probe.badSeeks = IntRange.EMPTY
            val k = d.notKnownOf40()
            assertTrue("$bad bad seeks at $target: $k of 40 NOT_KNOWN", k <= 1)
        }
    }

    // Every seek past the middle lands past the end: what the first resume learned of it serves the later ones.
    @Test fun seeksPastTheEndAreNotSearchedAgainByEveryResume() {
        for (silences in listOf(false, true)) {
            val file = IntArray(n) { music(it) }
            if (silences) for (a in listOf(3_000, 5_000, 7_000)) for (i in a until a + 400) file[i] = 7
            val d = Decoder(file) { us -> sampleAt(us).let { if (it > n / 2) n else it } }.warm()
            val before = d.seeks
            var notKnown = 0
            repeat(30) {
                if (d.resume(12_000 + it) < 0) notKnown++
                d.fromStartTo()
            }
            val seeks = d.seeks - before - 30  // without those of the reads from the start
            assertEquals("past the end", 30, notKnown)
            assertTrue("silences $silences: $seeks extractor seeks in 30 resumes", seeks <= 60)
            assertEquals("none opened", 3, d.opens.size)
        }
    }

    @Test fun aProbeThatStopsShortOfARunIsReplaced() {
        for (m in 1 until SampleIndex.RUN) {
            val d = Decoder().warm()
            val probe = d.probe
            probe.maxRead = m
            val k = d.notKnownOf40()
            assertTrue("reads $m: $k of 40 NOT_KNOWN", k <= 1)
            assertEquals("released once", 1, probe.released)
            assertEquals("one opened for it", 4, d.opens.size)
        }
    }

    // Seeks past the middle land three samples before the end of the file: the read is short because the file ends.
    @Test fun aReadCutShortByTheEndOfTheFileReplacesNoExtractor() {
        val d = Decoder { us -> sampleAt(us).let { if (it > n / 2) n - 3 else it } }.warm()
        val before = d.seeks
        repeat(30) {
            d.resume(12_000 + it)
            d.fromStartTo()
        }
        val seeks = d.seeks - before - 30
        assertEquals("none opened", 3, d.opens.size)
        assertEquals("none released", 0, d.opens.sumOf { it.released })
        assertTrue("$seeks extractor seeks in 30 resumes", seeks <= 60)
    }
}
