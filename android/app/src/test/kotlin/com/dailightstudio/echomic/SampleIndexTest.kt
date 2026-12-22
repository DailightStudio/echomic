package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import java.nio.ByteBuffer
import org.junit.Test

/** The checkpoints of a seek by decoding, against extractors whose seek does not land where it says. */
class SampleIndexTest {
    private val rate = 44100
    private val au = 1152

    /**
     * A file of [count] samples of 1152 frames. [map]: the sample a seek to a time lands on. The sample it lands
     * on is given the time that was asked for, as AOSP's MP3 extractor does. [bytes]: what a sample holds.
     */
    private inner class Cursor(
        val count: Int,
        val map: (Long) -> Long,
        val bytes: (Int) -> Int = { it * -1640531527 },
    ) : SampleCursor {
        var at = 0
        var seeks = 0
        private var basisUs = 0L
        private var basisAt = 0

        /** A second extractor on the same file. */
        val probe by lazy { Cursor(count, map, bytes) }

        override fun seekTo(us: Long) {
            seeks++
            at = map(us).coerceIn(0L, count.toLong()).toInt()
            basisUs = us
            basisAt = at
        }
        override fun timeUs() = if (at >= count) -1L else basisUs + (at - basisAt) * au * 1_000_000L / rate
        override fun hash() = bytes(at)
        override fun advance() { at++ }

        /** Reads on in order, as a decoder does, up to sample [to]. */
        fun feed(index: SampleIndex, to: Int) {
            while (at < to) {
                index.fed(hash(), timeUs())
                at++
            }
        }
    }

    private fun linear(claimedUs: Long, count: Int): (Long) -> Long = { us -> us * count / claimedUs }

    private fun secondsOf(samples: Int) = samples.toLong() * au * 1_000_000L / rate

