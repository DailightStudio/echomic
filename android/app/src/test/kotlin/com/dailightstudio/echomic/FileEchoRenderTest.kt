package com.dailightstudio.echomic

import java.io.File
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** JVM tests for the file-echo render flow with a fake decoder and a fake native sink. */
class FileEchoRenderTest {
    @get:Rule val folder = TemporaryFolder()

    private class FakeSource(
        val totalFrames: Int,
        override val sampleRate: Int = 8000,
        override val channels: Int = 2,
        val failAfterFrames: Int = -1,
        val reportDuration: Boolean = true,
        val claimedFrames: Int = -1,  // what the container says; the decoder gives [totalFrames]
        val onRead: () -> Unit = {},
        val sample: (Int) -> Float = { 0.5f },
    ) : PcmSource {
        override val durationUs =
            if (reportDuration) (if (claimedFrames >= 0) claimedFrames else totalFrames) * 1_000_000L / sampleRate else 0L
        var given = 0
        var closed = false
        override fun read(dst: FloatArray): Int {
            onRead()
            if (failAfterFrames in 0..given) throw IOException("decode error")
            val n = minOf(dst.size / channels, totalFrames - given)
            for (f in 0 until n) for (c in 0 until channels) dst[f * channels + c] = sample(given + f)
            given += n
            return n
        }
        override fun seekTo(us: Long) {}
        private val checkpoints = unusedCheckpoints()
        override fun keepCheckpoints() = checkpoints.keep()
        override val hasCheckpoints: Boolean get() = checkpoints.hasCheckpoints
        override fun close() { closed = true }
    }

    private class FakeSink(
        val tmp: File,
        val sr: Int,
        val ch: Int,
        val failFeedAt: Int = -1,
        val finishOk: Boolean = true,
    ) : EchoSink {
        var frames = 0L
        var feeds = 0
        var released = false
        var finished = false
        val fed = ArrayList<Float>()  // first channel of every frame fed
        init { tmp.writeText("partial") }  // the native writer creates the file at open
        override fun feed(buf: FloatArray, frames: Int): Boolean {
            if (feeds++ == failFeedAt) return false
            this.frames += frames
            for (f in 0 until frames) fed += buf[f * ch]
            return true
        }
        override fun finish(): Boolean {
            finished = true
            if (finishOk) tmp.writeText("complete")
            return finishOk
        }
        override fun release() { released = true }
    }

    private val tmp get() = File(folder.root, "cache/echo_render.tmp").also { it.parentFile!!.mkdirs() }
    private val dest get() = File(folder.root, "recordings")

    private fun run(
        src: FakeSource,
        maxSeconds: Int = 600,
        failFeedAt: Int = -1,
        finishOk: Boolean = true,
        cancelled: () -> Boolean = { false },
        progress: MutableList<Double> = mutableListOf(),
        sinks: MutableList<FakeSink> = mutableListOf(),
        rename: (File, File) -> Boolean = { a, b -> a.renameTo(b) },
        stem: String = "echo_song",
        hasSpace: (Long) -> Boolean = { true },
        diskFull: () -> Boolean = { false },
        decodedMs: Long = 0,
    ): FileEchoOutcome =
        FileEchoRender.render(
            openSource = { src },
            openSink = { t, sr, ch -> FakeSink(t, sr, ch, failFeedAt, finishOk).also { sinks += it } },
            tmp = tmp,
            destDir = dest,
            stem = stem,
            maxSeconds = maxSeconds,
            isCancelled = cancelled,
            onProgress = { progress += it },
            hasSpace = hasSpace,
            rename = rename,
            diskFull = diskFull,
            decodedMs = decodedMs,
        )

    // Waveform round 8, item 5: as the peaks pass, a render reads in order and keeps no checkpoints for a seek.
    @Test fun theRenderDecoderKeepsNoCheckpoints() {
        val src = FakeSource(20_000)
        assertEquals("done", run(src).code)
        assertFalse(src.hasCheckpoints)
    }

