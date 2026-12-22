package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

/** Fixes 7: which copy is remembered and for how long, and a witness that fails. */
class SampleIndexFixes7Test {
    private val rate = 44100
    private val au = 1152

    private fun music(i: Int) = i * -1640531527
    private fun secondsOf(samples: Int) = samples.toLong() * au * 1_000_000L / rate

    private fun bytesOf(v: Int) = ByteBuffer.allocate(4).putInt(0, v)
    private fun hashOf(v: Int) = SampleIndex.hashOf(bytesOf(v), 4)

    private inner class Cursor(val file: IntArray, val map: (Long) -> Long) : SampleCursor {
        var at = 0
        var failHash = false
        var failAdvance = false
        private var basisUs = 0L
        private var basisAt = 0

        override fun seekTo(us: Long) {
            at = map(us).coerceIn(0L, file.size.toLong()).toInt()
            basisUs = us
            basisAt = at
        }
        override fun timeUs(): Long = if (at >= file.size) -1L else basisUs + (at - basisAt) * au * 1_000_000L / rate
        override fun hash(): Int {
            check(!failHash) { "hash" }
            // At the end there are no bytes to read, and what PcmDecoder's cursor gives is the hash of none.
            return if (at < file.size) hashOf(file[at]) else SampleIndex.hashOf(ByteBuffer.allocate(0), 0)
        }
        override fun advance() {
            check(!failAdvance) { "advance" }
            at++
        }
    }

    private fun field(o: Any, name: String): Any? = o.javaClass.getDeclaredField(name).also { it.isAccessible = true }.get(o)

    /** What a [PcmDecoder] does with its [Checkpoints], on a file whose samples are the numbers in [file]. */
    private inner class Decoder(val file: IntArray, map: (Long) -> Long) {
        var opened = 0  // extractors opened beside the decoder's own
        val cp = Checkpoints(Cursor(file, map)) {
            opened++
            Cursor(file, map)
        }
        val main get() = cp.main as Cursor
        val index get() = field(cp, "index") as SampleIndex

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
    }

    // [len] samples from 3000 are in the file again at 9000, and a seek past sample 3000 lands on the copy. Each resume
    // that goes astray is followed by the redo from 0, a little further than before.
    private fun longCopy(len: Int, past: Int): Int {
        val n = 16_000
        val file = IntArray(n) { music(if (it in 9_000 until 9_000 + len) it - 6_000 else it) }
        val t3 = secondsOf(3_000)
        val map = { us: Long -> if (us < t3) us * n / secondsOf(n) else us * n / secondsOf(n) + 6_000 }
        val d = Decoder(file, map)
        var end = 3_000 + len + past
        d.fromStartTo(end)
        val target = 3_000 + len / 2
        var astrays = 0
        for (round in 1..6) {
            val got = d.cp.resume(target.toLong() * au, rate, -1)
            if (got >= 0) {
                val wrong = d.main.at != field(d.index, "usedP")
                var k = 0
                while (k < 4_000 && d.main.timeUs() >= 0 && !d.cp.astray) {
                    d.feed()
                    k++
                }
                if (d.cp.astray) astrays++ else assertFalse("len $len past $past round $round: on the copy and not astray", wrong)
            }
            end += 100
            d.fromStartTo(end)
        }
        return astrays
    }

    @Test fun aLongCopyIsBarredInAFewAstraysAndNotOneForEveryResume() {
        for (len in listOf(700, 2_500)) for (past in listOf(400, -100)) {
            val astrays = longCopy(len, past)
            println("long copy $len past $past: $astrays astrays in 6 rounds")
            assertTrue("copy of $len, read $past past it: $astrays astrays in 6 rounds", astrays <= 2)
        }
    }

