package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Fixes 14: past the cap of the index nothing is compared, so nothing is put or left on a place there. A full index
 * gives no place, and a placed decoder that gets to the cap is astray (.agent_handoff/waveform_search_fixes_14.md).
 */
class SampleIndexFixes14Test {
    private val warm = SampleIndex.warmFrames(44100)

    private fun frame(au: Int) = au.toLong() * AU
    private fun us(au: Int) = frame(au) * 1_000_000L / 44100

    /** Every sample different; [len] of them from [from] are in the file again at [to]. */
    private fun file(n: Int, from: Int = 0, to: Int = 0, len: Int = 0): IntArray {
        val file = IntArray(n) { it * -1640531527 }
        for (i in 0 until len) file[to + i] = file[from + i]
        return file
    }

    /** The seek map is linear, on a length of [pct] percent of the file. */
    private fun source(file: IntArray, cap: Int, pct: Int): FlowSource {
        val claimed = us(file.size) * pct / 100
        val map = { t: Long -> if (t <= 0L) 0L else t * file.size / claimed }
        return FlowSource("cap $cap", file, map, { false }, claimed, cap = cap)
    }

    private fun FlowSource.playTo(au: Int) {
        while (main.au < au && feed()) {}
    }

    /**
     * Seeks to the sample [target] from the sample [from] the decoder is on, as [MrTransport] does by decoding, and
     * reads until 500 past it. The samples fed that were not those of the file where the frames handed out say the
     * decoder is, while nothing said it was astray.
     */
    private fun FlowSource.wrong(target: Int, from: Int): Int {
        val at = resumeAt(frame(target), frame(from))
        var claimed = when {
            at >= 0 -> ((at - warm + AU / 2) / AU).toInt()
            from <= target -> main.au  // nothing moved: it reads on in order
            else -> 0.also { seekTo(0) }
        }
        var wrong = 0
        while (claimed < target + 500 && !astray) {
            if (file.getOrNull(main.au) != file[claimed]) wrong++
            feed()
            claimed++
        }
        return if (astray) 0 else wrong
    }

    private fun FlowSource.done() {
        close()
        assertEquals(emptyList<String>(), violations.toList())
        assertEquals("differing samples fed with no witness", emptyList<String>(), noWitness.toList())
    }

    /**
     * The review's case at the cap that was: a stretch that starts just before the cap, an identical copy later, and a
     * claimed length 3% off (a seek for a time near the cap lands 8000 samples further on). Past the cap: a seek there
     * with the index read past it. Under: a seek just before it, with the index not full yet, and reading on.
     */
    @Test fun atTheOldCapNoSeekPlaysAnotherPart() {
        val cap = 1 shl 18
        val seeks = listOf(
            Triple("past", cap + 100, listOf(cap + 200, cap + 2_000, cap + 20_000)),
            Triple("under", cap - 10, listOf(cap - 100, cap + 2_000)),
        )
        val bad = ArrayList<String>()
        val faults = ArrayList<String>()
        for (before in listOf(200, 1000)) for (over in listOf(0, 300, 3000)) for (gap in listOf(8_200, 8_900)) {
            val file = file(cap + 60_000, cap - before, cap - before + gap, before + over)
            for ((what, read, targets) in seeks) for (target in targets) {
                val src = source(file, cap, pct = 97)
                src.keepCheckpoints()
                src.playTo(read)
                src.seekTo(0)
                src.playTo(100)
                val wrong = src.wrong(target, 100)
                if (wrong > 0) bad += "before $before over $over gap $gap $what target ${target - cap}: $wrong"
                src.close()
                faults += src.violations + src.noWitness
            }
        }
        assertEquals("${bad.size} play another part", emptyList<String>(), bad.take(5))
        assertEquals(emptyList<String>(), faults.take(5))
    }

    @Test fun aFullIndexGivesNoPlaceAndMovesNothing() {
        val src = source(file(3000), cap = 1000, pct = 50)
        src.keepCheckpoints()
        src.playTo(1500)
        for (to in listOf(500, 2000)) {
            val main = src.main
            val au = main.au
            assertEquals(SampleIndex.NOT_KNOWN, src.resumeAt(frame(to), -1))
            assertTrue(src.main === main && main.au == au)
        }
        assertEquals("no extractor opened for nothing", 1, src.all.size)
        src.done()
    }

    @Test fun aPlacedExtractorThatGetsToTheCapIsAstray() {
        val src = source(file(3000), cap = 1000, pct = 50)
        src.keepCheckpoints()
        src.playTo(900)
        assertTrue(src.resumeAt(frame(500), -1) > 0)
        src.playTo(1000)
        assertFalse("compared as far as the cap", src.astray)
        src.feed()
        assertTrue("the first sample nothing can compare", src.astray)
        src.done()
    }

