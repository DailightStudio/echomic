package com.dailightstudio.echomic

import java.nio.ByteBuffer
import java.util.Collections
import java.util.Random
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * A seek before the length of the file is known leaves a witness, and a target past it is read on with the witness
 * (.agent_handoff/waveform_search_fixes_12.md). Through [MrTransport], with a decoder over the real [Checkpoints]
 * that does what [PcmDecoder] does (the JVM cannot build one: `MediaExtractor` is not there).
 */
class SampleIndexFixes12Test {
    private val rate = 44100
    private val warm = SampleIndex.warmFrames(rate)

    private class Nat : MrNative {
        @Volatile var capacity = SHORT
        @Volatile var pushed = 0
        @Volatile var first = -1L  // the first frame's value since the last load / seek
        @Volatile var seeks = 0
        @Volatile var pos = 0L

        @Synchronized override fun load(fileRate: Int, durationMs: Long): Int {
            reset()
            pos = 0
            return 0
        }
        private fun reset() {
            first = -1
            pushed = 0
            capacity = SHORT
        }
        override fun unload() {}
        override fun setPlaying(on: Boolean) {}
        override fun setVolume(v: Float) {}
        @Synchronized override fun beginSeek(ms: Long) {
            pos = ms
            reset()
            seeks++
        }
        override fun freeFrames() = capacity - pushed
        override fun isRunning() = false
        @Synchronized override fun push(buf: ByteBuffer, frames: Int, ch: Int): Int {
            val n = minOf(frames, freeFrames())
            if (n > 0 && first < 0) first = buf.asFloatBuffer().get(0).toLong()
            pushed += n
            return n
        }
        override fun markEnd() {}
        override fun positionMs() = pos
        override fun state() = 0
        override fun endCount() = 0
    }