    // A silence of [RUN] samples, where the stretch 1300..1600 that is also at 5000 ends: another silence read later
    // says nothing about the copy, which was not read.
    @Test fun aSilenceOfExactlyRunSamplesReadElsewhereDoesNotForgetTheCopy() {
        val n = 9_000
        val file = IntArray(n) { music(it) }
        for (i in 1600 - SampleIndex.RUN until 1600) file[i] = 42
        for (k in 0 until 300) file[5000 + k] = file[1300 + k]
        for (i in 5300 until 5340) file[i] = 42
        for (i in 3500 until 3540) file[i] = 42
        val map = { us: Long -> val x = us * n / secondsOf(n); if (x in 1300 until 1600) x + 3700 else x }
        val index = SampleIndex()
        val main = Cursor(file, map)
        val probe = Cursor(file, map)
        fun fromStartTo(to: Int) {
            main.seekTo(0)
            index.atStart()
            while (main.at < to) {
                index.fed(main.hash(), main.timeUs())
                main.advance()
            }
        }
        fromStartTo(3_000)
        var astrays = 0
        for (round in 1..3) {
            if (index.resume(probe, main, 1450L * au, rate) >= 0) {
                var k = 0
                while (!index.astray && k++ < 400) {
                    index.fed(main.hash(), main.timeUs())
                    main.advance()
                }
                if (index.astray) astrays++
            }
            fromStartTo(4_000)
        }
        assertEquals("astrays", 1, astrays)
        assertEquals("still remembered", 1, field(index, "xN"))
        fromStartTo(n)  // the copy too
        index.resume(probe, main, 1450L * au, rate)
        assertEquals("forgotten once the copy was read", 0, field(index, "xN"))
    }

    // The copy's matched stretch ends in a silence that is in the index already. Reading the file to its end, the copy
    // too, makes the bar pointless: the places before the copy of the original are checkpoints again.
    @Test fun aCopyThatEndsInASilenceIsForgottenOnceTheCopyWasRead() {
        val n = 9_000
        val file = IntArray(n) { music(it) }
        for (i in 1500 until 1600) file[i] = 42
        for (k in 0 until 300) file[5000 + k] = file[1300 + k]
        val map = { us: Long -> val x = us * n / secondsOf(n); if (x in 1300 until 1600) x + 3700 else x }
        val index = SampleIndex()
        val main = Cursor(file, map)
        val probe = Cursor(file, map)
        fun feedTo(to: Int) {
            while (main.at < to && !index.astray) {
                index.fed(main.hash(), main.timeUs())
                main.advance()
            }
        }
        feedTo(3_000)
        assertTrue("first resume", index.resume(probe, main, 1450L * au, rate) >= 0)
        feedTo(main.at + 400)
        assertTrue("on the copy", index.astray)
        main.seekTo(0)
        index.atStart()
        feedTo(n)
        var targets = 0
        var notKnown = 0
        for (t in 1000..1700 step 5) {
            targets++
            val m = Cursor(file, map)
            val got = index.resume(probe, m, t.toLong() * au, rate)
            if (got < 0) notKnown++ else assertEquals("target $t: wrong place", field(index, "usedP"), m.at)
        }
        println("silence copy read: $notKnown of $targets NOT_KNOWN")
        assertEquals(141, targets)
        assertTrue("$notKnown of $targets NOT_KNOWN", notKnown <= 18)
    }

    // The stretch 3000..5500 is in the file again at 9000, and the resume is put on the copy: the sample at 5500 is the
    // first that is not the file's. Returns the decoder, played on until the index has [size] samples, and the witness.
    private fun onTheCopy(size: Int): Pair<Decoder, Cursor> {
        val n = 16_000
        val file = IntArray(n) { music(if (it in 9_000 until 11_500) it - 6_000 else it) }
        val t3 = secondsOf(3_000)
        val map = { us: Long -> if (us < t3) us * n / secondsOf(n) else us * n / secondsOf(n) + 6_000 }
        val d = Decoder(file, map)
        d.fromStartTo(5_000)
        assertTrue("found", d.cp.resume(3_600L * au, rate, -1) >= 0)
        val witness = d.index.witness as Cursor
        while (d.index.size < size) d.feed()
        assertFalse(d.cp.astray)
        return d to witness
    }

