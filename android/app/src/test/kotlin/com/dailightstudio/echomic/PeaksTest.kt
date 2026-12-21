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
        override fun close() { closed = true }
    }

    private fun run(src: FakeSource, count: Int = 160, job: PeaksJob = PeaksJob(), budget: Long = 20_000, now: () -> Long = System::currentTimeMillis) =
        PeaksCompute.run({ src }, count, job, budget, now)

    private fun unsigned(b: Byte) = b.toInt() and 0xFF

    private fun st(f: File) = PeaksCache.stamp(f)!!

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
        val out = run(src, budget = 20_000, now = { t += 15_000; t })
        assertEquals("timeout", out.code)
        assertTrue(src.closed)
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
        val n = PeaksNegatives(cap = 2)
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
