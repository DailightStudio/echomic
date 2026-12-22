package com.dailightstudio.echomic

import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

/** Fixes 11: a probe that cannot read one region for a while answers as at the end of the file; what that leaves behind. */
class SampleIndexFixes11Test {
    private val rate = 44100
    private val au = 1152
    private val n = 16_000

    private fun music(i: Int) = i * -1640531527
    private fun secondsOf(samples: Int) = samples.toLong() * au * 1_000_000L / rate
    private fun sampleAt(us: Long) = (us * rate / (au * 1_000_000L)).toInt()
    private fun bytesOf(v: Int) = ByteBuffer.allocate(4).putInt(0, v)

    private inner class Cursor(val file: IntArray) : SampleCursor {
        var at = 0
        var badFrom = Int.MAX_VALUE  // from this sample on nothing can be read, for now
        var runsInto = false  // else: only a seek that lands there reads nothing
        private var bad = false
        private var shiftUs = 0L

        override fun seekTo(us: Long) {
            at = sampleAt(us).coerceIn(0, file.size)
            bad = at >= badFrom
            shiftUs = if (us == 0L || at >= file.size) 0 else us - secondsOf(at)
        }
        private val none get() = at >= file.size || if (runsInto) at >= badFrom else bad
        override fun timeUs(): Long = if (none) -1L else secondsOf(at) + shiftUs
        override fun hash() = if (none) SampleIndex.hashOf(ByteBuffer.allocate(0), 0) else SampleIndex.hashOf(bytesOf(file[at]), 4)
        override fun advance() {
            if (!none) at++
        }
    }

    /** What a [PcmDecoder] does with its [Checkpoints], on a file of [n] samples, all of it read, with a witness and a probe. */
    private inner class Decoder {
        val file = IntArray(n) { music(it) }
        val opens = arrayListOf(Cursor(file))  // the decoder's own, then every probe opened
        val cp = Checkpoints(opens[0]) { Cursor(file).also { opens += it } }
        val main get() = cp.main as Cursor
        val probe get() = cp.javaClass.getDeclaredField("probe").also { it.isAccessible = true }.get(cp) as Cursor

        init {
            cp.keep()
            fromStart()
            resume(1_500)
            fromStart()
            resume(2_000)
            fromStart()
        }

        fun fromStart() {
            main.seekTo(0)
            cp.seeked(0)
            while (main.at < n) {
                cp.fed(bytesOf(file[main.at]), 4, main.timeUs())
                main.at++
            }
        }

        fun resume(sample: Int) = cp.resume(sample.toLong() * au, rate, -1)
    }

    // The probe cannot read past [from] during [during] resumes, then it can again.
    private fun outage(runsInto: Boolean) {
        for (from in listOf(3_000, 6_000, 10_000)) for (during in listOf(1, 3)) {
            val r = java.util.Random(1)
            val d = Decoder()
            val probe = d.probe
            probe.runsInto = runsInto
            probe.badFrom = from
            repeat(during) {
                d.resume(12_000 + r.nextInt(3_000))
                d.fromStart()
            }
            probe.badFrom = Int.MAX_VALUE
            var notKnown = 0
            repeat(40) {
                if (d.resume(1_200 + r.nextInt(n - 2_000)) < 0) notKnown++
                d.fromStart()
            }
            assertTrue("unreadable from $from during $during: $notKnown of 40 NOT_KNOWN", notKnown <= 1)
        }
    }

    @Test fun aRegionThatCouldNotBeSoughtIntoForAWhileIsNotTheEndOfTheFile() = outage(runsInto = false)

    @Test fun aRegionThatCouldNotBeReadIntoForAWhileIsNotTheEndOfTheFile() = outage(runsInto = true)
}
