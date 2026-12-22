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
        // The position is where the last seek put it plus the frames that were played since (see [play]); false:
        // it stays where the seek put it.
        val advances: Boolean = false,
    ) : MrNative {
        @Volatile var pushed = 0
        @Volatile var consumed = 0  // frames the "audio thread" freed (a tail store)
        @Volatile var st = 0
        @Volatile var freeCalls = 0
        @Volatile var loaded = 0
        @Volatile var pos = 0L     // what the player says its position is: where the last seek put it
        @Volatile var first = -1L  // the frame of the file the ring got first after the last load / seek
        @Volatile var ends = 0     // song ends the "audio thread" reached
        @Volatile var rate = 44100

        /** The "audio thread" plays what the ring holds: the frames are freed and the position moves on. */
        @Synchronized fun play() { consumed = pushed }

        @Synchronized override fun load(fileRate: Int, durationMs: Long): Int {
            log += "load($fileRate,$durationMs)"
            rate = fileRate
            pos = 0
            first = -1
            pushed = 0
            consumed = -handoverLag
            loaded++
            return loadRc
        }
        override fun unload() { log += "unload" }
        override fun setPlaying(on: Boolean) { log += "play($on)" }
        override fun setVolume(v: Float) {}
        @Synchronized override fun beginSeek(ms: Long) {
            pos = ms
            first = -1
            pushed = 0
            consumed = -handoverLag
            log += "beginSeek($ms)"
        }
        override fun freeFrames(): Int { freeCalls++; return capacity - pushed + consumed }
        override fun isRunning() = running
        @Synchronized override fun push(buf: ByteBuffer, frames: Int, ch: Int): Int {
            check(buf.isDirect && ch == 2)
            val n = minOf(frames, freeFrames())
            if (n > 0 && first < 0) first = buf.asFloatBuffer().get(0).toLong()
            pushed += n
            return n
        }
        override fun markEnd() { log += "end" }
        @Synchronized override fun positionMs() = if (advances) pos + consumed * 1000L / rate else pos
        override fun state() = st
        override fun endCount() = ends
    }

    private inner class FakeSource(
        val name: String,
        val totalFrames: Int,
        override val sampleRate: Int = 44100,
        val failAt: Int = -1,
        val gate: CountDownLatch? = null,  // read() blocks until released (a stalled decoder)
        val claimedFrames: Int = -1,  // what the container says; the decoder gives [totalFrames]
        val bytes: (Int) -> Int = { it * -1640531527 },  // what a sample of the file holds
    ) : PcmSource {
        override val channels = 2
        override val durationUs = (if (claimedFrames >= 0) claimedFrames else totalFrames) * 1_000_000L / sampleRate
        @Volatile var pos = 0
        @Volatile var closed = false
        @Volatile var reads = 0L  // frames read so far
        val inRead = CountDownLatch(1)  // the decode thread has entered read() (and, with a gate, is held there)

        // The file as an extractor sees it: samples of [AU] frames, each with bytes of its own.
        private inner class Extractor : SampleCursor {
            var au = 0  // the sample it is on
            private var basisUs = 0L
            private var basisAu = 0
            fun auTimeUs() = basisUs + (au - basisAu) * AU * 1_000_000L / sampleRate

            // Like AOSP's MP3 extractor: the time is mapped onto the bytes in a straight line from the length the
            // container claims (so a time below the claim always lands on audio, however little the file holds),
            // and the sample it lands on is given the time that was asked for.
            override fun seekTo(us: Long) {
                au = ((us * totalFrames / durationUs).coerceIn(0L, totalFrames.toLong()) / AU).toInt()
                basisUs = us
                basisAu = au
            }
            override fun timeUs() = if (au.toLong() * AU >= totalFrames) -1L else auTimeUs()
            override fun hash() = bytes(au)
            override fun advance() { au++ }
        }
        private val cursor = Extractor()  // the decoder's own
        private val probe = Extractor()   // the one it looks for a checkpoint with
        private var index: SampleIndex? = null
        @Volatile var kept = 0  // times it was asked to keep checkpoints

        override fun read(dst: FloatArray): Int {
            inRead.countDown()
            gate?.await(10, TimeUnit.SECONDS)
            if (failAt in 0..pos) throw java.io.IOException("boom")
            val n = minOf(dst.size / 2, totalFrames - pos).coerceAtLeast(0)
            for (i in 0 until n) dst[2 * i] = (pos + i).toFloat()  // the audio is its own frame number
            pos += n
            reads += n
            while (cursor.au.toLong() * AU < pos) {  // the samples that audio came from went to the codec
                index?.fed(cursor.hash(), cursor.auTimeUs())
                cursor.au++
            }
            return n
        }

        override fun seekTo(us: Long) {
            log += "seekTo($us)"
            cursor.seekTo(us)
            pos = (us * totalFrames / durationUs).coerceIn(0L, totalFrames.toLong()).toInt()
            if (us == 0L) index?.atStart() else index?.lost()
        }

        override fun keepCheckpoints() {
            kept++
            if (index == null) index = SampleIndex(lead = cursor.au)
        }

        override val hasCheckpoints: Boolean get() = index != null
        override val astray: Boolean get() = index?.astray == true

        // As PcmDecoder does it. The audio that follows is that of the sample the extractor is on, whatever the
        // index takes that sample for.
        override fun resumeAt(frame: Long, from: Long): Long {
            val at = index?.resume(probe, cursor, frame, sampleRate, from) ?: return -1
            if (at == SampleIndex.NOT_KNOWN) return -1
            if (at < 0) {
                seekTo(0)
                return 0
            }
            pos = cursor.au * AU + SampleIndex.warmFrames(sampleRate).toInt()
            return at
        }
        override fun close() { closed = true; log += "close($name)" }
    }

    /** The decode thread has stopped reading: the ring has no room for another chunk. */
    private fun full(nat: FakeNative) = nat.capacity - nat.pushed < MrTransport.CHUNK_FRAMES

    private companion object {
        const val AU = 1152  // frames in a sample of the fake file (an MP3 frame)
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

    private fun load(t: MrTransport, path: String, hintMs: Long = 0, decoded: Boolean = false): MrTransport.LoadResult {
        val latch = CountDownLatch(1)
        var res: MrTransport.LoadResult? = null
        t.load(path, hintMs, decoded = decoded) { res = it; latch.countDown() }
        assertTrue(latch.await(5, TimeUnit.SECONDS))
        return res!!
    }

    /** The log as it is now (the decode thread goes on writing to it). */
    private fun logged(): List<String> = synchronized(log) { log.toList() }

    private fun seeks() = logged().count { it.startsWith("beginSeek") }

    /** Waits for one more seek to be served than [before], then for audio: the frame of the file it starts at. */
    private fun landing(nat: FakeNative, before: Int): Long {
        waitFor("seek") { seeks() > before }
        waitFor("audio after the seek") { nat.first >= 0 }
        return nat.first
    }

    /** Seeks to [ms] and answers the frame of the file the ring gets first. */
    private fun seekLandsAt(t: MrTransport, nat: FakeNative, ms: Long): Long {
        val before = seeks()
        t.seek(ms)
        return landing(nat, before)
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
        assertFalse(log.toString(), logged().any { it.startsWith("seekTo") })  // nothing was probed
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

    // Round 6, item 1. The clamp was in decoded time, the extractor's seek in the container's: 52 s claimed, 26 s
    // held, a seek to 20 s put the decoder on 10 s (and the position then ran 6 s past the end).
    @Test fun afterTheCorrectionASeekLandsOnThatTimeOfAnOverstatedFile() {
        val sr = 44100
        val nat = FakeNative(capacity = 1 shl 21)
        val src = FakeSource("a", 26 * sr, claimedFrames = 52 * sr)
        val t = make(nat, mapOf("a" to { src }))
        assertEquals(52_000L, load(t, "a").durationMs)
        waitFor("end") { "end" in log }
        assertEquals(26_000L, t.durationMs)
        assertEquals(20L * sr, seekLandsAt(t, nat, 20_000))
        assertTrue(log.toString(), "beginSeek(20000)" in log)
        waitFor("end again") { logged().count { it == "end" } == 2 }
        assertEquals(6 * sr, nat.pushed)  // and plays the 6 s that are left, no more
    }

    // 58 s claimed, 66 s held: every time past 58 s was the end of the file for the extractor.
    @Test fun afterTheCorrectionTheAudioPastTheContainerLengthCanBeSeeked() {
        val sr = 44100
        val nat = FakeNative(capacity = 1 shl 22)
        val src = FakeSource("a", 66 * sr, claimedFrames = 58 * sr)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        waitFor("end") { "end" in log }
        assertEquals(62L * sr, seekLandsAt(t, nat, 62_000))
        waitFor("end again") { logged().count { it == "end" } == 2 }
        assertEquals(4 * sr, nat.pushed)
        assertEquals(10L * sr, seekLandsAt(t, nat, 10_000))
        // Both targets were behind the decoder (it was at the end), in a part of the file it had read: from a
        // checkpoint, found by what the file holds there. Never by the time the extractor gives a place.
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
        assertEquals(listOf(66_000L), durations.toList())
    }

    // Round 7, item 1. A seek by decoding read the file from the start for every target behind the decoder, and
    // the decoder is ahead of the position by what the ring holds (2.97 s): 10 minutes, the container 0.5 s off,
    // a seek to 9:00 read 539 s, a step of +1 s read 541 s again, -5 s 535 s; silent all the while.
    @Test fun aSeekByDecodingStartsFromACheckpointInWhatWasReadBefore() {
        val sr = 44100
        val nat = FakeNative()  // the real ring: the decoder runs 2.97 s ahead
        val src = FakeSource("a", 600 * sr, claimedFrames = 600 * sr + sr / 2)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 600_000, decoded = true)
        // The first pass: nothing was read yet, so this one decodes its way there.
        assertEquals(570L * sr, seekLandsAt(t, nat, 570_000))
        for (ms in listOf(540_000L, 541_000L, 536_000L, 60_000L, 540_000L)) {
            waitFor("a full ring") { full(nat) }
            val before = src.reads
            assertEquals(ms * sr / 1000, seekLandsAt(t, nat, ms))
            waitFor("a full ring") { full(nat) }
            val dropped = src.reads - before - nat.pushed
            assertTrue("the seek to $ms read and dropped $dropped frames", dropped < 6 * sr)
        }
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
        assertTrue(errors.isEmpty())
    }

    // A target in a part of the file that was not read yet has no checkpoint: forward from where the decoder is.
    @Test fun aSeekByDecodingPastWhatWasReadGoesOnFromWhereTheDecoderIs() {
        val sr = 44100
        val nat = FakeNative()
        val src = FakeSource("a", 600 * sr, claimedFrames = 600 * sr + sr / 2)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 600_000, decoded = true)
        assertEquals(300L * sr, seekLandsAt(t, nat, 300_000))
        waitFor("a full ring") { full(nat) }
        val before = src.reads
        assertEquals(400L * sr, seekLandsAt(t, nat, 400_000))
        waitFor("a full ring") { full(nat) }
        // The ring was full at 300 s: 100 s further (give or take the chunk the ring had no room for), none twice.
        assertTrue("${src.reads - before}", Math.abs(src.reads - before - 100L * sr) < MrTransport.CHUNK_FRAMES)
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
    }

    // A target ahead of the decoder is reached from where the decoder is.
    @Test fun aSeekByDecodingGoesForwardFromWhereTheDecoderIs() {
        val sr = 44100
        val nat = FakeNative(capacity = 8192)  // a full ring: the decoder stays near the start
        val src = FakeSource("a", 66 * sr, claimedFrames = 58 * sr)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 66_000, decoded = true)
        assertEquals(30L * sr, seekLandsAt(t, nat, 30_000))
        assertEquals(60L * sr, seekLandsAt(t, nat, 60_000))
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
        // Behind the decoder, and too near the start for a checkpoint to save anything: from 0.
        assertEquals(1L * sr, seekLandsAt(t, nat, 1_000))
        assertEquals(listOf("seekTo(0)"), logged().filter { it.startsWith("seekTo") })
    }

    // Round 8, item 1. Read to 543 s, back to 60 s, then 546 s: 3 s past what was read. The first probe aimed 2 s
    // before the target, past the last sample the index holds, which was read as "try earlier": eight tries
    // later the file was read from 0.
    @Test fun aTargetJustPastWhatWasReadStartsFromTheLastCheckpoint() {
        val sr = 44100
        val nat = FakeNative()
        val src = FakeSource("a", 600 * sr, claimedFrames = 600 * sr + sr / 2)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 600_000, decoded = true)
        assertEquals(540L * sr, seekLandsAt(t, nat, 540_000))
        waitFor("a full ring") { full(nat) }
        assertEquals(60L * sr, seekLandsAt(t, nat, 60_000))
        waitFor("a full ring") { full(nat) }
        val before = src.reads
        assertEquals(546L * sr, seekLandsAt(t, nat, 546_000))
        waitFor("a full ring") { full(nat) }
        val dropped = src.reads - before - nat.pushed
        assertTrue("the seek to 546 s read and dropped $dropped frames", dropped < 8 * sr)
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
    }

    // Item 1, the other half: a target ahead of the decoder with no checkpoint to be found before it (twenty
    // seconds of silence: more than the windows of round 9 reach) is reached from where the decoder is. It was
    // read from 0.
    @Test fun aSeekForwardThatFindsNoCheckpointGoesOnFromWhereTheDecoderIs() {
        val sr = 44100
        val nat = FakeNative()
        val silent = (280L * sr / AU).toInt()..(300L * sr / AU).toInt()
        val src = FakeSource(
            "a", 600 * sr, claimedFrames = 600 * sr + sr / 2,
            bytes = { if (it in silent) 7 else it * -1640531527 },
        )
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 600_000, decoded = true)
        assertEquals(300L * sr, seekLandsAt(t, nat, 300_000))
        waitFor("a full ring") { full(nat) }
        assertEquals(60L * sr, seekLandsAt(t, nat, 60_000))
        waitFor("a full ring") { full(nat) }
        val before = src.reads
        assertEquals(299L * sr, seekLandsAt(t, nat, 299_000))
        waitFor("a full ring") { full(nat) }
        // The ring was full at 60 s: 239 s further, none of it twice.
        assertTrue("${src.reads - before}", Math.abs(src.reads - before - 239L * sr) < MrTransport.CHUNK_FRAMES)
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
    }

    // Item 3. Read to 543 s, back to 60 s, then 550 s: past what was read by more than the window. The 487 s
    // from 63 s on were read again, though all but the last 7 had been read before.
    @Test fun aTargetPastWhatWasReadStartsFromTheLastCheckpoint() {
        val sr = 44100
        val nat = FakeNative()
        val src = FakeSource("a", 600 * sr, claimedFrames = 600 * sr + sr / 2)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 600_000, decoded = true)
        assertEquals(540L * sr, seekLandsAt(t, nat, 540_000))
        waitFor("a full ring") { full(nat) }
        assertEquals(60L * sr, seekLandsAt(t, nat, 60_000))
        waitFor("a full ring") { full(nat) }
        val before = src.reads
        assertEquals(550L * sr, seekLandsAt(t, nat, 550_000))
        waitFor("a full ring") { full(nat) }
        val dropped = src.reads - before - nat.pushed
        assertTrue("the seek to 550 s read and dropped $dropped frames", dropped < 12 * sr)
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
    }

    /** The ms of the [k]th seek (0-based) the player was given. */
    private fun seekMs(k: Int) = logged().filter { it.startsWith("beginSeek") }[k].removePrefix("beginSeek(").removeSuffix(")").toLong()

    /** The "audio thread" of a [FakeNative] that [FakeNative.advances]: plays what the ring holds, until stopped. */
    private fun playing(nat: FakeNative, t: MrTransport): AutoCloseable {
        val stop = java.util.concurrent.atomic.AtomicBoolean(false)
        val th = Thread {
            while (!stop.get()) {
                nat.play()
                t.wake()
                Thread.sleep(1)
            }
        }
        th.start()
        return AutoCloseable { stop.set(true); th.join() }
    }

    // Item 4. The same 200 s twice, byte for byte; the container says 148 s. Read to 153 s, then back to 120 s:
    // the probe lands in the second copy, on bytes the index knows from the first, and the checkpoint is taken.
    // What is checked: nothing in the bytes tells A+A from A until the file ends, 200 s before the length says so
    // (a whole-file copy: every sample that follows matches too), so that is where the seek is made again. By
    // then the player has moved on, and the seek is made to where it is, not to 120 s: the audio that follows
    // starts at the position the player says it is at (the same bytes as the 200 s before it, so no jump).
    @Test fun aCheckpointInAByteIdenticalCopyIsFoundOutAtTheEndAndTheSeekIsMadeAgain() {
        val sr = 44100
        val copy = 7656  // samples: 200 s
        val total = 2 * copy * AU
        val nat = FakeNative(advances = true)
        val src = FakeSource("a", total, claimedFrames = 6_533_120, bytes = { (it % copy) * -1640531527 })
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", total * 1000L / sr, decoded = true)
        assertEquals(150L * sr, seekLandsAt(t, nat, 150_000))
        waitFor("a full ring") { full(nat) }
        seekLandsAt(t, nat, 120_000)  // the audio of 320 s: nothing can tell yet
        waitFor("a full ring") { full(nat) }
        assertEquals(2, seeks())
        playing(nat, t).use {
            waitFor("the seek again") { seeks() == 3 }
            waitFor("end") { "end" in logged() }
        }
        val again = seekMs(2)
        assertTrue("the seek again was made to $again ms: the player was not at 120 s any more", again > 130_000)
        assertEquals(again * sr / 1000, nat.first)
        assertEquals((total - again * sr / 1000).toInt(), nat.pushed)
        assertEquals(1, logged().count { it == "end" })
        assertTrue(errors.isEmpty())
    }

    // Item 4, a copy that something else follows (A B A C, read to 63 s: A and the start of B): the samples after
    // the copy are not the ones the index has after the original. The seek is made again to where the player is
    // by then, 12 s of A later, not to 40 s.
    @Test fun aCheckpointInACopyIsFoundOutByWhatFollowsItAndTheSeekIsMadeAgain() {
        val sr = 44100
        val nat = FakeNative(advances = true)
        val src = FakeSource(
            "a", 9000 * AU, claimedFrames = 2016 * AU,
            bytes = { (if (it in 5000 until 7000) it - 5000 else it) * -1640531527 },
        )
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 9000L * AU * 1000 / sr, decoded = true)
        assertEquals(60L * sr, seekLandsAt(t, nat, 60_000))
        waitFor("a full ring") { full(nat) }
        seekLandsAt(t, nat, 40_000)  // the second A
        waitFor("a full ring") { full(nat) }
        assertEquals(2, seeks())
        playing(nat, t).use {
            waitFor("the seek again") { seeks() == 3 }
            waitFor("audio after the seek") { nat.first >= 0 }
        }
        val again = seekMs(2)
        assertTrue("the seek again was made to $again ms: the player was not at 40 s any more", again > 45_000)
        assertEquals(again * sr / 1000, nat.first)
        assertTrue(errors.isEmpty())
    }

    // Round 9, item 2. Silence over the window before the target (296 s to 299.5 s): no seek to 0, a checkpoint
    // from the window before it. The drop is that of three windows at most (12.3 s), where the whole read from 0
    // was 300 s.
    @Test fun aSeekIntoWhereSilenceCoversTheWindowStartsFromAnEarlierCheckpoint() {
        val sr = 44100
        val nat = FakeNative()
        val silent = (296L * sr / AU).toInt()..(299_500_000L * sr / AU / 1_000_000L).toInt()
        val src = FakeSource(
            "a", 600 * sr, claimedFrames = 600 * sr + sr / 2,
            bytes = { if (it in silent) 7 else it * -1640531527 },
        )
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 600_000, decoded = true)
        assertEquals(540L * sr, seekLandsAt(t, nat, 540_000))
        waitFor("a full ring") { full(nat) }
        val before = src.reads
        assertEquals(300L * sr, seekLandsAt(t, nat, 300_000))
        waitFor("a full ring") { full(nat) }
        val dropped = src.reads - before - nat.pushed
        assertTrue("the seek to 300 s read and dropped $dropped frames", dropped < 13 * sr)
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
        assertTrue(errors.isEmpty())
    }

    // Round 10, item 1. 783 s, the container 14 % short, silence from 262 s to 314 s and a silent intro of 40
    // samples (a second): read to 261 s, back to 60 s, then 264 s. The probe lands in silence that was not read and
    // the silence of the intro matched it, so the search never learnt it was past the end: no checkpoint, a read
    // from 0 (or a drop of 200 s).
    @Test fun aSeekPastWhatWasReadIntoSilenceStartsFromTheLastCheckpointWhateverSilenceWasReadBefore() {
        val sr = 44100
        val nat = FakeNative()
        val silent = (262L * sr / AU).toInt()..(314L * sr / AU).toInt()
        val src = FakeSource(
            "a", 783 * sr, claimedFrames = (783L * sr * 86 / 100).toInt(),
            bytes = { if (it < 40 || it in silent) 7 else it * -1640531527 },
        )
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 783_000, decoded = true)
        assertEquals(258L * sr, seekLandsAt(t, nat, 258_000))
        waitFor("a full ring") { full(nat) }
        assertEquals(60L * sr, seekLandsAt(t, nat, 60_000))
        waitFor("a full ring") { full(nat) }
        val before = src.reads
        assertEquals(264L * sr, seekLandsAt(t, nat, 264_000))
        waitFor("a full ring") { full(nat) }
        val dropped = src.reads - before - nat.pushed
        assertTrue("the seek to 264 s read and dropped $dropped frames", dropped < 8 * sr)
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
        assertTrue(errors.isEmpty())
    }

    // Item 5. Every decoder kept an index of what it fed its codec. Only a seek by decoding goes by it, and only
    // the transport seeks that way: it asks for it (the peaks pass and file echo do not: PeaksTest,
    // FileEchoRenderTest), and a source that was not asked has no checkpoints to give.
    @Test fun theTransportAsksItsDecoderForTheCheckpoints() {
        val src = FakeSource("a", 100000)
        val t = make(FakeNative(), mapOf("a" to { src }))
        load(t, "a")
        assertEquals(1, src.kept)
        assertTrue(src.hasCheckpoints)
        val alone = FakeSource("b", 600 * 44100)
        val buf = FloatArray(MrTransport.CHUNK_FRAMES * 2)
        while (alone.read(buf) > 0) { }
        assertFalse(alone.hasCheckpoints)
        assertEquals(-1L, alone.resumeAt(300L * 44100, 600L * 44100))
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
    }

    // The frames before the target are dropped one chunk per loop pass: the next command is served in between.
    @Test fun aLaterSeekTakesOverFromASeekThatIsStillDecoding() {
        val sr = 44100
        val gate = CountDownLatch(1)
        val nat = FakeNative()
        val src = FakeSource("a", 66 * sr, claimedFrames = 58 * sr, gate = gate)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 66_000, decoded = true)  // the thread is now stuck in its first read
        t.seek(60_000)
        t.seek(1_000)
        gate.countDown()
        assertEquals(1L * sr, landing(nat, 1))
        // The first seek never got to 60 s: from there, 1 s would have been reached from the start of the file.
        assertEquals(listOf("beginSeek(60000)", "beginSeek(1000)"), logged().filter { it.startsWith("beginSeek") })
        assertEquals(emptyList<String>(), logged().filter { it.startsWith("seekTo") })
    }

    @Test fun anUnloadEndsASeekThatIsStillDecoding() {
        val sr = 44100
        val gate = CountDownLatch(1)
        val src = FakeSource("a", 66 * sr, claimedFrames = 58 * sr, gate = gate)
        val t = make(FakeNative(), mapOf("a" to { src }))
        load(t, "a", 66_000, decoded = true)
        t.seek(60_000)
        val done = CountDownLatch(1)
        t.unload { done.countDown() }
        gate.countDown()
        assertTrue(done.await(5, TimeUnit.SECONDS))
        assertTrue(src.closed)
        assertTrue("decoded on to frame ${src.pos}", src.pos <= 2 * MrTransport.CHUNK_FRAMES)
    }

    // The stored length said more than the decoder gives: the position is where the audio ended.
    @Test fun aSeekByDecodingThatRunsOutOfAudioReportsWhereItEnded() {
        val sr = 44100
        val nat = FakeNative(capacity = 8192)
        val src = FakeSource("a", 30 * sr, claimedFrames = 58 * sr)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a", 66_000, decoded = true)
        t.seek(50_000)
        waitFor("end") { "end" in log }
        assertEquals(listOf("beginSeek(50000)", "beginSeek(30000)", "end"), logged().takeLast(3))
        assertEquals(30_000L, nat.pos)
        assertTrue(errors.isEmpty())
    }

    // A file whose container is right (or as good as: [MrTransport.DECODE_SEEK_MS]) keeps the extractor's seek.
    @Test fun aFileWhoseContainerIsRightIsSeekedByTheExtractor() {
        val sr = 44100
        val nat = FakeNative(capacity = 1 shl 20)
        val src = FakeSource("a", 10 * sr, claimedFrames = 10 * sr + sr / 5)  // 200 ms off
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        waitFor("end") { "end" in log }
        assertEquals(10_000L, t.durationMs)
        t.seek(5_000)
        waitFor("seek") { "beginSeek(5000)" in log }
        assertEquals(listOf("seekTo(5000000)"), logged().filter { it.startsWith("seekTo") })
    }

    // Item 2. The decoded length was stored with the song; the next load answered with the container's again
    // (52 s on the card until the file had been decoded to its end once more).
    @Test fun aStoredDecodedLengthIsTheLengthFromTheLoad() {
        val sr = 44100
        val nat = FakeNative(capacity = 1 shl 21)
        val src = FakeSource("a", 26 * sr, claimedFrames = 52 * sr)
        val t = make(nat, mapOf("a" to { src }))
        val r = load(t, "a", 26_000, decoded = true)
        assertNull(r.error)
        assertEquals(26_000L, r.durationMs)
        assertEquals(26_000L, t.durationMs)
        assertTrue(log.toString(), "load(44100,26000)" in log)
        // Seeks go by it at once, without the file having been decoded to its end first.
        assertEquals(20L * sr, seekLandsAt(t, nat, 20_000))
        t.seek(40_000)
        waitFor("clamp") { "beginSeek(26000)" in log }
        waitFor("end") { "end" in log }
        assertTrue(durations.isEmpty())  // known already: nothing to tell
    }

    // A stored length that is not marked as decoded is the import's copy of the container's: it only stands in
    // for a container that says nothing.
    @Test fun aStoredLengthThatWasNotDecodedDoesNotReplaceTheContainerLength() {
        val sr = 44100
        val src = FakeSource("a", 26 * sr, claimedFrames = 52 * sr)
        val t = make(FakeNative(capacity = 8192), mapOf("a" to { src }))
        assertEquals(52_000L, load(t, "a", 26_000).durationMs)
        t.seek(40_000)
        waitFor("seek") { "beginSeek(40000)" in log }
        assertTrue(log.toString(), "seekTo(40000000)" in log)
    }

    // Item 3. The length shrank under a position that was already past it.
    @Test fun aLengthThatShrinksBelowThePositionSeeksToTheNewEnd() {
        val sr = 44100
        val nat = FakeNative(capacity = 8192)
        val src = FakeSource("a", 26 * sr, claimedFrames = 52 * sr)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        t.seek(40_000)
        waitFor("seek") { "beginSeek(40000)" in log }
        t.setDuration("a", 26_000)
        waitFor("seek to the new end") { "beginSeek(26000)" in log }
        waitFor("end") { "end" in log }
        assertEquals(26_000L, nat.pos)
        // The same length again changes nothing.
        t.setDuration("a", 26_000)
        t.seek(1_000)
        waitFor("seek") { "beginSeek(1000)" in log }
        assertEquals(1, logged().count { it == "beginSeek(26000)" })
    }

    // A seek made while the length was the container's put the decoder where the container's map has that time.
    @Test fun aSeekMadeUnderTheContainerLengthIsMadeAgainWhenTheLengthComes() {
        val sr = 44100
        val nat = FakeNative(capacity = 8192)
        val src = FakeSource("a", 26 * sr, claimedFrames = 52 * sr)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        assertEquals(10L * sr, seekLandsAt(t, nat, 20_000))  // 20 s of 52 = 10 s of the 26 the file holds
        val before = seeks()
        t.setDuration("a", 26_000)
        assertEquals(20L * sr, landing(nat, before))
        assertEquals(2, logged().count { it == "beginSeek(20000)" })
    }

    // No seek was made and the position is inside the new length: the audio in the ring is the right audio.
    @Test fun aNewLengthLeavesAPlayerThatNeverSeekedAlone() {
        val sr = 44100
        val nat = FakeNative(capacity = 8192)
        val src = FakeSource("a", 26 * sr, claimedFrames = 52 * sr)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        t.setDuration("a", 26_000)
        t.setDuration("b", 1_000)
        Thread.sleep(80)
        assertEquals(26_000L, t.durationMs)
        assertEquals(0, seeks())
    }

    // At the end of the song there is nothing to put right, and a seek would take "ended" back to "paused".
    @Test fun aNewLengthDoesNotSeekAPlayerThatEnded() {
        val sr = 44100
        val nat = FakeNative(capacity = 8192)
        val src = FakeSource("a", 26 * sr, claimedFrames = 52 * sr)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        t.seek(40_000)
        waitFor("seek") { "beginSeek(40000)" in log }
        nat.ends++  // the audio thread played on from that seek to the end
        nat.st = MrTransport.STATE_ENDED
        t.setDuration("a", 26_000)
        Thread.sleep(80)
        assertEquals(26_000L, t.durationMs)
        assertEquals(1, seeks())
    }

    // Round 7, item 2. The native state still reads "ended" after a seek, until an audio block has run: a length
    // that came in between took the song for ended and left the seek where the container's map had put it.
    @Test fun aSeekMadeAfterTheEndIsMadeAgainWhenTheLengthComes() {
        val sr = 44100
        val nat = FakeNative(capacity = 8192)
        val src = FakeSource("a", 26 * sr, claimedFrames = 52 * sr)
        val t = make(nat, mapOf("a" to { src }))
        load(t, "a")
        assertEquals(20L * sr, seekLandsAt(t, nat, 40_000))  // by the extractor: the transport cannot count now
        nat.capacity = 1 shl 21
        t.wake()
        waitFor("end") { "end" in log }
        nat.ends++  // the song ends
        nat.st = MrTransport.STATE_ENDED
        assertEquals(10L * sr, seekLandsAt(t, nat, 20_000))  // 20 s of 52 = 10 s of the 26 the file holds
        // No audio block has run since that seek: the player still says "ended".
        val before = seeks()
        t.setDuration("a", 26_000)
        assertEquals(20L * sr, landing(nat, before))  // the next play starts on 20 s of the audio
        assertEquals(2, logged().count { it == "beginSeek(20000)" })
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
        waitFor("end again") { logged().count { it == "end" } == 2 }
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
        waitFor("b end") { logged().count { it == "end" } >= 1 && b.pos == 5000 }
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
        waitFor("end again") { logged().count { it == "end" } == 2 }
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
        load(tA, "a")
        assertTrue(a.inRead.await(5, TimeUnit.SECONDS))  // A's thread is now stuck inside read()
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
        assertEquals(1, logged().count { it == "end" })
        assertEquals(log.toString(), 1, logged().count { it == "unload" })
        assertTrue(log.toString(), log.indexOf("unload") < logged().indexOfLast { it.startsWith("load") })
        assertTrue(log.toString(), logged().drop(logSize).none { it == "unload" || it == "end" || it.startsWith("load") })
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
        load(t, "a")  // the answer comes before the first read: the thread may not be in read() yet
        // Not stuck until it is inside read(). Before that it would take the Stop from the queue and
        // unload itself within the join (log: close(a), unload), which is not the path under test.
        assertTrue(a.inRead.await(5, TimeUnit.SECONDS))
        t.shutdown(joinMs = 50)
        assertEquals(log.toString(), listOf("play(false)", "unload"), logged().takeLast(2))
        assertEquals(0L, t.durationMs)
        val logSize = log.size
        gate.countDown()
        waitFor("thread done") { a.closed }
        Thread.sleep(50)
        assertEquals(log.toString(), listOf("close(a)"), logged().drop(logSize))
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
        waitFor("b end") { logged().count { it == "end" } == 2 }
        val logSize = log.size
        assertEquals("closed", load(tA, "a").error)
        assertEquals("closed", load(tA, "a").error)
        assertEquals(1, opened)
        assertEquals(log.toString(), listOf("close(a)"), logged().drop(logSize))
    }
}
