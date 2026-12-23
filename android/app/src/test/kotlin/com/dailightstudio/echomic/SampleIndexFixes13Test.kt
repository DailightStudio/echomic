package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Fixes 13: never move without a witness. Before the decoder's extractor is moved by a plain seek, to anywhere, one
 * that has read in order from 0 to the index end stays there, and the decoder is put on a place only where there is
 * such a one to compare with.
 */
class SampleIndexFixes13Test {
    private fun clean(r: Found) {
        assertEquals("another part played, undetected", emptyList<String>(), r.undetected.toList())
        assertEquals("differing samples fed with no witness", emptyList<String>(), r.noWitness.toList())
        assertEquals("extractors and lifecycle", emptyList<String>(), r.violations.toList())
    }

    // The seeds of the review. D1: a seek close to the start takes the in-order extractor back to 0.
    @Test fun theStartAgainAfterTwoSeeksAhead() = clean(flows("restart", listOf(1768, 2915, 7407)))

    @Test fun theStartAgainAfterATakeover() = clean(flows("tk", listOf(1645, 3105)))

    @Test fun theStartAgainWithAStoredLength() = clean(flows("known", listOf(171)))

    // D2: the takeover used the witness up.
    @Test fun aReturnToTheStartAfterATakeoverKeepsAWitnessAgain() = clean(flows("tk", listOf(502)))

    /** Of the fixes 12 results: a seek before the length is known, on a shape that went wrong without the witness. */
    @Test fun theSeedOfTheEarlyFlow() = clean(flows("early", listOf(94, 96, 302)))

    private fun hand(n: Int = 3000, from: Int = 1000, to: Int = 2000, len: Int = 300): IntArray {
        val file = IntArray(n) { it * -1640531527 }
        for (i in 0 until len) file[to + i] = file[from + i]
        return file
    }

    private fun source(file: IntArray = hand(), pct: Int = 50): FlowSource {
        val claimed = file.size.toLong() * AU * 1_000_000L / 44100 * pct / 100
        return FlowSource("hand", file, { us -> if (us <= 0L) 0L else us * file.size / claimed }, { false }, claimed)
    }

    private fun FlowSource.playTo(au: Int) {
        while (main.au < au && feed()) {}
    }

    private fun frame(au: Int) = au.toLong() * AU
    private fun us(au: Int) = frame(au) * 1_000_000L / 44100

    private fun FlowSource.assertWitnessAtTheEnd() {
        assertNotNull("no witness", ixWitness)
        assertEquals("the witness is at the index end", index!!.size, ixWitness!!.au)
    }

    private fun FlowSource.done() {
        close()
        assertEquals(emptyList<String>(), violations.toList())
        assertEquals("differing samples fed with no witness", emptyList<String>(), noWitness.toList())
    }

    /**
     * The review's minimal case: 78 s, 26.1-33.9 s repeated at 52.2-60.1 s, a container claiming a part of the length.
     * Play into the first copy, seek 0, play 1.3 s, seek into the copy: the part from 26.1 s later was played.
     */
    @Test fun theMinimalCase() {
        for (pct in listOf(40, 45, 50, 55, 60, 70, 80, 120, 150, 190)) for (t3 in listOf(1100, 1140, 1180)) {
            val src = source(pct = pct)
            src.keepCheckpoints()
            src.playTo(1210)
            src.seekTo(0)
            src.playTo(50)
            val at = src.resumeAt(frame(t3), frame(50))
            if (at < 0) src.seekTo(0)
            // The sample the frames handed out say the decoder is on: it hands out from the warm-up after it.
            var claimed = if (at < 0) 0 else ((at - SampleIndex.warmFrames(44100) + AU / 2) / AU).toInt()
            var wrong = 0
            while (claimed < t3 + 500 && !src.astray) {
                if (src.file[src.main.au] != src.file[claimed]) wrong++
                src.feed()
                claimed++
            }
            assertTrue("pct $pct to $t3: $wrong samples of another part, undetected", wrong == 0 || src.astray)
            src.done()
        }
    }

    @Test fun everyPlainSeekLeavesAWitnessAtTheIndexEnd() {
        for (to in listOf(0, 100, 900, 2500)) {
            val src = source()
            src.keepCheckpoints()
            src.playTo(600)
            src.seekTo(us(to))
            src.assertWitnessAtTheEnd()
            src.done()
        }
    }

