package com.dailightstudio.echomic

import java.io.File
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** JVM tests for the waveform peaks core (accumulator, compute loop, disk cache) with a fake decoder. */
class PeaksTest {
    private val CHUNK = PeaksCompute.CHUNK_FRAMES

    @get:Rule val folder = TemporaryFolder()

    private class FakeSource(
        val totalFrames: Int,
        override val sampleRate: Int = 44100,
        override val channels: Int = 2,
        val failAfterFrames: Int = -1,
        val onRead: () -> Unit = {},
        val sample: (Int) -> Float = { 0.5f },
    ) : PcmSource {
        override val durationUs = totalFrames * 1_000_000L / sampleRate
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

    private fun run(src: FakeSource, count: Int = 160, job: PeaksJob = PeaksJob(), budget: Long = 20_000, now: () -> Long = PeaksCompute.MONOTONIC_MS) =
        PeaksCompute.run({ src }, count, job, budget, now)

    private fun unsigned(b: Byte) = b.toInt() and 0xFF

    private fun st(f: File) = PeaksCache.stamp(f)!!

    // Waveform round 8, item 5. The decoder of the peaks pass reads the file once, in order, and never seeks: the
    // index of what it fed its codec (12 bytes a sample, a hash of every byte) is for the transport's decoder,
    // which asks for it. This one is not asked.
    @Test fun thePeaksDecoderKeepsNoCheckpoints() {
        val src = FakeSource(2_000_000)
        assertNull(run(src).code)
        assertTrue(src.closed)
        assertFalse(src.hasCheckpoints)
    }

    @Test fun spikeLandsInExpectedBucketAndBlocksStayBounded() {
        val total = 10_600_000
        val spike = 7_000_000
        val src = FakeSource(total, sample = { if (it == spike) 1f else 0.01f })
        val out = run(src)
        assertNull(out.code)
        val p = out.peaks!!
        assertEquals(160, p.size)
        val expected = (spike.toLong() * 160 / total).toInt()
        assertEquals(255, unsigned(p[expected]))
        for (i in p.indices) if (i != expected) assertTrue("bucket $i", unsigned(p[i]) < 255)
        assertEquals(total * 1000L / 44100, out.durationMs)
        assertTrue(src.closed)

        val acc = PeakAccumulator()
        val buf = FloatArray(4096 * 2) { 0.2f }
        var left = total
        while (left > 0) { val n = minOf(4096, left); acc.add(buf, n, 2); left -= n }
        assertNotNull(acc.finish(160))
        assertTrue(acc.blockCount <= 4096)
        assertTrue(Integer.bitCount(acc.blockFrames) == 1)
        assertTrue(acc.blockFrames > 256)
    }

    @Test fun shortSourceGivesCountBytesAndLoudestIs255() {
        val src = FakeSource(1000, sample = { if (it < 500) 0.25f else 0.5f })  // 4 blocks of 256, fewer than 160 buckets
        val out = run(src)
        assertNull(out.code)
        val p = out.peaks!!
        assertEquals(160, p.size)
        assertEquals(255, p.maxOf { unsigned(it) })
        assertEquals(255, unsigned(p[159]))
        assertEquals(128, unsigned(p[0]))
    }

    @Test fun noFramesIsUnreadable() {
        val src = FakeSource(0)
        val out = run(src)
        assertEquals("unreadable", out.code)
        assertNull(out.peaks)
        assertTrue(src.closed)
    }

    @Test fun cancelFromReadStopsAndClosesSource() {
        val job = PeaksJob()
        var reads = 0
        val src = FakeSource(10_000_000, onRead = { if (++reads == 3) job.cancel() })
        val out = run(src, job = job)
        assertEquals("cancelled", out.code)
        assertEquals(3, reads)
        assertTrue(src.closed)
    }

    @Test fun budgetExceededIsTimeout() {
        var t = 0L
        val src = FakeSource(10_000_000)
        // 3 s of work per clock reading: 7 chunks pass 20 s
        val out = run(src, budget = 20_000, now = { t += 3_000; t })
        assertEquals("timeout", out.code)
        assertTrue(src.closed)
    }

    @Test fun aSuspendedAppDoesNotTimeOut() {
        // the clock jumps an hour (frozen process, device asleep) during two reads: that is not work
        var t = 0L
        var reads = 0
        val src = FakeSource(CHUNK * 40, onRead = { if (++reads == 3 || reads == 20) t += 3_600_000 })
        val out = run(src, budget = 20_000, now = { t })
        assertNull(out.code)
        assertEquals(CHUNK * 40 * 1000L / 44100, out.durationMs)
    }

    @Test fun aBackwardsClockJumpDoesNotTimeOut() {
        var t = 1_000_000L
        val src = FakeSource(CHUNK * 10, onRead = { t -= 5_000_000 })
        assertNull(run(src, budget = 20_000, now = { t }).code)
    }

    @Test fun nonFiniteSamplesAreSilenceNotTheLoudest() {
        // a float WAV can hold inf and NaN: they must not become the "top" every other bucket is scaled by
        val src = FakeSource(
            1_000_000,
            sample = {
                when (it % 1000) {
                    0 -> Float.POSITIVE_INFINITY
                    1 -> Float.NEGATIVE_INFINITY
                    2 -> Float.NaN
                    else -> 0.5f
                }
            },
        )
        val out = run(src)
        assertNull(out.code)
        assertEquals(160, out.peaks!!.count { unsigned(it) == 255 })
        val acc = PeakAccumulator()
        acc.add(floatArrayOf(Float.POSITIVE_INFINITY, Float.NaN, 0.25f, -0.25f), 2, 2)
        assertEquals(255, unsigned(acc.finish(16)!![0]))
        // all non-finite: silence, not a crash
        val only = PeakAccumulator()
        only.add(floatArrayOf(Float.POSITIVE_INFINITY, Float.NaN), 1, 2)
        assertTrue(only.finish(16)!!.all { it == 0.toByte() })
    }

    @Test fun throwingSourceIsUnreadableAndClosed() {
        val src = FakeSource(10_000_000, failAfterFrames = 4096)
        val out = run(src)
        assertEquals("unreadable", out.code)
        assertTrue(src.closed)
    }

    @Test fun throwingOpenIsUnreadable() {
        val out = PeaksCompute.run({ throw IOException("nope") }, 160, PeaksJob())
        assertEquals("unreadable", out.code)
    }

    @Test fun cacheRoundTripAndInvalidation() {
        val dir = folder.newFolder("peaks")
        val src = folder.newFile("song.mp3").also { it.writeText("audio bytes") }
        val peaks = ByteArray(160) { it.toByte() }
        assertTrue(PeaksCache.write(dir, src, st(src), peaks, 123_456L, PeaksJob()))
        assertEquals(1, dir.listFiles()!!.size)  // no leftover .tmp
        val hit = PeaksCache.read(dir, src, 160)!!
        assertTrue(peaks.contentEquals(hit.first))
        assertEquals(123_456L, hit.second)

        assertNull(PeaksCache.read(dir, src, 80))  // count mismatch

        val mtime = src.lastModified()
        assertTrue(src.setLastModified(mtime + 5000))
        assertNull(PeaksCache.read(dir, src, 160))  // mtime changed
        assertTrue(src.setLastModified(mtime))
        assertNotNull(PeaksCache.read(dir, src, 160))

        src.appendText("more")
        assertTrue(src.setLastModified(mtime))
        assertNull(PeaksCache.read(dir, src, 160))  // size changed

        assertTrue(PeaksCache.write(dir, src, st(src), peaks, 1L, PeaksJob()))  // re-analysis overwrites the one entry
        assertEquals(1, dir.listFiles()!!.size)
        assertEquals(1L, PeaksCache.read(dir, src, 160)!!.second)
    }

    @Test fun writeSkippedWhenSourceGoneOrJobCancelled() {
        val dir = folder.newFolder("peaks")
        val src = folder.newFile("song.mp3").also { it.writeText("x") }
        val cancelled = PeaksJob().also { it.cancel() }
        assertFalse(PeaksCache.write(dir, src, st(src), ByteArray(160), 1L, cancelled))
        val stamp = st(src)
        assertTrue(src.delete())
        assertFalse(PeaksCache.write(dir, src, stamp, ByteArray(160), 1L, PeaksJob()))
        assertEquals(0, dir.listFiles()!!.size)
    }

    @Test fun dropRemovesTheFile() {
        val dir = folder.newFolder("peaks")
        val src = folder.newFile("song.mp3").also { it.writeText("x") }
        assertTrue(PeaksCache.write(dir, src, st(src), ByteArray(160), 1L, PeaksJob()))
        assertTrue(PeaksCache.file(dir, src.canonicalPath).exists())
        PeaksCache.drop(dir, src.canonicalPath)
        assertFalse(PeaksCache.file(dir, src.canonicalPath).exists())
        assertNull(PeaksCache.read(dir, src, 160))
        PeaksCache.drop(dir, src.canonicalPath)  // dropping twice is harmless
    }

    @Test fun writeRefusedWhenTheSourceChangedWhileDecoding() {
        val dir = folder.newFolder("peaks")
        val src = folder.newFile("song.mp3").also { it.writeText("old bytes") }
        val before = st(src)  // taken before the decode
        src.writeText("new, longer bytes")  // replaced while it ran
        assertFalse(PeaksCache.write(dir, src, before, ByteArray(160), 1L, PeaksJob()))
        assertEquals(0, dir.listFiles()!!.size)
        // the entry is stamped with the pre-decode stamp, so a later read of the new file cannot hit it
        assertTrue(PeaksCache.write(dir, src, st(src), ByteArray(160), 1L, PeaksJob()))
        assertNotNull(PeaksCache.read(dir, src, 160))
    }

    @Test fun deleteSourceRemovesFileAndEntryAndBlocksALateWrite() {
        val dir = folder.newFolder("peaks")
        val src = folder.newFile("song.mp3").also { it.writeText("x") }
        val stamp = st(src)
        assertTrue(PeaksCache.write(dir, src, stamp, ByteArray(160), 1L, PeaksJob()))
        assertTrue(PeaksCache.deleteSource(dir, src))
        assertFalse(src.exists())
        assertEquals(0, dir.listFiles()!!.size)
        // a decode that finished just after the delete: no orphan
        assertFalse(PeaksCache.write(dir, src, stamp, ByteArray(160), 1L, PeaksJob()))
        assertEquals(0, dir.listFiles()!!.size)
    }

    @Test fun negativeMarkHoldsForTheSameStampOnly() {
        val n = PeaksNegatives(cap = 2, elapsedMs = { 0L })
        val a = PeaksCache.Stamp(100, 5)
        assertFalse(n.has("/mr/a.mp3", a))
        n.mark("/mr/a.mp3", a)
        assertTrue(n.has("/mr/a.mp3", a))
        assertFalse(n.has("/mr/a.mp3", PeaksCache.Stamp(100, 6)))  // replaced file: try again
        assertFalse(n.has("/mr/b.mp3", a))
        n.mark("/mr/b.mp3", a)
        n.mark("/mr/c.mp3", a)  // cap 2: the least recently used goes
        assertFalse(n.has("/mr/a.mp3", a))
        assertTrue(n.has("/mr/c.mp3", a))
    }

    @Test fun negativeMarkExpiresAfterItsTtl() {
        var t = 0L
        val n = PeaksNegatives(cap = 4, ttlMs = 300_000, elapsedMs = { t })
        val a = PeaksCache.Stamp(100, 5)
        n.mark("/mr/a.mp3", a)
        t = 299_999
        assertTrue(n.has("/mr/a.mp3", a))
        t = 300_000
        assertFalse(n.has("/mr/a.mp3", a))  // asked again after a few minutes: a fresh try
        assertFalse(n.has("/mr/a.mp3", a))
    }

    /**
     * A device has two monotonic clocks: one stops while it sleeps (System.nanoTime, the work budget's), one keeps
     * counting (elapsedRealtime). The TTL ran on the first, so a phone locked for two hours still held its marks.
     */
    @Test fun negativeMarkExpiresWhileTheDeviceSleepsButTheBudgetDoesNotRun() {
        var awake = 0L
        var elapsed = 0L
        fun work(ms: Long) { awake += ms; elapsed += ms }
        fun sleep(ms: Long) { elapsed += ms }
        val n = PeaksNegatives(ttlMs = 300_000, elapsedMs = { elapsed })
        val a = PeaksCache.Stamp(100, 5)
        n.mark("/mr/a.mp3", a)
        work(1_000)
        assertTrue(n.has("/mr/a.mp3", a))
        sleep(2 * 3_600_000L)
        assertEquals(1_000, awake)  // the budget clock saw one second
        assertFalse("a mark must not outlive its TTL of real time", n.has("/mr/a.mp3", a))

        // the same sleep between two reads does not eat the work budget
        var reads = 0
        val o = run(FakeSource(CHUNK * 4, onRead = { if (++reads == 2) sleep(2 * 3_600_000L) else work(10) }),
            budget = 1_000, now = { awake })
        assertNull(o.code)
    }

    @Test fun successReplySaysThePeaksAreComplete() {
        val r = peaksReply(ByteArray(160), 5_000, cached = false)
        assertEquals(true, r["complete"])
        assertEquals(5_000L, r["durationMs"])
        assertEquals(false, r["cached"])
        assertEquals(160, (r["peaks"] as ByteArray).size)
        // never a partial result to mark: a read error mid-file is `unreadable`
        val o = run(FakeSource(CHUNK * 4, failAfterFrames = CHUNK * 2))
        assertEquals("unreadable", o.code)
        assertNull(o.peaks)
    }

    @Test fun accumulatorGivesTheSameBucketsForAnyChunking() {
        val total = 300_007  // not a multiple of the block or chunk size
        val signal = FloatArray(total * 2) { ((it * 7919) % 1000) / 1000f * (if (it % 3 == 0) -1f else 1f) }
        fun peaksWith(chunk: Int): ByteArray {
            val acc = PeakAccumulator()
            var f = 0
            while (f < total) {
                val n = minOf(chunk, total - f)
                acc.add(signal.copyOfRange(f * 2, (f + n) * 2), n, 2)
                f += n
            }
            return acc.finish(160)!!
        }
        val whole = peaksWith(total)
        for (chunk in listOf(1, 100, 255, 256, 257, 4096, 70_001)) {
            assertTrue("chunk $chunk", whole.contentEquals(peaksWith(chunk)))
        }
        // reference: max-abs per frame range, straight from the signal at the final block size
        val acc = PeakAccumulator().also { it.add(signal, total, 2) }
        val bf = acc.blockFrames
        val blocks = (total + bf - 1) / bf
        val ref = FloatArray(blocks) { b ->
            var m = 0f
            for (i in b * bf * 2 until minOf((b + 1) * bf, total) * 2) m = maxOf(m, Math.abs(signal[i]))
            m
        }
        val out = acc.finish(160)!!
        for (i in 0 until 160) {
            val from = (i.toLong() * blocks / 160).toInt()
            val to = maxOf(((i + 1).toLong() * blocks / 160).toInt(), from + 1)
            val m = (from until to).maxOf { ref[it] }
            val top = ref.max()
            assertEquals("bucket $i", Math.round(m / top * 255f), unsigned(out[i]))
        }
    }
}