    /**
     * The file as [PcmDecoder] has it. [map]: the sample a seek lands on; it is given the time asked for. The audio
     * of a frame says what the file holds there (the first sample with those bytes, and the place in it), so a
     * landing on a copy that sounds the same is the same. [second] false: there is no second extractor to be had, so no
     * seek leaves a witness and no resume finds a place (what the code before did for an index too short to search).
     */
    private class Source(
        val file: IntArray,
        val map: (Long) -> Long,
        val garbage: (Long) -> Boolean,
        claimedUs: Long,
        lead: Int = 0,
        second: Boolean = true,
        private val blind: Boolean = false,  // the witness is there and does nothing: nothing to read on, all the same
    ) : PcmSource {
        override val sampleRate = 44100
        override val channels = 2
        override val durationUs = claimedUs
        val total = file.size * AU
        private val firstOf = HashMap<Int, Int>().also { for (i in file.indices) it.putIfAbsent(file[i], i) }
        fun value(frame: Long): Long = firstOf.getValue(file[(frame / AU).toInt()]).toLong() * AU + frame % AU

        @Volatile var pos = 0
        @Volatile var wall = 0      // a read does not go past it (0: none)
        @Volatile var placed = 0    // the sample the last resume put the decoder on
        @Volatile var framesRead = 0L
        @Volatile var calls = 0     // on all extractors
        @Volatile var failRead = false
        @Volatile var openFails = !second
        @Volatile var openEmpty = false
        @Volatile var openBroken = false

        val all = Collections.synchronizedList(ArrayList<Ex>())  // every extractor opened
        private val open = ArrayList<Ex>()                       // PcmDecoder.extractors
        val used = Collections.synchronizedList(ArrayList<String>())  // calls on a released one
        @Volatile var mostOpen = 0

        inner class Ex : SampleCursor {
            @Volatile var au = 0
            @Volatile var releases = 0
            @Volatile var broken = false
            @Volatile var empty = false
            private var basisUs = 0L
            private var basisAu = 0
            private var junk = false
            private val buf = ByteBuffer.allocate(4)

            init {
                all += this
                open += this
                mostOpen = maxOf(mostOpen, open.size)
            }

            private fun alive() {
                calls++
                if (releases > 0) used += "extractor ${all.indexOf(this)}"
                if (broken) throw IllegalStateException("broken")
            }
            override fun seekTo(us: Long) {
                alive()
                au = map(us).coerceIn(0L, file.size.toLong()).toInt()
                basisUs = us
                basisAu = au
                junk = garbage(us)
            }
            override fun timeUs(): Long {
                alive()
                return if (empty || au >= file.size) -1L else basisUs + (au - basisAu) * AU * 1_000_000L / 44100
            }
            fun bytes(): ByteBuffer = buf.apply { putInt(0, if (junk || au >= file.size) FALSE_SYNC else file[au]) }
            override fun hash(): Int {
                alive()
                return SampleIndex.hashOf(bytes(), 4)
            }
            override fun advance() {
                alive()
                if (junk) junk = false else au++
            }
            override fun release() {
                releases++  // every call: each extractor is to be released once
                open.remove(this)
            }
        }

        private val indexField = Checkpoints::class.java.getDeclaredField("index").apply { isAccessible = true }
        private var cursor = Ex()
        val checkpoints = Checkpoints(cursor) {
            if (openFails) throw java.io.IOException("no second extractor")
            Ex().also { it.empty = openEmpty; it.broken = openBroken }
        }
        val main: Ex get() = checkpoints.main as Ex

        init {
            repeat(lead) { feed() }  // what the codec was given before the index was there
        }

        /** [block], where [blind] with [stand] of the witness in its stead. */
        private fun <T> standIn(stand: (SampleCursor) -> SampleCursor, block: () -> T): T {
            val ix = if (blind) indexField.get(checkpoints) as SampleIndex? else null
            val witness = ix?.witness ?: return block()
            val other = stand(witness)
            ix.witness = other
            return block().also { if (ix.witness === other) ix.witness = witness }
        }

        private fun feed() {
            val fed = SampleIndex.hashOf(cursor.bytes(), 4)
            // It says it holds the sample fed, and moves on as the witness does.
            standIn({ w -> object : SampleCursor by w { override fun hash() = fed } }) {
                checkpoints.fed(cursor.bytes(), 4, cursor.timeUs())
            }
            cursor.advance()
        }

        override fun read(dst: FloatArray): Int {
            if (failRead) throw java.io.IOException("boom")
            var n = minOf(dst.size / 2, total - pos).coerceAtLeast(0)
            if (wall > pos) n = minOf(n, wall - pos)
            for (i in 0 until n) dst[2 * i] = value((pos + i).toLong()).toFloat()
            pos += n
            framesRead += n
            while (cursor.au.toLong() * AU < pos && cursor.au < file.size) feed()
            check()
            return n
        }

        /** After every operation: three extractors at most, none open that nothing refers to. */
        private fun check() {
            if (open.size > 3) used += "${open.size} extractors open"
            for (ex in unreferenced(checkpoints, open)) used += "extractor ${all.indexOf(ex)} is open and nothing refers to it"
        }

        override fun seekTo(us: Long) {
            checkpoints.seekTo(us)
            cursor = main
            pos = minOf(total, cursor.au * AU)
            check()
        }

        override fun keepCheckpoints() = checkpoints.keep()

        override val hasCheckpoints: Boolean get() = checkpoints.hasCheckpoints
        override val astray: Boolean get() = checkpoints.astray

        override fun resumeAt(frame: Long, from: Long): Long {
            // It has no sample to read on from, so it is not taken: a place is searched for.
            val at = standIn({ w -> object : SampleCursor by w { override fun timeUs() = -1L } }) {
                checkpoints.resume(frame, sampleRate, from)
            }
            cursor = main
            check()
            if (at == SampleIndex.NOT_KNOWN) return -1
            if (at < 0) {
                seekTo(0)
                return 0
            }
            placed = cursor.au
            pos = cursor.au * AU + SampleIndex.warmFrames(sampleRate).toInt()
            return at
        }

        override fun close() {
            for (ex in open.toList()) ex.release()
        }
    }

    private val errors = Collections.synchronizedList(mutableListOf<String>())
    private val transports = mutableListOf<MrTransport>()
    private val sources = mutableListOf<Source>()

    @After fun tearDown() {
        transports.forEach { it.shutdown(2000) }
        // Every extractor of every source: released, once, and not used after. Three at most.
        for (s in sources) {
            assertEquals("used after release", emptyList<String>(), s.used.toList())
            assertEquals("releases of each extractor", List(s.all.size) { 1 }, s.all.map { it.releases })
            assertTrue("${s.mostOpen} extractors at once", s.mostOpen <= 3)
        }
    }