    /** The frame [resume] answers must be the frame the cursor is really on, plus the warm-up. */
    private fun assertOnTheFrameItSays(c: Cursor, got: Long, target: Long) {
        assertEquals(c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
        assertTrue("$got is not within 4 s before $target", got <= target && got >= target - 4 * rate - au)
    }

    // A B A C: 52 s, 78 s, the same 52 s again byte for byte, 52 s. The container says 52.7 s for all of it.
    private val copyAt = 5000
    private val withACopy = { i: Int -> (if (i in copyAt until copyAt + 2000) i - copyAt else i) * -1640531527 }
    private fun fileWithACopy() = Cursor(9000, linear(secondsOf(2016), 9000), withACopy)

    @Test fun findsTheSampleWhateverTheSeekMapSays() {
        val count = 23_000  // 10 minutes
        val maps = mapOf(
            "0.5 s too long" to linear(secondsOf(count) + 500_000, count),
            "twice too long" to linear(secondsOf(count) * 2, count),
            "an eighth too short" to linear(secondsOf(count) * 58 / 66, count),
            "right" to linear(secondsOf(count), count),
            "not a straight line" to { us: Long -> (us / 30_000.0 + 500 * Math.sin(us / 6e7)).toLong() },
        )
        for ((name, map) in maps) {
            val c = Cursor(count, map)
            val index = SampleIndex()
            c.feed(index, count)
            for (sec in listOf(540L, 541L, 536L, 60L, 5L, 598L)) {
                val got = index.resume(c.probe, c, sec * rate, rate)
                assertTrue("$name, $sec s: $got", got >= 0)
                assertOnTheFrameItSays(c, got, sec * rate)
                // The times that follow are those of the read from the start, not the extractor's.
                assertEquals(c.at.toLong() * au * 1_000_000L / rate, index.fed(c.hash(), c.timeUs()))
            }
        }
    }

    @Test fun whatWasNotReadIsNotKnownAndNothingIsMoved() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) * 2, count))
        val index = SampleIndex()
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 100L * rate, rate))
        c.feed(index, 3_000)  // 78 s
        val here = 3_000L * au
        // Ahead of the decoder, and nothing was read past the decoder: where it is is the nearest place there is.
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 100L * rate, rate, here))
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 2L * rate, rate, here))  // as near the start as 0 is
        assertEquals(3_000, c.at)
        assertEquals(0, c.seeks)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 70L * rate, rate, here), 70L * rate)
    }

    // Round 8, item 3. The nearest checkpoint before a target that was not read is the end of what was read. It
    // was "not known", and the decoder read its way there from wherever it was.
    @Test fun aTargetPastWhatWasReadResumesWhereTheReadingStopped() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) + 500_000, count))
        val index = SampleIndex()
        c.feed(index, 20_800)  // 543 s
        for (from in listOf(60L * rate, -1L)) {  // a decoder that went back to 60 s; one that does not know where it is
            val got = index.resume(c.probe, c, 550L * rate, rate, from)
            assertEquals("from $from", c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
            assertTrue("from $from: sample ${c.at}", c.at in 20_800 - 8 - 4 * rate / au - 1..20_800 - 8)
        }
        // A decoder that is in those last seconds itself gains nothing.
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 550L * rate, rate, 541L * rate))
    }

    // A seek that lands in a part that was not read holds nothing the index knows: never taken for a place.
    @Test fun aLandingPastWhatWasReadIsTriedAgainEarlier() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) * 58 / 66, count))  // lands 14 % late
        val index = SampleIndex()
        c.feed(index, 2_000)  // 52 s
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 51L * rate, rate), 51L * rate)
    }

    // Round 8, item 1. A target 2 to 4 s past what was read: the first probe aimed past the last sample of the
    // index, found nothing, and "try earlier" and the correction took turns until the tries were used up.
    @Test fun aTargetJustPastWhatWasReadIsFoundInWhatWasRead() {
        val count = 23_000
        for ((name, map) in mapOf(
            "0.5 s too long" to linear(secondsOf(count) + 500_000, count),
            "twice too long" to linear(secondsOf(count) * 2, count),
            "an eighth too short" to linear(secondsOf(count) * 58 / 66, count),
        )) {
            val c = Cursor(count, map)
            val index = SampleIndex()
            c.feed(index, 20_800)  // 543.3 s
            for (sec in listOf(546L, 547L, 545L)) {
                val got = index.resume(c.probe, c, sec * rate, rate, 60L * rate)
                assertEquals("$name, $sec s", c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
                assertTrue("$name, $sec s: sample ${c.at}", c.at in 20_800 - 8 - 4 * rate / au - 1..20_800 - 8)
            }
        }
    }

    // Silence is the same bytes over and over: no place in it is a checkpoint. The decoder is left where it is.
    @Test fun silenceSaysNothingAboutWhereItIs() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) * 2, count), bytes = { 7 })
        val index = SampleIndex()
        c.feed(index, count)
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 300L * rate, rate))
        assertEquals(count, c.at)
        assertEquals(0, c.seeks)
    }

    // Round 8, item 2. A second of silence where the first probe lands: it said nothing, which was read as "past
    // what was read", and the search went round until the file was read from 0.
    @Test fun aProbeThatLandsInSilenceStepsOutOfIt() {
        val count = 23_000
        val silent = (297L * rate / au).toInt()..(298L * rate / au).toInt()
        val bytes = { i: Int -> if (i in silent) 7 else i * -1640531527 }
        for ((name, claimed) in mapOf("0.5 s too long" to secondsOf(count) + 500_000, "twice too long" to secondsOf(count) * 2)) {
            val c = Cursor(count, linear(claimed, count), bytes)
            val index = SampleIndex()
            c.feed(index, count)
            val got = index.resume(c.probe, c, 300L * rate, rate)
            assertTrue("$name: $got", got >= 0)
            assertOnTheFrameItSays(c, got, 300L * rate)
            assertFalse("$name: sample ${c.at}", c.at in silent)
        }
    }

    // Round 9, item 1. The index ends at 261 s, 52 s of silence follow, and the container is 14 % short: the first
    // probe for a target just past the end lands in the silence. That is a run of samples that are alike, which was
    // answered "says nothing about where it is" before the index was looked at; the index does not hold it, and
    // that is the answer: past what was read, earlier.
    @Test fun silenceThatWasNotReadIsUnreadAndNotAmbiguous() {
        val count = 29_974  // 783 s
        val readTo = 10_000  // 261 s
        val silent = readTo until readTo + 1_990  // 52 s
        val c = Cursor(count, linear(secondsOf(count) * 86 / 100, count), { i -> if (i in silent) 7 else i * -1640531527 })
        val index = SampleIndex()
        c.feed(index, readTo)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 60L * rate, rate), 60L * rate)
        val got = index.resume(c.probe, c, 264L * rate, rate)
        assertTrue("$got", got >= 0)
        assertEquals(c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
        assertTrue("dropped ${264L * rate - got} frames", got <= 264L * rate && 264L * rate - got < 8L * rate)
    }

    // The same for the shapes around it: how far the container is off, how long the silence, how far past.
    @Test fun silenceRightPastTheEndOfWhatWasReadNeverLosesTheSearch() {
        val count = 29_974
        val readTo = 10_000
        for (percent in listOf(80, 86, 95, 100, 110, 200)) for (silenceS in listOf(3, 12, 52)) for (past in listOf(1, 3, 6)) {
            val silent = readTo until readTo + (silenceS * rate / au)
            val c = Cursor(count, linear(secondsOf(count) * percent / 100, count), { i -> if (i in silent) 7 else i * -1640531527 })
            val index = SampleIndex()
            c.feed(index, readTo)
            val target = (secondsOf(readTo) / 1_000_000L + past) * rate
            val name = "container at $percent %, $silenceS s of silence, $past s past"
            val got = index.resume(c.probe, c, target, rate)
            assertTrue("$name: $got", got >= 0)
            assertEquals(name, c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
            assertTrue("$name: dropped ${target - got} frames", got <= target && target - got < 8L * rate)
        }
    }

    // Round 10, item 1. Silence is the same bytes everywhere: a run of it matched any silence that was read (a 0.21 s
    // silent intro is enough), so the search was AMBIGUOUS inside silence that was not read, never learnt that it
    // was past the end, and gave up. The round 9 case, with silent samples at the start of the file.
    @Test fun silenceThatWasNotReadIsUnreadWhateverSilenceWasReadBefore() {
        val count = 29_974  // 783 s
        val readTo = 10_000  // 261 s
        val silent = readTo until readTo + 1_990  // 52 s
        for (intro in listOf(0, 8, 40)) {
            val c = Cursor(count, linear(secondsOf(count) * 86 / 100, count), { i ->
                if (i < intro || i in silent) 7 else i * -1640531527
            })
            val index = SampleIndex()
            c.feed(index, readTo)
            assertOnTheFrameItSays(c, index.resume(c.probe, c, 60L * rate, rate), 60L * rate)
            val got = index.resume(c.probe, c, 264L * rate, rate)
            assertTrue("$intro silent samples at the start: $got", got >= 0)
            assertEquals("$intro", c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
            assertTrue("$intro: dropped ${264L * rate - got} frames", got <= 264L * rate && 264L * rate - got < 8L * rate)
        }
    }

    // Silence that is in the read part and goes on past its end: the probe lands in what was not read, and the
    // silence that was read is no evidence of where. Also silence that is read, with music after it.
    @Test fun silenceBothInsideTheReadPartAndPastItsEndIsFoundByTheMusicBeforeIt() {
        val count = 29_974
        val readTo = 10_000
        for (inside in listOf(8, 38, 76)) for (percent in listOf(86, 100, 200)) for (intro in listOf(0, 40)) {
            val silent = readTo - inside until readTo + 1_990
            val c = Cursor(count, linear(secondsOf(count) * percent / 100, count), { i ->
                if (i < intro || i in silent) 7 else i * -1640531527
            })
            val index = SampleIndex()
            c.feed(index, readTo)
            val name = "$inside silent samples read, container at $percent %, $intro at the start"
            val got = index.resume(c.probe, c, 264L * rate, rate)
            assertTrue("$name: $got", got >= 0)
            assertEquals(name, c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
            assertFalse("$name: sample ${c.at}", c.at in silent)
            assertTrue("$name: dropped ${264L * rate - got} frames", got <= 264L * rate && 264L * rate - got < 13L * rate)
        }
    }

    // Round 10, item 2. PcmDecoder cannot be built on the JVM, so what it does is read in what it is: the index is
    // made in [Checkpoints.keep] and nowhere else, and PcmDecoder calls that from [PcmSource.keepCheckpoints] only
    // (not in its init, not in open): so a decoder nobody asked has no index.
    @Test fun noIndexIsMadeExceptWhereKeepCheckpointsAsksForIt() {
        fun code(name: String): String {
            val dir = listOf("src/main/kotlin", "app/src/main/kotlin").map { java.io.File(it) }.first { it.isDirectory }
            return java.io.File(dir, "com/dailightstudio/echomic/$name").readText()
                .replace(Regex("""/\*[\s\S]*?\*/"""), "").replace(Regex("//.*"), "")
        }
        val decoder = code("PcmDecoder.kt")
        val keeps = Regex("""\.keep\(\)""").findAll(decoder).toList()
        assertEquals(1, keeps.size)
        assertTrue(decoder.lines().single { ".keep()" in it }.contains("override fun keepCheckpoints()"))
        assertFalse("SampleIndex is made in PcmDecoder", Regex("""SampleIndex\(""").containsMatchIn(decoder))
        val ix = code("SampleIndex.kt")
        val made = ix.lines().filter { Regex("""=\s*SampleIndex\(""").containsMatchIn(it) }
        assertEquals(made.toString(), 1, made.size)
        val keep = ix.substringAfter("fun keep()").substringBefore("}")
        assertTrue(keep.contains("SampleIndex(lead"))
        // And a Checkpoints that nobody asked has none, whatever it is fed and told.
        val cp = unusedCheckpoints()
        cp.seeked(0)
        cp.fed(java.nio.ByteBuffer.allocate(4), 4, 0)
        assertFalse(cp.hasCheckpoints)
        cp.keep()
        assertTrue(cp.hasCheckpoints)
    }

    // Round 9, item 2. Silence over the whole window before the target (296 s to 299.5 s, the window is 295.7 s to
    // 299.7 s): every step beside the first probe lands in it, and the answer was "not known", which the transport
    // turns into a read from 0. A window that ends before the silence is tried next, up to [SampleIndex.WINDOWS]
    // of them: the drop is longer, by 4 s a window, and that is the bound (here: three windows, 12.3 s).
    @Test fun silenceOverTheWholeWindowFindsACheckpointBeforeIt() {
        val count = 23_000
        val silent = (296L * rate / au).toInt()..(299_500_000L * rate / au / 1_000_000L).toInt()
        val bytes = { i: Int -> if (i in silent) 7 else i * -1640531527 }
        for ((name, claimed) in mapOf("0.5 s too long" to secondsOf(count) + 500_000, "twice too long" to secondsOf(count) * 2)) {
            val c = Cursor(count, linear(claimed, count), bytes)
            val index = SampleIndex()
            c.feed(index, 20_800)  // 543 s
            val got = index.resume(c.probe, c, 300L * rate, rate)
            assertTrue("$name: $got", got >= 0)
            assertEquals(name, c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
            assertFalse("$name: sample ${c.at}", c.at in silent)
            assertTrue("$name: dropped ${300L * rate - got} frames", 300L * rate - got <= 13L * rate)
        }
    }

    // Round 8, item 4. The probe lands in the second A, which was not read yet, on bytes the index has once: from
    // the first. Nothing there can tell. What follows the copy is not what followed the original.
    @Test fun aCopyOfAPartThatWasReadIsFoundOutByWhatFollowsIt() {
        val c = fileWithACopy()
        val index = SampleIndex()
        c.feed(index, 2_411)  // 63 s: A and the start of B
        val got = index.resume(c.probe, c, 40L * rate, rate)
        assertTrue("sample ${c.at}", c.at >= copyAt)
        assertEquals((c.at - copyAt).toLong() * au + SampleIndex.warmFrames(rate), got)  // taken for the first A
        c.feed(index, copyAt + 2000)  // to the end of the copy: as it was after the original
        assertFalse(index.astray)
        c.feed(index, copyAt + 2001)  // C, where B was
        assertTrue(index.astray)
        assertEquals(2_411, index.size)
        c.seekTo(0)
        index.atStart()
        assertFalse(index.astray)
    }

    // The same, but the index ended inside A: what followed the copy was added to it as what follows A. The next
    // read in order from the start is the file, and takes that out again.
    @Test fun aReadFromTheStartPutsRightWhatAWrongCheckpointAdded() {
        val c = fileWithACopy()
        val index = SampleIndex()
        c.feed(index, 1_500)
        index.resume(c.probe, c, 38L * rate, rate)
        assertTrue("sample ${c.at}", c.at >= copyAt)
        c.feed(index, copyAt + 2500)  // into C
        assertFalse(index.astray)  // there was nothing to compare it with
        assertEquals(2_500, index.size)
        c.seekTo(0)
        index.atStart()
        c.feed(index, 9000)
        assertEquals(9000, index.size)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 100L * rate, rate), 100L * rate)  // in B
    }

    // The place is looked for with a second extractor: one that fails found nothing.
    @Test fun aProbeThatFailsMovesNothing() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count), count))
        val index = SampleIndex()
        c.feed(index, count)
        val broken = object : SampleCursor {
            override fun seekTo(us: Long) = throw IllegalStateException("released")
            override fun timeUs() = 0L
            override fun hash() = 0
            override fun advance() {}
        }
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(broken, c, 300L * rate, rate))
        assertEquals(0, c.seeks)
        // And the index still follows the decoder.
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 300L * rate, rate), 300L * rate)
    }

    @Test fun aSeekNothingCheckedEndsTheCount() {
        val count = 5_000
        val c = Cursor(count, linear(secondsOf(count) * 2, count))
        val index = SampleIndex()
        c.feed(index, 1_000)
        c.seekTo(secondsOf(4_000))  // lands on sample 2000
        index.lost()
        c.feed(index, 2_500)
        assertEquals(1_000, index.size)
    }

    // Round 8, item 5. The index is made when the transport asks for it, after the decoder fed its first samples
    // to open the file: those are not in it, and a read from the start goes by them again.
    @Test fun anIndexThatStartsAfterTheFirstSamplesFindsItsCheckpoints() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) + 500_000, count))
        c.at = 6
        val index = SampleIndex(lead = 6)
        c.feed(index, count)
        assertEquals(count - 6, index.size)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 300L * rate, rate), 300L * rate)
        c.seekTo(0)
        index.atStart()
        c.feed(index, count)
        assertEquals(count - 6, index.size)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 60L * rate, rate), 60L * rate)
    }

    // Past the cap nothing is added: the last checkpoint is where the index ends.
    @Test fun theIndexIsBounded() {
        val c = Cursor(10_000, linear(secondsOf(10_000), 10_000))
        val index = SampleIndex(cap = 4_000)
        c.feed(index, 10_000)
        assertEquals(4_000, index.size)
        assertOnTheFrameItSays(c, index.resume(c.probe, c, 60L * rate, rate), 60L * rate)
        val got = index.resume(c.probe, c, 200L * rate, rate)
        assertEquals(c.at.toLong() * au + SampleIndex.warmFrames(rate), got)
        assertTrue("sample ${c.at}", c.at in 4_000 - 8 - 4 * rate / au - 1..4_000 - 8)
        assertEquals(SampleIndex.NOT_KNOWN, index.resume(c.probe, c, 200L * rate, rate, 150L * rate))
    }

    // Round 9, item 5. What a decoder does when it is not asked: [Checkpoints] is the part of PcmDecoder that holds
    // the index and the second extractor, and PcmDecoder only forwards to it (the JVM cannot build a PcmDecoder).
    // The peaks pass and file echo read the file once, in order: no index (12 bytes and a hash of every byte per
    // sample), no second extractor, no seek, whatever they are asked to resume.
    @Test fun aDecoderThatWasNotAskedKeepsNoIndexAndOpensNoSecondExtractor() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count), count), { SampleIndex.hashOf(sampleBytes(it), 4) })
        var opened = 0
        val cp = Checkpoints(c) { opened++; c.probe }
        while (c.timeUs() >= 0) {
            assertEquals(c.timeUs(), cp.fed(sampleBytes(c.at), 4, c.timeUs()))
            c.advance()
        }
        cp.seeked(0)
        assertFalse(cp.hasCheckpoints)
        assertEquals(SampleIndex.NOT_KNOWN, cp.resume(300L * rate, rate, -1))
        assertEquals(SampleIndex.NOT_KNOWN, cp.resume(10L * rate, rate, 400L * rate))
        assertFalse(cp.probing)
        assertEquals(0, opened)
        assertEquals(0, c.seeks)
        assertEquals(0, c.probe.seeks)
    }

    // ... and when it is asked, from the sample it is on: the ones before were fed without a hash, and a read from
    // the start goes by them. The second extractor is opened by the first [resume], not before.
    @Test fun aDecoderThatWasAskedKeepsTheIndexAndOpensTheSecondExtractorWhenItResumes() {
        val count = 23_000
        val c = Cursor(count, linear(secondsOf(count) + 500_000, count), { SampleIndex.hashOf(sampleBytes(it), 4) })
        var opened = 0
        val cp = Checkpoints(c) { opened++; c.probe }
        c.at = 6
        repeat(6) { cp.fed(sampleBytes(it), 4, 0) }  // what the open fed
        cp.keep()
        assertTrue(cp.hasCheckpoints)
        while (c.timeUs() >= 0) {
            cp.fed(sampleBytes(c.at), 4, c.timeUs())
            c.advance()
        }
        assertFalse(cp.probing)
        assertEquals(0, opened)
        assertOnTheFrameItSays(c, cp.resume(300L * rate, rate, -1), 300L * rate)
        assertEquals(1, opened)
        assertTrue(c.probe.seeks > 0)
        assertOnTheFrameItSays(c, cp.resume(60L * rate, rate, -1), 60L * rate)
        assertEquals(1, opened)
        // A decoder that was moved by a seek nothing checked has no start to count from.
        val moved = Checkpoints(c) { c.probe }
        moved.seeked(5_000_000L)
        moved.keep()
        assertFalse(moved.hasCheckpoints)
    }

    private fun sampleBytes(i: Int): ByteBuffer = ByteBuffer.allocate(4).putInt(0, i * -1640531527)
}
