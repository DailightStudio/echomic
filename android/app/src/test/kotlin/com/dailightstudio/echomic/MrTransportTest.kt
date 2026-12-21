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
        // An audio block stores its tail (flush point - 40) right after a load/seek, before the
        // producer reads freeFrames() again.
        val handoverLag: Int = 0,
    ) : MrNative {
        @Volatile var pushed = 0
        @Volatile var consumed = 0  // frames the "audio thread" freed (a tail store)
        @Volatile var st = 0
        @Volatile var freeCalls = 0
        @Volatile var loaded = 0
        override fun load(fileRate: Int, durationMs: Long): Int {
            log += "load($fileRate,$durationMs)"
            pushed = 0
            consumed = -handoverLag
            loaded++
            return loadRc
        }
        override fun unload() { log += "unload" }
        override fun setPlaying(on: Boolean) { log += "play($on)" }
        override fun setVolume(v: Float) {}
        override fun beginSeek(ms: Long) { log += "beginSeek($ms)"; pushed = 0; consumed = -handoverLag }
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
        override fun endCount() = 0
    }

    private inner class FakeSource(
        val name: String,
        val totalFrames: Int,
        override val sampleRate: Int = 44100,
        val failAt: Int = -1,
        val gate: CountDownLatch? = null,  // read() blocks until released (a stalled decoder)
        val claimedFrames: Int = -1,  // what the container says; the decoder gives [totalFrames]
    ) : PcmSource {
        override val channels = 2
        override val durationUs = (if (claimedFrames >= 0) claimedFrames else totalFrames) * 1_000_000L / sampleRate
        @Volatile var pos = 0
        @Volatile var closed = false
        override fun read(dst: FloatArray): Int {
            gate?.await(10, TimeUnit.SECONDS)
            if (failAt in 0..pos) throw java.io.IOException("boom")
            val n = minOf(dst.size / 2, totalFrames - pos).coerceAtLeast(0)
            pos += n
            return n
        }

        // Like AOSP's MP3 extractor: the time is mapped onto the bytes in a straight line from the length the
        // container claims. So a time below the claim always lands on audio, however little the file holds.
        override fun seekTo(us: Long) {
            log += "seekTo($us)"
            pos = (us * totalFrames / durationUs).coerceIn(0L, totalFrames.toLong()).toInt()
        }
        override fun close() { closed = true; log += "close($name)" }
    }

    private val errors = Collections.synchronizedList(mutableListOf<String>())
    private val durations = Collections.synchronizedList(mutableListOf<Long>())
    private val transports = mutableListOf<MrTransport>()

    private fun make(nat: FakeNative, sources: Map<String, () -> PcmSource>): MrTransport =
        MrTransport(
            nat,
            { path -> sources[path]?.invoke() ?: throw java.io.IOException("no such file") },
            nat.capacity,
            onDuration = { durations += it },
        ) {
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

    // Round 5, finding 1. Xing-style: the container says 52.2 s, the file holds 26.1 s. A seek lands where the
    // container's length puts it, so no seek can find the real end (the search for it answered 52 s on Android).
    // The load answers with the container's length and decodes nothing for it; the length is what was decoded.
    @Test fun overstatedLengthIsProvisionalAtLoadAndCorrectedAtTheEnd() {
        val real = 26_122 * 44100 / 1000
        val nat = FakeNative(capacity = 1 shl 21)
        val src = FakeSource("a", real, claimedFrames = real * 2)
        val t = make(nat, mapOf("a" to { src }))
        val r = load(t, "a")
        assertNull(r.error)
        assertEquals(real * 2 * 1000L / 44100, r.durationMs)
        assertTrue("load(44100,${r.durationMs})" in log)
        waitFor("end") { "end" in log }
        assertFalse(log.toString(), log.any { it.startsWith("seekTo") })  // nothing was probed
        assertEquals(real, nat.pushed)
        assertEquals(real * 1000L / 44100, t.durationMs)
        assertEquals(listOf(real * 1000L / 44100), durations.toList())
        // The seek clamp is that length now.
        t.seek(40_000)
        waitFor("clamp") { "beginSeek(${real * 1000L / 44100})" in log }
    }

    // Finding 2: the container says 58 s, the file holds 66 s. Nothing stops at the container's length.
    @Test fun understatedLengthPlaysToTheRealEndAndIsCorrected() {
        val nat = FakeNative(capacity = 1 shl 22)
        val src = FakeSource("a", 66 * 44100, claimedFrames = 58 * 44100)
        val t = make(nat, mapOf("a" to { src }))
        assertEquals(58_000L, load(t, "a").durationMs)
        waitFor("end") { "end" in log }
        assertEquals(66 * 44100, nat.pushed)
        assertEquals(66_000L, t.durationMs)
        assertEquals(listOf(66_000L), durations.toList())
        t.seek(70_000)
        waitFor("clamp") { "beginSeek(66000)" in log }
    }

    // The peaks pass decodes the whole file too, and usually gets to the end first.
    @Test fun theLengthThePeaksPassCountedReplacesTheContainerLength() {
        val nat = FakeNative(capacity = 8192)  // a full ring: the decoder is nowhere near the end
        val src = FakeSource("a", 66 * 44100, claimedFrames = 58 * 44100)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        t.setDuration("b", 99_000)  // another file's (its peaks came in after the next load): ignored
        t.seek(70_000)
        waitFor("clamp") { "beginSeek(58000)" in log }
        assertEquals(58_000L, t.durationMs)
        t.setDuration("a", 66_000)
        t.seek(70_000)
        waitFor("clamp") { "beginSeek(66000)" in log }
        assertEquals(66_000L, t.durationMs)
        assertTrue(durations.isEmpty())  // told, not found: nothing to tell back
    }

    @Test fun theEndDoesNotReportALengthAgainOnceThePeaksPassGaveIt() {
        val gate = CountDownLatch(1)
        val src = FakeSource("a", 44100, claimedFrames = 88200, gate = gate)
        val t = make(FakeNative(), mapOf("a" to { src }))
        assertEquals(2000L, load(t, "a").durationMs)  // the thread is now stuck in its first read
        t.setDuration("a", 1000)
        gate.countDown()
        waitFor("end") { "end" in log }
        assertEquals(1000L, t.durationMs)
        assertTrue(durations.isEmpty())
    }

    // After a seek the decoder is where the container's length says the time is, so frames counted from there
    // do not add up to a length. Only a decode from the start does.
    @Test fun onlyADecodeFromTheStartGivesTheLength() {
        val real = 10 * 44100
        val gate = CountDownLatch(1)
        val src = FakeSource("a", real, claimedFrames = 2 * real, gate = gate)
        val t = make(FakeNative(capacity = 1 shl 20), mapOf("a" to { src }))
        assertEquals(20_000L, load(t, "a").durationMs)
        t.seek(19_000)  // served after the first chunk: lands at 9.5 s of the audio, half a second before its end
        gate.countDown()
        waitFor("end") { "end" in log }
        assertEquals(20_000L, t.durationMs)
        assertTrue(durations.isEmpty())
        t.seek(0)
        waitFor("end again") { log.count { it == "end" } == 2 }
        assertEquals(10_000L, t.durationMs)
        assertEquals(listOf(10_000L), durations.toList())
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
        nat.st = MrTransport.STATE_PLAYING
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

    // A handover that arrives while the previous one's guard is still armed (no block has stored a tail
    // since) must not loosen it: the content of the full ring is still "in flight" for the old block.
    private fun fullRingPlaying(): Triple<FakeNative, MrTransport, Map<String, () -> PcmSource>> {
        val nat = FakeNative(running = true)
        nat.st = MrTransport.STATE_PLAYING
        val sources = mapOf<String, () -> PcmSource>(
            "a" to { FakeSource("a", 2_000_000) },
            "b" to { FakeSource("b", 2_000_000) },
        )
        val t = make(nat, sources)
        load(t, "a")
        val cap = nat.capacity - MrTransport.SEEK_RESERVE_FRAMES
        waitFor("guarded prefill") { nat.pushed > cap - MrTransport.CHUNK_FRAMES }
        nat.consumed = 1  // a block stored its tail: guard released
        waitFor("full ring") { nat.freeFrames() < MrTransport.CHUNK_FRAMES }
        return Triple(nat, t, sources)
    }

    @Test fun secondSeekWhileGuardArmedKeepsTheGuard() {
        val (nat, t, _) = fullRingPlaying()
        t.seek(2000)
        t.seek(3000)
        waitFor("beginSeek 3000") { "beginSeek(3000)" in log }
        Thread.sleep(150)
        assertEquals(0, nat.pushed)
        nat.consumed = 1
        waitFor("push after block") { nat.pushed > 0 }
    }

    @Test fun seekAfterLoadWhileGuardArmedKeepsTheGuard() {
        val (nat, t, _) = fullRingPlaying()
        assertNull(load(t, "b").error)
        t.seek(3000)
        waitFor("beginSeek 3000") { "beginSeek(3000)" in log }
        Thread.sleep(150)
        assertEquals(0, nat.pushed)
    }

    @Test fun loadAfterSeekWhileGuardArmedKeepsTheGuard() {
        val (nat, t, _) = fullRingPlaying()
        t.seek(2000)
        waitFor("beginSeek 2000") { "beginSeek(2000)" in log }
        val loads = nat.loaded
        assertNull(load(t, "b").error)
        assertEquals(loads + 1, nat.loaded)
        Thread.sleep(150)
        assertEquals(0, nat.pushed)
    }

    @Test fun staleThreadNeverTouchesTheNextOwner() {
        val natA = FakeNative()
        val gate = CountDownLatch(1)
        val a = FakeSource("a", 100000, gate = gate)
        val tA = make(natA, mapOf("a" to { a }))
        load(tA, "a")  // A's thread is now stuck inside read()
        tA.shutdown(joinMs = 50)  // gives up waiting: A is revoked (and unloaded by shutdown itself)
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
        assertEquals(log.toString(), 1, log.count { it == "unload" })
        assertTrue(log.toString(), log.indexOf("unload") < log.indexOfLast { it.startsWith("load") })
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

    // Finding 2: the revoked thread can no longer unload, so shutdown must (else the native side
    // stays loaded with no producer: the next open reads "paused" and play is silent).
    @Test fun shutdownThatGivesUpWaitingUnloadsTheNativeSide() {
        val nat = FakeNative()
        val gate = CountDownLatch(1)
        val a = FakeSource("a", 100000, gate = gate)
        val t = make(nat, mapOf("a" to { a }))
        load(t, "a")  // the thread is now stuck inside read()
        t.shutdown(joinMs = 50)
        assertEquals(log.toString(), listOf("play(false)", "unload"), log.takeLast(2))
        assertEquals(0L, t.durationMs)
        val logSize = log.size
        gate.countDown()
        waitFor("thread done") { a.closed }
        Thread.sleep(50)
        assertEquals(log.toString(), listOf("close(a)"), log.drop(logSize))
        assertEquals(0, nat.pushed)
        assertTrue(errors.isEmpty())
    }

    // Finding 3: an audio block stored its tail between the handover and the producer's next
    // freeFrames(). Paused, the tail never moves again: the guard must not wait for a second store.
    @Test fun tailStoredRightAfterTheHandoverReleasesTheGuard() {
        val nat = FakeNative(running = true, handoverLag = 40)
        nat.st = 1  // paused
        val src = FakeSource("a", 2_000_000)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        waitFor("whole ring filled") { nat.freeFrames() < MrTransport.CHUNK_FRAMES }
        Thread.sleep(50)
        val calls = nat.freeCalls
        Thread.sleep(300)
        assertTrue("polled ${nat.freeCalls - calls} times while paused", nat.freeCalls - calls <= 2)
    }

    // Finding 3: a guard that is still armed while paused must not keep the thread polling.
    @Test fun armedGuardSleepsLongWhilePausedAndClearsOncePlaying() {
        val nat = FakeNative(running = true)
        nat.st = 1  // paused
        val src = FakeSource("a", 2_000_000)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        val cap = nat.capacity - MrTransport.SEEK_RESERVE_FRAMES
        waitFor("guarded prefill") { nat.pushed > cap - MrTransport.CHUNK_FRAMES }
        Thread.sleep(50)
        val calls = nat.freeCalls
        Thread.sleep(300)
        assertTrue("polled ${nat.freeCalls - calls} times while paused", nat.freeCalls - calls <= 2)
        assertTrue("pushed ${nat.pushed} > $cap", nat.pushed <= cap)
        nat.st = MrTransport.STATE_PLAYING
        nat.consumed = 1  // the first block after play stores a tail
        t.wake()
        val end = System.nanoTime() + (MrTransport.IDLE_MS / 2) * 1_000_000L
        while (nat.pushed <= cap && System.nanoTime() < end) Thread.sleep(5)
        assertTrue("reserve not filled after play", nat.pushed > cap)
    }

    // Finding 5: another transport took the native player over; this one's thread exits. Commands
    // sent afterwards must be answered, not parked in a queue nobody reads.
    @Test fun supersededThreadThatExitedStillAnswersCommands() {
        val nat = FakeNative(capacity = 8192)
        nat.st = MrTransport.STATE_PLAYING  // full ring: the thread looks at its generation every 20 ms
        val a = FakeSource("a", 100000)
        val tA = make(nat, mapOf("a" to { a }))
        load(tA, "a")
        val tB = make(nat, mapOf("b" to { FakeSource("b", 100000) }))
        assertNull(load(tB, "b").error)
        waitFor("a thread done") { a.closed }
        Thread.sleep(50)  // past the thread's last look at its queue
        assertEquals("closed", load(tA, "a").error)
        val latch = CountDownLatch(1)
        tA.unload { latch.countDown() }
        assertTrue(latch.await(5, TimeUnit.SECONDS))
        assertEquals(0L, tA.durationMs)
        assertFalse(log.toString(), "unload" in log)
    }

    // Finding 5, the thread was idle (end of file) when it was superseded: the command that wakes it
    // is answered "closed" and touches neither a decoder nor the new owner.
    @Test fun supersededIdleThreadAnswersTheCommandThatWakesIt() {
        val nat = FakeNative()
        var opened = 0
        val tA = make(nat, mapOf("a" to { opened++; FakeSource("a", 5000) }))
        load(tA, "a")
        waitFor("a end") { "end" in log }
        val tB = make(nat, mapOf("b" to { FakeSource("b", 5000) }))
        assertNull(load(tB, "b").error)
        waitFor("b end") { log.count { it == "end" } == 2 }
        val logSize = log.size
        assertEquals("closed", load(tA, "a").error)
        assertEquals("closed", load(tA, "a").error)
        assertEquals(1, opened)
        assertEquals(log.toString(), listOf("close(a)"), log.drop(logSize))
    }
}