    private fun waitFor(what: String, cond: () -> Boolean) {
        val end = System.nanoTime() + 20_000_000_000L
        while (!cond()) {
            if (System.nanoTime() > end) throw AssertionError("timeout: $what, errors=$errors")
            Thread.sleep(1)
        }
    }

    private inner class Player(val src: Source, others: Map<String, Source> = emptyMap()) {
        val nat = Nat()
        private val files = others + ("a" to src)
        val t = MrTransport(nat, { files.getValue(it).also { s -> sources += s } }, 1 shl 17, onDuration = {}) {
            errors += it
        }.also { transports += it }
        val trueMs = src.total * 1000L / 44100

        fun load(path: String = "a") {
            val latch = CountDownLatch(1)
            var error: String? = "none"
            t.load(path, 0) { error = it.error; latch.countDown() }
            assertTrue(latch.await(5, TimeUnit.SECONDS))
            assertNull(error)
        }

        private fun full() = nat.capacity - nat.pushed < MrTransport.CHUNK_FRAMES

        /** Plays on until the decoder is at [frame], or a chunk past where it is. */
        fun playTo(frame: Long) {
            src.wall = minOf(src.total.toLong(), frame).toInt()
            val more = src.wall - src.pos
            if (more <= 0) return
            val to = nat.pushed + more
            nat.capacity = to + MrTransport.CHUNK_FRAMES - 1
            t.wake()
            waitFor("playing to $frame, at ${src.pos}") { nat.pushed >= to || src.pos >= src.wall }
            waitFor("ring full") { full() || src.pos >= src.total }
        }

        /** Waits for the seek made after [before] of them: the value of the first frame played. */
        fun landing(before: Int): Long {
            waitFor("seek") { nat.seeks > before }
            waitFor("audio after the seek") { nat.first >= 0 }
            val first = nat.first
            waitFor("ring full") { full() || src.pos >= src.total }
            return first
        }

        fun seek(ms: Long): Long {
            val before = nat.seeks
            src.wall = 0
            t.seek(ms)
            return landing(before)
        }

        /** The decoded length arrives: the position is seeked to again, by decoding. */
        fun lengthKnown(): Long {
            val before = nat.seeks
            src.wall = 0
            t.setDuration("a", trueMs)
            return landing(before)
        }

        fun want(ms: Long) = src.value(ms * 44100 / 1000)
    }

    // A file whose container says half its length, every sample different: the seek map is linear.
    private fun plain(n: Int = 4000, lead: Int = 0, second: Boolean = true): Source {
        val claimedUs = n * AU * 1_000_000L / rate / 2
        return Source(IntArray(n) { it * -1640531527 }, { us -> us * n / claimedUs }, { false }, claimedUs, lead, second)
    }

    /** Loaded, played [samples] from the start, then one seek before the length is known. */
    private fun early(samples: Int, src: Source = plain(), ms: Long = 40_000): Player {
        val p = Player(src)
        p.load()
        p.playTo(samples.toLong() * AU)
        p.seek(ms)
        return p
    }

    private fun msOf(frame: Long) = (frame * 1000 + rate - 1) / rate  // the first ms whose frame is at or past it

    // The six shapes a search gets wrong without a witness, as the property test draws them, and seeks that did it:
    // the frame asked and the samples played on from where the resume put the decoder.
    private val SEEDS = mapOf(
        26098 to listOf(2777373L to 695, 11988005L to 47, 11989613L to 1174),
        39198 to listOf(1737764L to 0, 2387130L to 1310, 202799L to 300),
        39949 to listOf(4891080L to 1223, 793884L to 1047, 800260L to 1081),
        50371 to listOf(10475787L to 0, 10484518L to 960, 3111442L to 300),
        52736 to listOf(2672454L to 941, 835014L to 1439, 3881285L to 300),
        57677 to listOf(2580972L to 108, 2544140L to 1352, 3936209L to 1300),
    )