    @Test fun writeFailuresOnAFullDiskAreNoSpaceNotWriteFailed() {
        assertEquals("no_space", run(FakeSource(20_000), failFeedAt = 1, diskFull = { true }).code)
        assertFalse(tmp.exists())
        assertEquals("no_space", run(FakeSource(100), finishOk = false, diskFull = { true }).code)
        assertFalse(tmp.exists())
        // the copy fallback of the move runs out of space (the free-space probe says so, or the exception does)
        val noRename: (File, File) -> Boolean = { _, _ -> false }
        dest.writeText("not a directory")  // the copy then fails with an IOException
        assertEquals("no_space", run(FakeSource(100), rename = noRename, diskFull = { true }).code)
        assertEquals("write_failed", run(FakeSource(100), rename = noRename).code)
        assertFalse(tmp.exists())
        assertTrue(FileEchoRender.isNoSpace(IOException("write failed: ENOSPC (No space left on device)")))
        assertTrue(FileEchoRender.isNoSpace(IOException("write failed: EDQUOT (Quota exceeded)")))
        assertFalse(FileEchoRender.isNoSpace(IOException("write failed: EIO (I/O error)")))
    }

    @Test fun done_movesTempIntoRecordingsAndLeavesNoTemp() {
        val src = FakeSource(5000)
        val sinks = mutableListOf<FakeSink>()
        val out = run(src, sinks = sinks)
        assertEquals("done", out.code)
        val f = File(out.path!!)
        assertEquals(File(dest, "echo_song.wav").absolutePath, f.absolutePath)
        assertEquals("complete", f.readText())
        assertFalse(tmp.exists())
        assertEquals(5000L, sinks[0].frames)
        assertTrue(sinks[0].finished && sinks[0].released && src.closed)
    }

    @Test fun tempIsNotVisibleInRecordingsBeforeFinish() {
        var listedWhileRendering: List<String>? = null
        val src = FakeSource(5000, onRead = { listedWhileRendering = dest.list()?.toList() ?: emptyList() })
        run(src)
        assertEquals(emptyList<String>(), listedWhileRendering)
    }

    @Test fun maxSecondsCapsTheInput() {
        val src = FakeSource(totalFrames = 80_000, sampleRate = 8000)  // 10 s of input
        val sinks = mutableListOf<FakeSink>()
        assertEquals("done", run(src, maxSeconds = 2, sinks = sinks).code)
        assertEquals(16_000L, sinks[0].frames)
    }

    @Test fun capOffByOneChunkBoundary() {
        // The cap is not a multiple of the chunk size: the last chunk is cut, not dropped or overshot.
        val src = FakeSource(totalFrames = 40_000, sampleRate = 8000)
        val sinks = mutableListOf<FakeSink>()
        run(src, maxSeconds = 3, sinks = sinks)
        assertEquals(24_000L, sinks[0].frames)
    }

    @Test fun shortFileIsRenderedWhole() {
        val sinks = mutableListOf<FakeSink>()
        run(FakeSource(300), sinks = sinks)
        assertEquals(300L, sinks[0].frames)
    }

    @Test fun maxSecondsIsClamped() {
        assertEquals(1, FileEchoRender.clampSeconds(0))
        assertEquals(1, FileEchoRender.clampSeconds(-5))
        assertEquals(60, FileEchoRender.clampSeconds(60))
        assertEquals(600, FileEchoRender.clampSeconds(100000))
    }

    @Test fun progressIsMonotoneBelowOneAndOnlyOnPercentChange() {
        val p = mutableListOf<Double>()
        run(FakeSource(100_000, sampleRate = 100_000), progress = p)
        assertTrue(p.isNotEmpty())
        assertEquals(p.sorted(), p)
        assertEquals(p.distinct(), p)
        assertTrue(p.all { it in 0.0..0.99 })
        assertEquals(0.99, p.last(), 1e-9)
    }

    @Test fun progressUsesTheCapAsTotalWhenTheFileIsLonger() {
        val p = mutableListOf<Double>()
        run(FakeSource(800_000, sampleRate = 8000), maxSeconds = 10, progress = p)
        assertEquals(0.99, p.last(), 1e-9)  // reached 100% of the 10 s, not 10% of 100 s
    }

    @Test fun unknownDurationStillProgressesWithoutExceedingTheCap() {
        val p = mutableListOf<Double>()
        run(FakeSource(16_000, reportDuration = false), maxSeconds = 4, progress = p)
        assertTrue(p.isNotEmpty() && p.all { it < 1.0 })
    }