    @Test fun nothingIndexedYetNeedsNoSecondExtractor() {
        val src = source()
        src.keepCheckpoints()
        src.seekTo(0)
        src.seekTo(us(900))
        assertEquals(1, src.all.size)
        src.done()
    }

    /** The takeover reads on with the witness; the one it leaves is the next probe, so holding again opens nothing. */
    @Test fun aSeekAfterATakeoverHoldsAgainWithoutAnotherOpen() {
        val src = source()
        src.keepCheckpoints()
        src.playTo(600)
        src.seekTo(us(100))
        val original = src.ixWitness!!
        assertTrue(src.resumeAt(frame(900), -1) >= 0)
        assertTrue("the witness is the decoder's", src.main === original)
        assertNull(src.ixWitness)
        val opened = src.all.size
        val probe = src.all.single { it !== src.main }
        probe.au = src.file.size  // a probe is left wherever it was: at its end too
        src.seekTo(0)
        src.assertWitnessAtTheEnd()
        assertTrue(src.ixWitness === original)
        assertTrue(src.main === probe)
        assertEquals(opened, src.all.size)
        src.done()
    }

    /**
     * takeWitness trusts the witness's time as that of the read from the start. The witness here was held, taken over,
     * held again after a seek to 0 and read along past the first index end.
     */
    @Test fun theWitnessTimeIsThatOfTheReadFromTheStart() {
        val src = source()
        src.keepCheckpoints()
        src.playTo(600)
        src.seekTo(us(1500))
        var w = src.ixWitness!!
        var at = src.resumeAt(frame(900), -1)
        assertTrue(src.main === w)
        assertEquals(w.au.toLong() * AU + SampleIndex.warmFrames(44100), at)
        src.seekTo(0)
        w = src.ixWitness!!
        src.playTo(700)
        assertEquals("read along", 700, w.au)
        at = src.resumeAt(frame(800), frame(700))
        assertTrue(src.main === w)
        assertEquals(700L * AU + SampleIndex.warmFrames(44100), at)
        src.done()
    }

    /** From the warm-up after the witness on, wherever the decoder is that is not between that and the target. */
    @Test fun whereTheWitnessIsTaken() {
        val end = 600L * AU + SampleIndex.warmFrames(44100)
        // The frame asked, the one the decoder is on, and whether the witness takes it.
        for ((frame, from, taken) in listOf(
            Triple(end, -1L, true),
            Triple(end - 1, -1L, false),
            Triple(frame(900), frame(2000), true),
            Triple(frame(900), frame(800), false),
        )) {
            val src = source()
            src.keepCheckpoints()
            src.playTo(600)
            src.seekTo(us(2000))
            val original = src.ixWitness!!
            src.resumeAt(frame, from)
            assertEquals("frame $frame from $from", taken, src.main === original)
            src.done()
        }
    }

    /** A decoder found astray asks again before it was put back: what it reads on with the witness is not astray. */
    @Test fun aTakeoverIsNotAstray() {
        val src = source()
        src.keepCheckpoints()
        src.playTo(600)
        assertTrue(src.resumeAt(frame(300), -1) >= 0)
        src.main.au += 500  // another place than the one it was put on
        src.feed()
        assertTrue(src.astray)
        assertTrue(src.resumeAt(frame(900), -1) >= 0)
        assertTrue(!src.astray)
        src.done()
    }

    /** A takeover where there is a probe already: the decoder's extractor until then is nobody's, and is released. */
    @Test fun aTakeoverWithAProbeReleasesTheDecodersExtractor() {
        val src = source()
        src.keepCheckpoints()
        src.playTo(600)
        assertTrue(src.resumeAt(frame(300), -1) >= 0)  // the first decoder's extractor stays
        assertTrue(src.resumeAt(frame(200), -1) >= 0)  // a third one is the probe
        assertEquals(3, src.all.size)
        val placed = src.main
        assertTrue(src.resumeAt(frame(900), -1) >= 0)
        assertEquals("released", 1, placed.releases)
        src.done()
    }

    // D5: the probe that is to be the decoder's extractor has no sample, or throws.
    @Test fun aBrokenProbeIsNotGivenToTheDecoder() {
        for (broken in listOf(true, false)) {
            val src = source()
            src.keepCheckpoints()
            src.playTo(600)
            src.seekTo(us(100))
            assertTrue(src.resumeAt(frame(900), -1) >= 0)  // a takeover: there is a probe, and no witness
            val probe = src.all.single { it !== src.main && it.releases == 0 }
            if (broken) probe.broken = true else probe.empty = true
            src.faulted = true
            src.seekTo(us(100))
            assertTrue("the decoder has the broken extractor", src.main !== probe)
            assertEquals("released", 1, probe.releases)
            src.assertWitnessAtTheEnd()
            assertTrue(src.feed())
            src.done()
        }
    }

