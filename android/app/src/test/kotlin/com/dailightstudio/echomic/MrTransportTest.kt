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

    private inner class FakeNative(
        var capacity: Int = 1 shl 17,
        var loadRc: Int = 0,
        @Volatile var running: Boolean = false,  // true arms the seek guard
    ) : MrNative {
        @Volatile var pushed = 0
        @Volatile var consumed = 0  // frames the "audio thread" freed (a tail store)
        @Volatile var st = 0
        @Volatile var freeCalls = 0
        @Volatile var loaded = 0
        override fun load(fileRate: Int, durationMs: Long): Int {
            log += "load($fileRate,$durationMs)"
            pushed = 0
            consumed = 0
            loaded++
            return loadRc
        }
        override fun unload() { log += "unload" }
        override fun setPlaying(on: Boolean) { log += "play($on)" }
        override fun setVolume(v: Float) {}
        override fun beginSeek(ms: Long) { log += "beginSeek($ms)"; pushed = 0; consumed = 0 }
        override fun freeFrames(): Int { freeCalls++; return capacity - pushed + consumed }
        override fun isRunning() = running
        override fun push(buf: ByteBuffer, frames: Int, ch: Int): Int {
            check(buf.isDirect && ch == 2)
            val n = minOf(frames, freeFrames())
            pushed += n
            return n
        }
        override fun markEnd() { log += "end" }
        override fun positionMs() = 0L
        override fun state() = st
    }

    private inner class FakeSource(
        val name: String,
        val totalFrames: Int,
        override val sampleRate: Int = 44100,
        val failAt: Int = -1,
        val gate: CountDownLatch? = null,  // read() blocks until released (a stalled decoder)
    ) : PcmSource {
        override val channels = 2
        override val durationUs = totalFrames * 1_000_000L / sampleRate
        @Volatile var pos = 0
        @Volatile var closed = false
        override fun read(dst: FloatArray): Int {
            gate?.await(10, TimeUnit.SECONDS)
            if (failAt in 0..pos) throw java.io.IOException("boom")
            val n = minOf(dst.size / 2, totalFrames - pos)
            pos += n
            return n
        }
        override fun seekTo(us: Long) { log += "seekTo($us)"; pos = (us * sampleRate / 1_000_000L).toInt() }
        override fun close() { closed = true; log += "close($name)" }
    }

    private val errors = Collections.synchronizedList(mutableListOf<String>())
    private val transports = mutableListOf<MrTransport>()

    private fun make(nat: FakeNative, sources: Map<String, () -> PcmSource>): MrTransport =
        MrTransport(nat, { path -> sources[path]?.invoke() ?: throw java.io.IOException("no such file") }) {
            errors += it
        }.also { transports += it }

    @After fun tearDown() { transports.forEach { it.shutdown() } }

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

    @Test fun decoderErrorClosesSourceUnloadsAndIgnoresLaterSeeks() {
        val nat = FakeNative()
        val a = FakeSource("a", 100000, failAt = 8000)
        val t = make(nat, mapOf("a" to { a }))
        load(t, "a")
        waitFor("error") { errors.isNotEmpty() }
        assertEquals(listOf("unreadable"), errors.toList())
        assertTrue(a.closed)
        assertTrue("play(false)" in log)
        assertTrue(log.toString(), log.lastIndexOf("unload") > log.indexOf("close(a)"))
        assertFalse("end" in log)
        assertEquals(0L, t.durationMs)
        // The errored codec is gone: a seek neither flushes it nor re-emits the error.
        val before = log.size
        t.seek(500)
        Thread.sleep(80)
        assertEquals(before, log.size)
        assertEquals(1, errors.size)
    }

    @Test fun pausedFullRingSleepsLongAndWakeResumes() {
        val nat = FakeNative(capacity = 8192)
        nat.st = 1  // paused
        val src = FakeSource("a", 100000)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        waitFor("prefill") { nat.pushed >= 8192 - MrTransport.CHUNK_FRAMES }
        Thread.sleep(50)
        val calls = nat.freeCalls
        Thread.sleep(300)
        assertTrue("polled ${nat.freeCalls - calls} times while idle", nat.freeCalls - calls <= 2)
        // The consumer freed space and play was pressed: wake runs the loop at once, not after IDLE_MS.
        val p = nat.pushed
        nat.consumed = 8192
        t.wake()
        val end = System.nanoTime() + (MrTransport.IDLE_MS / 2) * 1_000_000L
        while (nat.pushed == p && System.nanoTime() < end) Thread.sleep(5)
        assertTrue("no push after wake", nat.pushed > p)
        // A seek is served while idle too.
        t.seek(1000)
        waitFor("seek") { "beginSeek(1000)" in log }
    }

    @Test fun afterLoadAndSeekTheRingKeepsAReserveUntilABlockFinished() {
        val nat = FakeNative(running = true)
        val src = FakeSource("a", 2_000_000)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        val cap = nat.capacity - MrTransport.SEEK_RESERVE_FRAMES
        waitFor("guarded prefill") { nat.pushed > cap - MrTransport.CHUNK_FRAMES }
        Thread.sleep(60)
        assertTrue("pushed ${nat.pushed} > $cap", nat.pushed <= cap)
        nat.consumed = 1  // the audio thread stored a new tail: the guard is released
        waitFor("full ring") { nat.freeFrames() < MrTransport.CHUNK_FRAMES }
        // Seek while the ring is full: the old content is all "in flight", nothing may be written.
        t.seek(2000)
        waitFor("beginSeek") { "beginSeek(2000)" in log }
        Thread.sleep(80)
        assertEquals(0, nat.pushed)
        nat.consumed = 1
        waitFor("push after block") { nat.pushed > 0 }
    }

    @Test fun staleThreadNeverTouchesTheNextOwner() {
        val natA = FakeNative()
        val gate = CountDownLatch(1)
        val a = FakeSource("a", 100000, gate = gate)
        val tA = make(natA, mapOf("a" to { a }))
        load(tA, "a")  // A's thread is now stuck inside read()
        tA.shutdown(joinMs = 50)  // gives up waiting: A is revoked
        val b = FakeSource("b", 5000)
        val tB = make(natA, mapOf("b" to { b }))
        assertNull(load(tB, "b").error)
        waitFor("b end") { "end" in log }
        val logSize = log.size
        gate.countDown()
        waitFor("a thread done") { a.closed }
        Thread.sleep(50)
        assertEquals(5000, natA.pushed)
        assertEquals(1, log.count { it == "end" })
        assertFalse(log.toString(), "unload" in log)
        assertTrue(log.toString(), log.drop(logSize).none { it == "unload" || it == "end" || it.startsWith("load") })
        assertTrue(errors.isEmpty())
    }

    @Test fun loadIsRefusedWhenTheGuardSaysNoAndLeavesTheSongAlone() {
        val nat = FakeNative()
        val a = FakeSource("a", 100000)
        val t = make(nat, mapOf("a" to { a }, "b" to { FakeSource("b", 1000) }))
        load(t, "a")
        val latch = CountDownLatch(1)
        var res: MrTransport.LoadResult? = null
        t.load("b", 0, { false }) { res = it; latch.countDown() }
        assertTrue(latch.await(5, TimeUnit.SECONDS))
        assertEquals("recording", res!!.error)
        assertFalse(a.closed)
        assertFalse("unload" in log)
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