    /**
     * The one place a full index has: on with the witness, which read the file in order to the cap. It is safe
     * whatever the file holds, here a second time the stretch around the cap.
     */
    @Test fun aWitnessReadsOnPastTheCapOfAFullIndex() {
        val file = file(3000, from = 900, to = 1900, len = 300)
        val src = source(file, cap = 1000, pct = 50)
        src.keepCheckpoints()
        src.playTo(600)
        src.seekTo(0)  // the witness stays at 600, and goes on with what is appended
        val witness = src.ixWitness!!
        src.playTo(1200)
        assertEquals("the witness is at the cap", 1000, witness.au)
        assertEquals(SampleIndex.NOT_KNOWN, src.resumeAt(frame(500), -1))
        assertEquals(frame(1000) + warm, src.resumeAt(frame(1800), -1))
        assertTrue(src.main === witness)
        var claimed = 1000
        while (claimed < 2500) {
            assertEquals("sample $claimed", file[claimed], file[src.main.au])
            src.feed()
            claimed++
        }
        assertFalse(src.astray)
        assertNull(src.ixWitness)
        src.done()
    }

    @Test fun anIndexThatCannotGrowIsFullWhereItStands() {
        val index = SampleIndex(grownTimes = { a, n -> if (n > 2048) throw OutOfMemoryError() else a.copyOf(n) })
        for (i in 0 until 5000) index.fed(i, us(i))
        assertEquals(2048, index.size)
        assertTrue(index.full)
    }

    @Test fun aFullIndexWithAWitnessOpensNoProbe() {
        val src = source(file(3000), cap = 1000, pct = 50)
        src.keepCheckpoints()
        src.playTo(600)
        src.seekTo(0)  // the witness stays, and the decoder gets the second extractor
        src.playTo(1200)
        assertEquals(2, src.all.size)
        assertEquals(SampleIndex.NOT_KNOWN, src.resumeAt(frame(500), -1))
        assertEquals("no extractor opened for nothing", 2, src.all.size)
        src.done()
    }

    private fun SampleIndex.room(array: String): Int {
        val field = SampleIndex::class.java.getDeclaredField(array).apply { isAccessible = true }
        return java.lang.reflect.Array.getLength(field.get(this)!!)
    }

    @Test fun aGrowthThatFailsLeavesBothArraysAsTheyWere() {
        for (failing in listOf("hashes", "times")) {
            fun fails(array: String, n: Int) {
                if (array == failing && n > 2048) throw OutOfMemoryError()
            }
            val index = SampleIndex(
                grownHashes = { a, n -> fails("hashes", n); a.copyOf(n) },
                grownTimes = { a, n -> fails("times", n); a.copyOf(n) },
            )
            for (i in 0 until 5000) index.fed(i, us(i))
            assertEquals("$failing failed: hashes", 2048, index.room("hashes"))
            assertEquals("$failing failed: times", 2048, index.room("times"))
        }
    }

    /** The witness stays on the sample after the index's last through the shortage and after it. */
    @Test fun aShortageOfMemoryIsTriedOnceMoreByEachReadFromTheStart() {
        var short = true
        var tries = 0
        val index = SampleIndex(grownTimes = { a, n ->
            if (n > 2048) {
                tries++
                if (short) throw OutOfMemoryError()
            }
            a.copyOf(n)
        })
        var at = 2048
        val witness = object : SampleCursor {
            override fun seekTo(us: Long) = Unit
            override fun timeUs() = us(at)
            override fun hash() = at
            override fun advance() {
                at++
            }
        }
        fun readFromStart() {
            index.atStart()
            for (i in 0 until 5000) index.fed(i, us(i))
        }
        for (i in 0 until 2048) index.fed(i, us(i))
        index.witness = witness

        readFromStart()
        readFromStart()
        assertEquals("once a read, not once a sample", 2, tries)
        assertTrue(index.full)
        assertEquals(2048, at)

        index.atEnd()  // reading on from the end of the index is not a read from the start
        index.fed(2048, us(2048))
        assertEquals(2, tries)

        short = false
        readFromStart()
        assertFalse(index.full)
        assertEquals(5000, index.size)
        assertEquals("the witness is at the index end", 5000, at)
    }

    /**
     * A read from 0 that differs from the index drops the witness (the file is not what it was). The next hold leaves
     * another, and keeps the dropped one as the probe: nothing is left open that nothing refers to ([done]).
     */
    @Test fun aWitnessTheIndexDroppedIsStillReferredToAfterTheNextHold() {
        val src = source(file(3000), cap = SampleIndex.MAX_SAMPLES, pct = 50)
        src.keepCheckpoints()
        src.playTo(600)
        val dropped = src.main
        src.seekTo(0)
        src.file[50] = src.file[50].inv()
        src.playTo(80)
        assertNull("the index dropped it", src.ixWitness)
        src.seekTo(0)
        assertEquals("the witness is at the index end", src.index!!.size, src.ixWitness!!.au)
        assertEquals("still open", 0, dropped.releases)
        src.done()
    }
}