    // Round 5, finding 5: container 2 s, decoder 120 s, cap 120 s. The progress ran up over the first 2 s, then
    // the total became the cap and nothing was reported for a minute and a half.
    @Test fun progressKeepsMovingWhenTheAudioGoesOnPastTheContainerLength() {
        val sr = 8000
        val at = mutableListOf<Int>()  // frames read when each progress was reported
        val p = mutableListOf<Double>()
        val src = FakeSource(120 * sr, channels = 1, claimedFrames = 2 * sr)
        val out = FileEchoRender.render(
            openSource = { src },
            openSink = { t, r, ch -> FakeSink(t, r, ch) },
            tmp = tmp, destDir = dest, stem = "echo_song", maxSeconds = 120, isCancelled = { false },
            onProgress = { p += it; at += src.given },
        )
        assertEquals("done", out.code)
        assertEquals(p.sorted(), p)
        assertEquals(p.distinct(), p)
        assertTrue(p.all { it in 0.0..0.99 })
        assertEquals(0.99, p.last(), 1e-9)
        assertEquals(120 * sr, at.last())  // the top only with the last frame
        // Past the claim it still moves: the three percent the claim leaves (round 6, item 4) are spent one per
        // third of the log scale, so the reports get rarer the further the audio outruns its container.
        assertTrue("reports after the claim: $at", at.count { it > 4 * sr && it < 100 * sr } >= 2)
    }

    // Round 6, item 4: an input exactly as long as its container says stood at 0.89 when its last frame went in,
    // and the next report was 0.99.
    @Test fun progressDoesNotJumpAtTheEndOfAnInputAsLongAsItsContainerSays() {
        val p = mutableListOf<Double>()
        run(FakeSource(800_000, sampleRate = 8000), maxSeconds = 600, progress = p)
        assertEquals(0.99, p.last(), 1e-9)
        val steps = (listOf(0.0) + p).zipWithNext { a, b -> b - a }
        assertTrue("largest step ${steps.max()}: $p", steps.max() <= 0.03 + 1e-9)
    }

    // A length a whole decode counted is the length: a straight line to the end, nothing held back.
    @Test fun progressIsAStraightLineOverADecodedLength() {
        val sr = 8000
        val at = mutableListOf<Int>()
        val p = mutableListOf<Double>()
        // The container says 5 s; the decode counted the 66 s the file holds.
        val src = FakeSource(66 * sr, channels = 1, claimedFrames = 5 * sr)
        val out = FileEchoRender.render(
            openSource = { src },
            openSink = { t, r, ch -> FakeSink(t, r, ch) },
            tmp = tmp, destDir = dest, stem = "echo_song", maxSeconds = 600, isCancelled = { false },
            onProgress = { p += it; at += src.given },
            decodedMs = 66_000,
        )
        assertEquals("done", out.code)
        assertEquals(p.sorted(), p)
        assertEquals(0.99, p.last(), 1e-9)
        val steps = (listOf(0.0) + p).zipWithNext { a, b -> b - a }
        assertTrue("largest step ${steps.max()}: $p", steps.max() <= 0.02 + 1e-9)
        // Every report is where the frames are: p of the way through the 66 s (to a chunk and a percent).
        for ((v, frames) in p.zip(at)) {
            assertEquals("$v at $frames", frames.toDouble() / (66 * sr), v / 0.99, 0.02)
        }
        assertEquals(1.0, FileEchoRender.progress(10, 10, 1000, decoded = true), 1e-12)
        assertEquals(0.5, FileEchoRender.progress(5, 10, 1000, decoded = true), 1e-12)
        assertEquals(1.0, FileEchoRender.progress(20, 10, 1000, decoded = true), 1e-12)
        assertEquals(0.5, FileEchoRender.progress(500, 2000, 1000, decoded = true), 1e-12)  // the cap cuts it
    }