    // [usedT]: the seek time of the anchor the extractor was put on, before it went astray.
    private fun assertAstrayWithNoBar(d: Decoder, size: Int, usedT: Long) {
        assertTrue("astray", d.cp.astray)
        repeat(10) { d.feed() }  // where the extractor is is not known any more: none of this is appended
        assertEquals("index size", size, d.index.size)
        val anchors = (field(d.index, "aT") as LongArray).take(field(d.index, "aN") as Int)
        assertFalse("the anchor it was put on is not used again", usedT in anchors)
        assertEquals("the witness is dropped", null, d.index.witness)
        assertEquals("nothing says it was a copy", 0, field(d.index, "xN"))
        val hashes = field(d.index, "hashes") as IntArray
        for (i in 0 until d.index.size) assertEquals("index sample $i", hashOf(d.file[i]), hashes[i])
        // The redo from 0 meets no witness: it reads on without going astray.
        d.fromStartTo(5_600)
        assertFalse("the redo", d.cp.astray)
        assertEquals(5_600, d.index.size)
    }

    @Test fun aWitnessThatFailsAtTheCompareMakesTheExtractorAstray() {
        val (d, witness) = onTheCopy(5_500)
        witness.failHash = true
        val usedT = field(d.index, "usedT") as Long
        d.feed()  // not the file's sample
        assertAstrayWithNoBar(d, 5_500, usedT)
    }

    @Test fun aWitnessThatFailsToAdvanceMakesTheExtractorAstray() {
        val (d, witness) = onTheCopy(5_499)
        witness.failAdvance = true
        val usedT = field(d.index, "usedT") as Long
        d.feed()  // the file's sample: equal and appended, and then the witness cannot follow
        assertAstrayWithNoBar(d, 5_500, usedT)
    }

    // The witness is dropped, and the redo from 0 reads to the end of the index: that extractor stays there and the
    // dropped one is the next probe. No fourth extractor is opened.
    @Test fun aDroppedWitnessIsTheNextProbeAndNoFourthExtractorIsOpened() {
        val n = 8_000
        val d = Decoder(IntArray(n) { music(it) }) { us -> us * n / secondsOf(n) }
        d.fromStartTo(5_000)
        assertTrue("first", d.cp.resume(3_600L * au, rate, -1) >= 0)
        val witness = d.index.witness as Cursor
        assertTrue("second", d.cp.resume(2_000L * au, rate, -1) >= 0)
        assertEquals("the decoder's, the witness and the probe", 2, d.opened)
        witness.failHash = true
        while (!d.cp.astray) d.feed()
        assertEquals(null, d.index.witness)
        witness.failHash = false
        d.fromStartTo(d.index.size)
        assertTrue("after the redo", d.cp.resume(3_600L * au, rate, -1) >= 0)
        assertTrue("with the dropped one as the probe", d.cp.resume(2_000L * au, rate, -1) >= 0)
        assertEquals("opened", 2, d.opened)
    }

    // The witness is at the end of the file: a sample the placed extractor still has is not the file's, even one with
    // no bytes, which hashes as the witness's read at the end does.
    @Test fun aSamplePastWhereTheFileEndsIsNotAppended() {
        val n = 5_000
        val d = Decoder(IntArray(n) { music(it) }) { us -> us * n / secondsOf(n) }
        d.fromStartTo(n)
        assertTrue("found", d.cp.resume(3_600L * au, rate, -1) >= 0)
        while (d.main.timeUs() >= 0) d.feed()
        assertFalse("to the end of the file", d.cp.astray)
        d.cp.fed(ByteBuffer.allocate(0), 0, secondsOf(n))
        assertTrue("astray", d.cp.astray)
        assertEquals("index size", n, d.index.size)
    }
}