    /** The one exception: no second extractor. The plain seek is made; the decoder is then put on no place. */
    @Test fun withoutASecondExtractorTheDecoderIsPutOnNoPlace() {
        for (to in listOf(0, 100)) {
            val src = source()
            src.keepCheckpoints()
            src.playTo(600)
            src.openFails = true
            src.faulted = true
            src.seekTo(us(to))
            assertNull(src.ixWitness)
            src.openFails = false
            src.playTo(src.main.au + 50)
            val main = src.main
            val au = main.au
            assertEquals(-1L, src.resumeAt(frame(500), -1))
            assertTrue(src.main === main && main.au == au)
            src.seekTo(0)
            assertNull("not at the index end: nothing to hold", src.ixWitness)
            src.playTo(650)
            assertTrue(src.resumeAt(frame(300), -1) >= 0)  // read in order to the end again
            src.assertWitnessAtTheEnd()
            src.done()
        }
    }

    /** The witness fails while the decoder is on a place: what it reads can be compared with nothing, so it is astray. */
    @Test fun aWitnessThatFailsAtATakeoverLeavesThePlacedExtractorAstray() {
        val src = source()
        src.keepCheckpoints()
        src.playTo(600)
        assertTrue(src.resumeAt(frame(300), -1) >= 0)
        src.ixWitness!!.broken = true
        src.faulted = true
        assertEquals(-1L, src.resumeAt(frame(900), -1))
        assertTrue(src.astray)
        src.seekTo(0)
        src.done()
    }

    /** A witness that fails beside a decoder that reads in order: the decoder is the next one, and is not astray. */
    @Test fun aWitnessThatFailsBesideADecoderInOrderIsOnlyDropped() {
        for (probeToo in listOf(false, true)) {
            val src = source()
            src.keepCheckpoints()
            src.playTo(600)
            src.seekTo(0)
            src.playTo(700)
            val w = src.ixWitness!!
            w.broken = true
            src.openBroken = probeToo
            src.faulted = true
            src.resumeAt(frame(900), -1)
            assertEquals("released at once, not only when the next one to fail is", 1, w.releases)
            src.openBroken = false
            if (!probeToo) assertTrue(!src.astray)
            src.seekTo(0)
            if (!probeToo) src.assertWitnessAtTheEnd()
            src.done()
        }
    }

    /** A probe that was found to have no start is not the decoder's next, though it has a sample there. */
    @Test fun aFailedProbeIsNotGivenToTheDecoder() {
        val src = source()
        src.keepCheckpoints()
        src.playTo(600)
        src.seekTo(us(100))
        assertTrue(src.resumeAt(frame(900), -1) >= 0)  // a takeover: there is a probe, and no witness
        val probe = src.all.single { it !== src.main }
        probe.endsAt = 3
        src.faulted = true
        src.resumeAt(frame(500), -1)
        src.seekTo(0)
        assertTrue("the decoder has the failed extractor", src.main !== probe)
        assertEquals(1, probe.releases)
        src.done()
    }

    /** Past the cap of the index nothing is followed, so there is nothing to leave: places are taken as before. */
    @Test fun pastTheCapAPlaceIsStillTaken() {
        val file = IntArray(SampleIndex.MAX_SAMPLES + 2000) { it * -1640531527 }
        val src = source(file)
        src.keepCheckpoints()
        src.playTo(SampleIndex.MAX_SAMPLES + 1000)
        src.seekTo(0)
        assertNull(src.ixWitness)
        assertTrue(src.resumeAt(frame(5000), -1) > 0)
        src.done()
    }

    /** LOST: the decoder's extractor was not moved (the probe was), so it is still the one to keep. */
    @Test fun aPlaceThatIsLostLeavesAWitness() {
        val src = source()
        src.keepCheckpoints()
        src.playTo(600)
        src.fickle = true  // an extractor opened now lands elsewhere the second time it seeks to a time
        val original = src.main
        assertEquals(0L, src.resumeAt(frame(500), -1))
        assertTrue("the decoder's read on to the end stays", src.ixWitness === original)
        src.assertWitnessAtTheEnd()
        src.fickle = false
        src.done()
    }
}