    @Test fun progressRuleNeverGoesBackAndReachesTheEndOnlyAtTheCap() {
        val cap = 600L * 44100
        for (claim in listOf(0L, 1L, 44100L, 10L * 44100, 58L * 44100, cap - 1, cap, 2 * cap)) {
            var last = -1.0
            var fed = 0L
            while (fed < cap) {
                val v = FileEchoRender.progress(fed, claim, cap)
                assertTrue("claim $claim fed $fed: $v after $last", v > last)
                assertTrue("claim $claim fed $fed: $v", v < 1.0)
                last = v
                fed += 4096
            }
            assertEquals(1.0, FileEchoRender.progress(cap, claim, cap), 1e-12)
            assertEquals(1.0, FileEchoRender.progress(cap + 5, claim, cap), 1e-12)
        }
        // An input as long as its container says moves in a straight line, and is not at the end before the cap.
        assertEquals(0.485, FileEchoRender.progress(5, 10, 1000), 1e-12)
        assertEquals(0.97, FileEchoRender.progress(10, 10, 1000), 1e-12)
        // Past the claim: the same step for every doubling.
        val a = FileEchoRender.progress(20, 10, 1000) - FileEchoRender.progress(10, 10, 1000)
        val b = FileEchoRender.progress(400, 10, 1000) - FileEchoRender.progress(200, 10, 1000)
        assertTrue(a > 0.004)
        assertEquals(a, b, 1e-12)
    }

    @Test fun cancelDeletesTempAndCreatesNothing() {
        var reads = 0
        val src = FakeSource(1_000_000, onRead = { reads++ })
        val sinks = mutableListOf<FakeSink>()
        val out = run(src, sinks = sinks, cancelled = { reads >= 3 })
        assertEquals("cancelled", out.code)
        assertNull(out.path)
        assertFalse(tmp.exists())
        assertEquals(emptyList<String>(), dest.list()?.toList() ?: emptyList<String>())
        assertFalse(sinks[0].finished)
        assertTrue(sinks[0].released && src.closed)
    }

    @Test fun cancelAfterFinishStillDeletesTemp() {
        val sinks = mutableListOf<FakeSink>()
        val out = run(FakeSource(100), sinks = sinks, cancelled = { sinks.firstOrNull()?.finished == true })
        assertEquals("cancelled", out.code)
        assertFalse(tmp.exists())
        assertEquals(emptyList<String>(), dest.list()?.toList() ?: emptyList<String>())
    }

    @Test fun readErrorIsUnreadableAndDeletesTemp() {
        val src = FakeSource(10_000, failAfterFrames = 4096)
        val out = run(src)
        assertEquals("unreadable", out.code)
        assertFalse(tmp.exists())
        assertTrue(src.closed)
    }

    @Test fun emptyDecodeIsUnreadable() {
        val out = run(FakeSource(0))
        assertEquals("unreadable", out.code)
        assertFalse(tmp.exists())
    }

    @Test fun openFailureIsUnreadable() {
        val out = FileEchoRender.render(
            openSource = { throw IOException("DRM") },
            openSink = { _, _, _ -> error("not reached") },
            tmp = tmp, destDir = dest, stem = "echo_x", maxSeconds = 60,
            isCancelled = { false }, onProgress = {},
        )
        assertEquals("unreadable", out.code)
    }

    @Test fun staleTempIsRemovedAtStart() {
        tmp.writeText("leftover")
        val out = FileEchoRender.render(
            openSource = { throw IOException("x") },
            openSink = { _, _, _ -> null },
            tmp = tmp, destDir = dest, stem = "echo_x", maxSeconds = 60,
            isCancelled = { false }, onProgress = {},
        )
        assertEquals("unreadable", out.code)
        assertFalse(tmp.exists())
    }

    @Test fun sinkOpenFailureAndWriteFailureDeleteTemp() {
        val noSink = FileEchoRender.render(
            openSource = { FakeSource(100) },
            openSink = { t, _, _ -> t.writeText("x"); null },
            tmp = tmp, destDir = dest, stem = "echo_x", maxSeconds = 60,
            isCancelled = { false }, onProgress = {},
        )
        assertEquals("write_failed", noSink.code)
        assertFalse(tmp.exists())

        assertEquals("write_failed", run(FakeSource(20_000), failFeedAt = 1).code)
        assertFalse(tmp.exists())
        assertEquals("write_failed", run(FakeSource(100), finishOk = false).code)
        assertFalse(tmp.exists())
        assertEquals(emptyList<String>(), dest.list()?.toList() ?: emptyList<String>())
    }