    /** The frames asked and the values the ring got first. */
    private fun play(seed: Int, second: Boolean, blind: Boolean = false): List<Pair<Long, Long>> {
        val s = SampleIndexPropertyTest().shapeOf(seed, Random(seed.toLong()))
        val src = Source(s.file, s.map, s.garbage, s.claimedUs, s.lead, second, blind)
        val p = Player(src)
        p.load()
        p.playTo(s.read.toLong() * AU)
        val out = ArrayList<Pair<Long, Long>>()
        SEEDS.getValue(seed).forEachIndexed { i, (frame, k) ->
            // The first is made before the length is known: it is held to the length the container claims.
            val ms = if (i == 0) minOf(msOf(frame), s.claimedUs / 1000) else msOf(frame)
            var got = p.seek(ms)
            if (i == 0) got = p.lengthKnown()  // the first was made before the length was known
            out += p.want(ms) to got
            p.playTo((src.placed + k).toLong() * AU)
        }
        assertEquals(emptyList<String>(), errors.toList())
        return out
    }

    @Test fun theSixShapesPlayTheFrameAskedFor() {
        for (seed in SEEDS.keys) {
            for ((i, r) in play(seed, second = true).withIndex()) assertEquals("seed $seed, seek $i", r.first, r.second)
        }
    }

    /** The same seeks with no second extractor: with nothing to check a place, none is taken. */
    @Test fun theSixShapesPlayTheFrameAskedForWithNoSecondExtractor() {
        for (seed in SEEDS.keys) {
            for ((i, r) in play(seed, second = false).withIndex()) assertEquals("seed $seed, seek $i", r.first, r.second)
        }
    }

    /** The control: with a witness that does nothing, each of the six plays another part of the file somewhere. */
    @Test fun withABlindWitnessTheSixShapesPlayAnotherPart() {
        for (seed in SEEDS.keys) {
            val r = play(seed, second = true, blind = true); val wrong = r.count { it.first != it.second }
            assertTrue("seed $seed plays right without the witness: the seeks prove nothing", wrong > 0)
        }
    }

    @Test fun aSecondAndAThirdSeekBeforeTheLengthOpenNothingMore() {
        val p = early(1000)
        val witness = p.src.all[0]
        val at = witness.au
        p.seek(60_000)
        p.seek(5_000)
        assertEquals(2, p.src.all.size)
        assertEquals("the witness stays where the read from the start got to", at, witness.au)
        assertEquals(p.want(5_000), p.lengthKnown())
        assertEquals(p.want(90_000), p.seek(90_000))
        assertEquals(emptyList<String>(), errors.toList())
    }

    /** Backward, inside the index, at its end, in the warm-up after it, and past that: every one the frame asked. */
    @Test fun targetsAroundTheIndexEnd() {
        for (lead in 0..1) for (offset in listOf(-200_000L, -1152L, -1L, 0L, 1L, warm - 1152, warm - 1, warm, warm + 1152, 500_000L)) {
            val p = early(1000, plain(lead = lead), ms = 3_000)
            val witness = p.src.all[0]
            val end = witness.au.toLong() * AU
            p.lengthKnown()  // at 3 s: a resume inside the index, the witness stays
            assertTrue(p.src.main !== witness)
            val ms = msOf(end + offset)
            assertEquals("lead $lead, offset $offset", p.want(ms), p.seek(ms))
            assertEquals(emptyList<String>(), errors.toList())
        }
    }

    @Test fun aTargetPastTheWitnessIsReadOnWithIt() {
        val p = early(1000)
        val witness = p.src.all[0]
        val end = witness.au.toLong() * AU
        val before = p.src.framesRead
        assertEquals(p.want(40_000), p.lengthKnown())
        assertTrue(p.src.main === witness)
        // From the end of the index to the target, and what the ring takes: nothing of the part read before.
        assertTrue("${p.src.framesRead - before} frames read", p.src.framesRead - before <= 40L * rate - end + 3 * MrTransport.CHUNK_FRAMES)
    }

    /** An index too short for a search (under 4 s): the witness reads on, where the code before read from 0. */
    @Test fun aShortIndexIsNotSlowerThanBefore() {
        // The frames read and the extractor calls made once the length is known, as measured on the present code.
        for ((offset, most) in listOf(
            0L to (122_880L to 223), warm - 1 to (8_192L to 39), warm to (8_192L to 39), 100_000L to (94_208L to 189),
        )) {
            val p = early(100, plain(), ms = 1_000)
            p.seek(msOf(100L * AU + offset))  // where the length known is to put it
            val frames = p.src.framesRead
            val calls = p.src.calls
            assertEquals("offset $offset", p.want(msOf(100L * AU + offset)), p.lengthKnown())
            assertTrue("offset $offset: ${p.src.framesRead - frames} frames read", p.src.framesRead - frames <= most.first)
            assertTrue("offset $offset: ${p.src.calls - calls} calls", p.src.calls - calls <= most.second)
        }
    }

