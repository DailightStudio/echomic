package com.dailightstudio.echomic

import java.nio.ByteBuffer
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** JVM tests for the decode-thread command queue with a fake ring and a fake decoder. */
class MrTransportTest {
    private val log: MutableList<String> = Collections.synchronizedList(mutableListOf())

    private inner class FakeNative(var capacity: Int = 1 shl 17, var loadRc: Int = 0) : MrNative {
        @Volatile var pushed = 0
        @Volatile var loaded = 0
        override fun load(fileRate: Int, durationMs: Long): Int {
            log += "load($fileRate,$durationMs)"
            pushed = 0
            loaded++
            return loadRc
        }
        override fun unload() { log += "unload" }
        override fun setPlaying(on: Boolean) { log += "play($on)" }
        override fun setVolume(v: Float) {}
        override fun beginSeek(ms: Long) { log += "beginSeek($ms)"; pushed = 0 }
        override fun freeFrames() = capacity - pushed
        override fun push(buf: ByteBuffer, frames: Int, ch: Int): Int {
            check(buf.isDirect && ch == 2)
            val n = minOf(frames, freeFrames())
            pushed += n
            return n
        }
        override fun markEnd() { log += "end" }
        override fun positionMs() = 0L
        override fun state() = 0
    }

    private inner class FakeSource(
        val name: String,
        val totalFrames: Int,
        override val sampleRate: Int = 44100,
        val failAt: Int = -1,
    ) : PcmSource {
        override val channels = 2
        override val durationUs = totalFrames * 1_000_000L / sampleRate
        @Volatile var pos = 0
        @Volatile var closed = false
        override fun read(dst: FloatArray): Int {
            if (failAt in 0..pos) throw java.io.IOException("boom")
            val n = minOf(dst.size / 2, totalFrames - pos)
            pos += n
            return n
        }
        override fun seekTo(us: Long) { log += "seekTo($us)"; pos = (us * sampleRate / 1_000_000L).toInt() }
        override fun close() { closed = true; log += "close($name)" }
    }

    private val errors = Collections.synchronizedList(mutableListOf<String>())
    private var transport: MrTransport? = null

    private fun make(nat: FakeNative, sources: Map<String, () -> PcmSource>): MrTransport =
        MrTransport(nat, { path -> sources[path]?.invoke() ?: throw java.io.IOException("no such file") }) {
            errors += it
        }.also { transport = it }

    @After fun tearDown() { transport?.shutdown() }

    private fun load(t: MrTransport, path: String): MrTransport.LoadResult {
        val latch = CountDownLatch(1)
        var res: MrTransport.LoadResult? = null
        t.load(path, 0) { res = it; latch.countDown() }
        assertTrue(latch.await(5, TimeUnit.SECONDS))
        return res!!
    }

    private fun waitFor(what: String, cond: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000L
        while (!cond()) {
            if (System.nanoTime() > end) throw AssertionError("timeout: $what, log=$log")
            Thread.sleep(5)
        }
    }

    @Test fun loadDecodesWholeFileThenMarksEnd() {
        val nat = FakeNative()
        val src = FakeSource("a", 20000)
        val t = make(nat, mapOf("a" to { src }))
        val r = load(t, "a")
        assertNull(r.error)
        assertEquals(20000 * 1000L / 44100, r.durationMs)
        waitFor("end") { "end" in log }
        assertEquals(20000, nat.pushed)
        assertEquals(r.durationMs, t.durationMs)
    }

    @Test fun fullRingNeverBlocksAndResumesWhenSpaceFrees() {
        val nat = FakeNative(capacity = 8192)
        val src = FakeSource("a", 100000)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        waitFor("prefill") { nat.pushed >= 8192 - MrTransport.CHUNK_FRAMES }
        Thread.sleep(80)
        assertFalse("end" in log)
        // A seek is served while the ring is full (commands are not starved by the full ring).
        t.seek(1000)
        waitFor("seek") { "beginSeek(1000)" in log }
    }

    @Test fun secondLoadClosesOldDecoderBeforeNativeLoad() {
        val nat = FakeNative()
        val a = FakeSource("a", 100000)
        val b = FakeSource("b", 5000, sampleRate = 22050)
        val t = make(nat, mapOf("a" to { a }, "b" to { b }))
        load(t, "a")
        waitFor("a pushing") { nat.pushed > 0 }
        val r = load(t, "b")
        assertNull(r.error)
        assertEquals(22050, r.sampleRate)
        val iClose = log.indexOf("close(a)")
        val iLoadB = log.indexOf("load(22050,${5000 * 1000L / 22050})")
        assertTrue(log.toString(), iClose in 0 until iLoadB)
        assertTrue(a.closed)
        waitFor("b end") { log.count { it == "end" } >= 1 && b.pos == 5000 }
        assertEquals(5000, nat.pushed)
    }

    @Test fun seekSeeksDecoderThenNativeAndRewindsEnd() {
        val nat = FakeNative(capacity = 1 shl 20)
        val src = FakeSource("a", 44100 * 10)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        waitFor("end") { "end" in log }
        t.seek(2500)
        waitFor("beginSeek") { "beginSeek(2500)" in log }
        assertTrue(log.indexOf("seekTo(2500000)") < log.indexOf("beginSeek(2500)"))
        waitFor("end again") { log.count { it == "end" } == 2 }
        // Past the end clamps to the duration.
        t.seek(10_000_000)
        waitFor("clamp") { "beginSeek(10000)" in log }
    }

    @Test fun openFailureUnloadsOldSongAndReportsUnreadable() {
        val nat = FakeNative()
        val a = FakeSource("a", 100000)
        val t = make(nat, mapOf("a" to { a }))
        load(t, "a")
        val r = load(t, "missing")
        assertEquals("unreadable", r.error)
        assertTrue(a.closed)
        assertTrue(log.toString(), log.lastIndexOf("unload") > log.indexOf("close(a)"))
        assertEquals(0L, t.durationMs)
    }

    @Test fun unsupportedRateClosesNewDecoder() {
        val nat = FakeNative(loadRc = 1)
        val a = FakeSource("a", 1000)
        val t = make(nat, mapOf("a" to { a }))
        val r = load(t, "a")
        assertEquals("unsupportedRate", r.error)
        assertTrue(a.closed)
        assertFalse("end" in log)
    }

    @Test fun decoderErrorPausesAndReports() {
        val nat = FakeNative()
        val a = FakeSource("a", 100000, failAt = 8000)
        val t = make(nat, mapOf("a" to { a }))
        load(t, "a")
        waitFor("error") { errors.isNotEmpty() }
        assertEquals(listOf("unreadable"), errors.toList())
        assertTrue("play(false)" in log)
        assertFalse("end" in log)
    }

    @Test fun shutdownUnloadsAndRejectsLaterCommands() {
        val nat = FakeNative()
        val a = FakeSource("a", 100000)
        val t = make(nat, mapOf("a" to { a }))
        load(t, "a")
        t.shutdown()
        assertTrue(a.closed)
        assertEquals("unload", log.last())
        assertEquals("closed", load(t, "a").error)
    }
}