    @Test fun capFadesTheInputSoTheCutDoesNotClick() {
        val amp = 0.8f
        val w = 2.0 * PI * 440.0 / 8000.0
        // cos: near its peak at the cap, the worst case for a cut
        val sine = { i: Int -> (amp * cos(w * i)).toFloat() }
        val maxStep = amp * w  // steepest step of the sine itself
        val sinks = mutableListOf<FakeSink>()
        val out = run(FakeSource(100_000, channels = 1, sample = sine), maxSeconds = 2, sinks = sinks)
        assertEquals("done", out.code)
        val fed = sinks[0].fed
        assertEquals(16_000, fed.size)
        // The tail of the chain renders zero input after the last fed frame: the cut is a step to 0.
        val steps = (fed + 0f).zipWithNext { a, b -> abs(b - a) }
        assertTrue("max step ${steps.max()} vs sine ${maxStep}", steps.max() <= 1.5 * maxStep)
        // Without the fade the same cut is a step of about 0.75: the test would catch it.
        val raw = (0 until 16_000).map(sine)
        assertTrue((raw + 0f).zipWithNext { x, y -> abs(y - x) }.max() > 1.5 * maxStep)
        // Before the fade the signal is untouched.
        assertEquals(sine(1000), fed[1000], 0f)
        assertEquals(sine(16_000 - 241), fed[16_000 - 241], 0f)
    }

    @Test fun naturalEndIsNotFaded() {
        val sinks = mutableListOf<FakeSink>()
        run(FakeSource(8_000, channels = 1), maxSeconds = 600, sinks = sinks)  // ends long before the cap
        assertEquals(0.5f, sinks[0].fed.last(), 0f)
        sinks.clear()
        run(FakeSource(16_000, channels = 1), maxSeconds = 2, sinks = sinks)  // ends exactly at the cap
        assertEquals(0.5f, sinks[0].fed.last(), 0f)
    }

    @Test fun capFadesWhenTheContainerUnderstatesTheLength() {
        // Metadata 58 s, decoded 66 s, cap 60 s: the old decision (metadata < cap = natural end) cut without a fade.
        val sinks = mutableListOf<FakeSink>()
        val p = mutableListOf<Double>()
        val src = FakeSource(66 * 8000, channels = 1, claimedFrames = 58 * 8000, sample = { 1f })
        assertEquals("done", run(src, maxSeconds = 60, sinks = sinks, progress = p).code)
        val fed = sinks[0].fed
        assertEquals(60 * 8000, fed.size)
        assertEquals(1f, fed[60 * 8000 - 241], 0f)
        assertEquals(1f / 241, fed.last(), 1e-6f)
        for (i in 60 * 8000 - 240 until fed.size) assertTrue(fed[i] < fed[i - 1])
        // Progress follows the decoded position: never back, never a jump to the end before the cap is reached.
        assertEquals(p.sorted(), p)
        assertEquals(0.99, p.last(), 1e-9)
        assertTrue(p.zipWithNext { a, b -> b - a }.all { it <= 0.011 })
    }

    @Test fun naturalEndBeforeTheCapStaysUnfadedWhenTheContainerOverstatesTheLength() {
        // Metadata 62 s, decoded 58 s, cap 60 s: the file ends by itself.
        val sinks = mutableListOf<FakeSink>()
        val src = FakeSource(58 * 8000, channels = 1, claimedFrames = 62 * 8000)
        assertEquals("done", run(src, maxSeconds = 60, sinks = sinks).code)
        assertEquals(58 * 8000L, sinks[0].frames)
        assertEquals(0.5f, sinks[0].fed.last(), 0f)
        // Ends within the fade window before the cap: still a natural end.
        sinks.clear()
        run(FakeSource(60 * 8000 - 100, channels = 1, claimedFrames = 70 * 8000), maxSeconds = 60, sinks = sinks)
        assertEquals(0.5f, sinks[0].fed.last(), 0f)
        assertEquals(60 * 8000L - 100, sinks[0].frames)
    }

    @Test fun capFadeIsTheSameWhateverTheChunking() {
        val one = FloatArray(100) { 1f }
        FileEchoRender.fadeOutBeforeCap(one, 100, 1, startFrame = 0, capFrames = 100, fadeFrames = 40)
        val two = FloatArray(100) { 1f }
        val a = two.copyOfRange(0, 77)
        val b = two.copyOfRange(77, 100)
        FileEchoRender.fadeOutBeforeCap(a, 77, 1, 0, 100, 40)
        FileEchoRender.fadeOutBeforeCap(b, 23, 1, 77, 100, 40)
        assertArrayEquals(one, a + b, 0f)
        assertEquals(1f, one[59], 0f)
        assertEquals(1f / 41, one[99], 1e-6f)
        for (i in 60 until 100) assertTrue(one[i] < one[i - 1])
    }