    @Test fun whatEndsTheSourceReleasesBoth() {
        val ends = listOf<Pair<String, (Player) -> Unit>>(
            "unload" to { p -> val l = CountDownLatch(1); p.t.unload { l.countDown() }; assertTrue(l.await(5, TimeUnit.SECONDS)) },
            "load of another file" to { p -> p.load("b") },
            "read error" to { p ->
                p.src.failRead = true
                p.nat.capacity = 1 shl 20
                p.t.wake()
                waitFor("error") { errors.isNotEmpty() }
            },
            "shutdown" to { p -> p.t.shutdown(2000) },
            "shutdown right after a seek" to { p -> p.t.seek(70_000); p.t.shutdown(2000) },
        )
        for ((what, end) in ends) {
            errors.clear()
            val src = plain()
            val p = Player(src, mapOf("b" to plain()))
            p.load()
            p.playTo(1000L * AU)
            p.seek(40_000)
            assertEquals(what, 2, src.all.size)
            end(p)
            if (what != "load of another file") waitFor("$what released") { src.all.all { it.releases == 1 } }
            assertEquals(what, listOf(1, 1), src.all.map { it.releases })
        }
    }

    /** No second extractor, or one that gives nothing: the seek is the plain one, and the length known still lands. */
    @Test fun aSecondExtractorThatCannotBeHadLeavesTheSeekAsItWas() {
        val faults = listOf<Pair<String, (Source, Boolean) -> Unit>>(
            "open throws" to { s, on -> s.openFails = on },
            "no sample" to { s, on -> s.openEmpty = on },
            "timeUs throws" to { s, on -> s.openBroken = on },
        )
        for ((what, fault) in faults) {
            val src = plain()
            val p = Player(src)
            p.load()
            p.playTo(1000L * AU)
            fault(src, true)
            val main = src.main
            // The claim is half the length, the map linear: an extractor seek to 20 s lands on the audio of 40 s, on the
            // start of its sample.
            assertEquals(what, src.value(40L * rate / AU * AU), p.seek(20_000))
            assertTrue(what, src.main === main)
            assertTrue(what, src.all.drop(1).all { it.releases == 1 })
            fault(src, false)
            assertEquals(what, p.want(20_000), p.lengthKnown())
            assertEquals(what, emptyList<String>(), errors.toList())
        }
    }

    @Test fun aWitnessThatFailsBeforeItIsTakenIsReleasedAndTheTargetIsReached() {
        val p = early(1000)
        p.src.all[0].broken = true
        assertEquals(p.want(40_000), p.lengthKnown())
        assertEquals(p.want(90_000), p.seek(90_000))
        assertEquals(p.want(3_000), p.seek(3_000))
        assertEquals(1, p.src.all[0].releases)
        assertEquals(emptyList<String>(), errors.toList())
    }

    @Test fun takeWitnessIsOnlyPastTheWitnessAndPastFrom() {
        val src = plain()
        val index = SampleIndex()
        val w = src.Ex()
        for (i in 0 until 100) {
            index.fed(w.hash(), w.timeUs())
            w.advance()
        }
        index.witness = w
        index.lost()
        val at = 100L * AU + warm
        assertEquals(SampleIndex.NOT_KNOWN, index.takeWitness(at - 1, rate))
        assertEquals(SampleIndex.NOT_KNOWN, index.takeWitness(at + 10, rate, from = at))
        assertTrue(index.witness === w)
        assertEquals(at, index.takeWitness(at + 10, rate, from = at - 1))
        assertNull(index.witness)
        assertTrue(index.readToEnd)
        src.close()
    }

    private companion object {
        const val AU = 1152
        const val FALSE_SYNC = 0x5ca1ab1e
        const val SHORT = 2 * MrTransport.CHUNK_FRAMES - 1  // the ring takes a chunk or two after a seek, no more
    }
}