    @Test fun unsupportedSampleRateIsUnreadableAndNeverOpensTheSink() {
        for (sr in listOf(4000, 7999, 192_001, 384_000)) {
            val sinks = mutableListOf<FakeSink>()
            val src = FakeSource(1000, sampleRate = sr)
            assertEquals("unreadable", run(src, sinks = sinks).code)
            assertTrue("sr $sr", sinks.isEmpty() && src.closed)
            assertFalse(tmp.exists())
        }
        for (sr in listOf(8000, 192_000)) {
            assertEquals("done", run(FakeSource(1000, sampleRate = sr)).code)
        }
    }

    @Test fun cancelWhileTheDecoderOpensFreesTheJobAndCleansUpAfterwards() {
        val inOpen = CountDownLatch(1)
        val release = CountDownLatch(1)
        val src = FakeSource(10_000)
        val sinks = mutableListOf<FakeSink>()
        val job = FileEchoJob()
        var outcome: FileEchoOutcome? = null
        val worker = Thread {
            outcome = FileEchoRender.render(
                openSource = { inOpen.countDown(); release.await(); src },
                openSink = { t, sr, ch -> FakeSink(t, sr, ch).also { sinks += it } },
                tmp = tmp, destDir = dest, stem = "echo_x", maxSeconds = 60,
                isCancelled = { job.isCancelled }, onProgress = {},
            )
        }
        worker.start()
        assertTrue(inOpen.await(5, TimeUnit.SECONDS))
        assertTrue(job.cancel())  // the caller frees its slot now; the worker is still stuck in open
        assertTrue(worker.isAlive)
        release.countDown()
        worker.join(5000)
        assertEquals("cancelled", outcome!!.code)
        assertTrue(sinks.isEmpty() && src.closed)
        assertFalse(job.finish())  // nothing is reported by the worker
        assertFalse(tmp.exists())
        assertEquals(emptyList<String>(), dest.list()?.toList() ?: emptyList<String>())
    }

    @Test fun jobCancelAndFinishAreMutuallyExclusive() {
        val a = FileEchoJob()
        assertTrue(a.finish())
        assertFalse(a.cancel())
        assertFalse(a.isCancelled)
        val b = FileEchoJob()
        assertTrue(b.cancel())
        assertFalse(b.cancel())
        assertFalse(b.finish())
        assertTrue(b.isCancelled)
    }

    @Test fun notEnoughSpaceIsNoSpaceBeforeAnythingIsCreated() {
        var asked = -1L
        val sinks = mutableListOf<FakeSink>()
        val src = FakeSource(10_000, sampleRate = 48_000, channels = 2)
        val out = run(src, maxSeconds = 600, sinks = sinks, hasSpace = { asked = it; false })
        assertEquals("no_space", out.code)
        // The container's length with its margin (under 1 s: 1 s) + the 8 s tail, stereo, 16 bit.
        assertEquals(48_000L * 2 * 2 * (1 + 8), asked)
        assertTrue(sinks.isEmpty() && src.closed)
        assertFalse(tmp.exists())
        assertEquals(emptyList<String>(), dest.list()?.toList() ?: emptyList<String>())
    }

    // Round 6, item 5: the cap (10 minutes, 200 MB and more) was asked for whatever the file, and a 10 s clip was
    // refused on a device that had room for a hundred of it.
    @Test fun spaceIsAskedForTheDecodedLengthElseTheContainerLengthWithAMargin() {
        var asked = -1L
        // Nothing known: the cap.
        run(FakeSource(1000, reportDuration = false, channels = 2), maxSeconds = 100, hasSpace = { asked = it; true })
        assertEquals(8000L * 2 * 2 * (100 + 8), asked)
        // The container's 10 s: half as much again (the audio can outrun it; a write that fails is no_space too).
        run(FakeSource(8000 * 66, channels = 2, claimedFrames = 8000 * 10), maxSeconds = 100, hasSpace = { asked = it; true })
        assertEquals(8000L * 2 * 2 * (15 + 8), asked)
        // ...but never more than the cap.
        run(FakeSource(8000 * 90, channels = 2), maxSeconds = 100, hasSpace = { asked = it; true })
        assertEquals(8000L * 2 * 2 * (100 + 8), asked)
        // A decoded length is the length: no margin, whatever the container says.
        run(
            FakeSource(8000 * 66, channels = 2, claimedFrames = 8000 * 10), maxSeconds = 100, decodedMs = 66_000,
            hasSpace = { asked = it; true },
        )
        assertEquals(8000L * 2 * 2 * (66 + 8), asked)
        run(FakeSource(8000 * 10, channels = 2), maxSeconds = 100, decodedMs = 9_500, hasSpace = { asked = it; true })
        assertEquals(8000L * 2 * 2 * (10 + 8), asked)
        run(FakeSource(8000 * 200, channels = 2), maxSeconds = 100, decodedMs = 200_000, hasSpace = { asked = it; true })
        assertEquals(8000L * 2 * 2 * (100 + 8), asked)
        run(FakeSource(8000 * 200, channels = 6), maxSeconds = 100, hasSpace = { asked = it; true })
        assertEquals(8000L * 1 * 2 * (100 + 8), asked)  // 6 channels are written as mono
        assertEquals(48_000L * 2 * 2 * (600 + 8), FileEchoRender.neededBytes(48_000, 2, 600))
    }

    @Test fun surroundIsDownmixedToMono() {
        val sinks = mutableListOf<FakeSink>()
        run(FakeSource(100, channels = 6), sinks = sinks)
        assertEquals(1, sinks[0].ch)
        assertEquals(100L, sinks[0].frames)
        assertEquals(2, FileEchoRender.outChannels(2))
        assertEquals(1, FileEchoRender.outChannels(1))
        assertEquals(1, FileEchoRender.outChannels(8))
        val dst = FloatArray(2)
        FileEchoRender.downmixToMono(floatArrayOf(1f, 0f, 0f, 1f, 1f, 1f, 0f, 0f, 0f, 0f, 0f, 3f), dst, 2, 6)
        assertEquals(4f / 6f, dst[0], 1e-6f)
        assertEquals(0.5f, dst[1], 1e-6f)
    }

    @Test fun existingNameGetsNumberedSuffix() {
        dest.mkdirs()
        File(dest, "echo_song.wav").writeText("old")
        File(dest, "echo_song_2.wav").writeText("old")
        val out = run(FakeSource(100))
        assertEquals("echo_song_3.wav", File(out.path!!).name)
        assertEquals("old", File(dest, "echo_song.wav").readText())
    }

    @Test fun failedRenameFallsBackToCopyViaPart() {
        var renames = 0
        val out = run(FakeSource(100), rename = { a, b -> renames++; if (b.name.endsWith(".part")) a.renameTo(b) else false })
        assertEquals("done", out.code)
        assertEquals(1, renames)
        assertEquals("complete", File(out.path!!).readText())
        assertEquals(listOf("echo_song.wav"), dest.list()!!.toList())
        assertFalse(tmp.exists())
    }

    @Test fun outputStem() {
        assertEquals("echo_My Song", FileEchoRender.outputStem("My Song.mp3"))
        assertEquals("echo_a.b", FileEchoRender.outputStem("a.b.m4a"))
        assertEquals("echo_audio", FileEchoRender.outputStem(null))
        assertEquals("echo_audio", FileEchoRender.outputStem(""))
        assertEquals("echo_audio", FileEchoRender.outputStem("???.wav"))
        assertEquals("echo_x y", FileEchoRender.outputStem("../x:y.wav"))
        assertEquals("echo_노래 연습", FileEchoRender.outputStem("노래 연습.m4a"))
        assertEquals("echo_" + "a".repeat(60), FileEchoRender.outputStem("a".repeat(100) + ".mp3"))
        assertNotNull(FileEchoRender.outputStem("a\u0000b\n.wav"))
        assertEquals("echo_a b", FileEchoRender.outputStem("a\u0000b\n.wav"))
    }

    @Test fun uniqueFileMatchesLiveRecordingScheme() {
        val d = folder.newFolder("rec")
        assertEquals("20260101_000000.wav", RecordingFiles.uniqueFile(d, "20260101_000000").name)
        File(d, "20260101_000000.wav").writeText("")
        assertEquals("20260101_000000_2.wav", RecordingFiles.uniqueFile(d, "20260101_000000").name)
    }
}
