package com.dailightstudio.echomic

import java.nio.ByteBuffer
import java.util.Collections
import java.util.Random
import java.util.TreeMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * [MrTransport] over the real [Checkpoints] and fake extractors, on the shapes of [SampleIndexPropertyTest] (from the
 * review of fixes 12). Every pushed frame is checked against the file, every fed sample against the place the index
 * takes it for, and the extractors after every call of the source.
 */
internal const val AU = 1152
private const val FALSE_SYNC = 0x5ca1ab1e
private const val SHORT = 2 * MrTransport.CHUNK_FRAMES - 1

/** What a run found. [undetected], [noWitness] and [violations] must be empty. */
internal class Found {
    var shapes = 0
    var userSeeks = 0
    var resumes = 0
    var takeovers = 0
    var holds = 0
    var maxOpen = 0
    var opens = 0
    var redone = 0
    var caught = 0  // placed extractors the witness comparison found on another part
    var same = 0  // events where the place is another and the audio is the same
    var seekOps = 0
    var seekCalls = 0L
    var maxSeekCalls = 0
    var witnessCalls = 0L
    var fed = 0L
    val undetected = Collections.synchronizedList(ArrayList<String>())  // the last stream of a seek played another part
    val noWitness = Collections.synchronizedList(ArrayList<String>())  // differing samples fed, nothing to tell them
    val violations = Collections.synchronizedList(ArrayList<String>())  // extractors, lifecycle, errors, timeouts
    val kinds = TreeMap<String, Int>()

    fun count(k: String) { kinds.merge(k, 1, Int::plus) }

    fun take(s: FlowSource) {
        resumes += s.resumes
        takeovers += s.takeovers
        holds += s.holds
        maxOpen = maxOf(maxOpen, s.mostOpen)
        opens += s.all.size - 1
        same += s.sameEvents
        caught += s.caught
        seekOps += s.seekOps
        seekCalls += s.seekCalls
        maxSeekCalls = maxOf(maxSeekCalls, s.maxSeekCalls)
        witnessCalls += s.witnessCalls
        fed += s.fedSamples
        noWitness += s.noWitness
        violations += s.violations
    }

    override fun toString() = "shapes=$shapes userSeeks=$userSeeks resumes=$resumes takeovers=$takeovers holds=$holds " +
        "opens=$opens maxOpen=$maxOpen undetected=${undetected.size} redone=$redone caught=$caught noWitness=${noWitness.size} same=$same " +
        "seekOps=$seekOps seekCalls=$seekCalls maxSeekCalls=$maxSeekCalls witnessCalls=$witnessCalls fed=$fed " +
        "violations=${violations.size} kinds=$kinds"
}

/** A [PcmSource] over the real [Checkpoints]: the decoder reads one AU of its main cursor for every AU handed out. */
internal class FlowSource(
    val name: String,
    val file: IntArray,
    val map: (Long) -> Long,
    val garbage: (Long) -> Boolean,
    claimedUs: Long,
    val lead: Int = 0,
    cap: Int = SampleIndex.MAX_SAMPLES,
) : PcmSource {
    override val sampleRate = 44100
    override val channels = 2
    override val durationUs = claimedUs
    val total = file.size * AU
    private val valueAu = IntArray(file.size).also { v ->
        val first = HashMap<Int, Int>()
        for (i in file.indices) v[i] = first.getOrPut(file[i]) { i }
    }

    /** What a frame sounds like: the same for samples of the same bytes. */
    fun value(frame: Long): Long =
        if (frame < 0 || frame >= total) -2 else valueAu[(frame / AU).toInt()].toLong() * AU + frame % AU

    @Volatile var pos = 0
    @Volatile var wall = 0
    @Volatile var failRead = false
    @Volatile var openFails = false
    @Volatile var openEmpty = false
    @Volatile var openBroken = false
    @Volatile var fickle = false  // an extractor opened now does not land twice on the same sample
    @Volatile var faulted = false  // a fault was injected: the invariant has exceptions then
    @Volatile var atEnd = false
    @Volatile var closed = false
    @Volatile var takeovers = 0
    @Volatile var resumes = 0
    @Volatile var holds = 0
    @Volatile var sameEvents = 0
    @Volatile var caught = 0
    @Volatile var seekOps = 0
    @Volatile var seekCalls = 0L
    @Volatile var maxSeekCalls = 0
    @Volatile var witnessCalls = 0L
    @Volatile var fedSamples = 0L
    private var calls = 0L
    private var sameNow = false
    private var noWitNow = false
    private var lastOp = "load"

    val all = Collections.synchronizedList(ArrayList<Ex>())
    private val open = ArrayList<Ex>()
    val noWitness = Collections.synchronizedList(ArrayList<String>())
    val violations = Collections.synchronizedList(ArrayList<String>())
    @Volatile var mostOpen = 0

    private fun violation(what: String) {
        if (violations.size < 20) violations += "$name: $what (after $lastOp)"
    }

    inner class Ex : SampleCursor {
        @Volatile var au = 0
        @Volatile var releases = 0
        @Volatile var broken = false
        @Volatile var empty = false
        @Volatile var endsAt = Int.MAX_VALUE  // it says it is at its end from this sample on
        private var basisUs = 0L
        private var basisAu = 0
        private var junk = false
        private val buf = ByteBuffer.allocate(4)
        private val sought = if (fickle) HashSet<Long>() else null

        init {
            all += this
            open += this
            mostOpen = maxOf(mostOpen, open.size)
        }

        private fun alive(what: String) {
            calls++
            if (releases > 0) violation("$what on released extractor ${all.indexOf(this)}")
            if (broken) throw IllegalStateException("broken")
        }
        override fun seekTo(us: Long) {
            alive("seekTo")
            au = map(us).coerceIn(0L, file.size.toLong()).toInt()
            if (sought != null && !sought.add(us)) au++
            basisUs = us
            basisAu = au
            junk = garbage(us)
        }
        override fun timeUs(): Long {
            alive("timeUs")
            return if (empty || au >= minOf(endsAt, file.size)) -1L else basisUs + (au - basisAu) * AU * 1_000_000L / 44100
        }
        fun bytes(): ByteBuffer = buf.apply { putInt(0, if (junk || au >= file.size) FALSE_SYNC else file[au]) }
        override fun hash(): Int {
            alive("hash")
            return SampleIndex.hashOf(bytes(), 4)
        }
        override fun advance() {
            alive("advance")
            if (junk) junk = false else au++
        }
        override fun release() {
            // Counted every time, on purpose: each extractor is to be released once.
            releases++
            open.remove(this)
        }
    }

    private var cursor = Ex()
    val checkpoints = Checkpoints(cursor, cap) {
        if (openFails) throw java.io.IOException("no second extractor")
        Ex().also { it.empty = openEmpty; it.broken = openBroken }
    }
    val main: Ex get() = checkpoints.main as Ex
    private val indexField = field(Checkpoints::class.java, "index")
    private val nextField = field(SampleIndex::class.java, "next")
    private val checkedField = field(SampleIndex::class.java, "checked")
    private val waitField = field(SampleIndex::class.java, "wait")
    private val hashesField = field(SampleIndex::class.java, "hashes")
    val index: SampleIndex? get() = indexField.get(checkpoints) as SampleIndex?
    val ixWitness: Ex? get() = index?.witness as Ex?

    init {
        repeat(lead) { feed() }
    }

    /** The extractors: three at most, none open that nothing refers to, none released twice, the witness in its place. */
    private fun check() {
        if (open.size > 3) violation("${open.size} extractors open")
        val ix = index
        val owned = owned(checkpoints)
        for (ex in unreferenced(checkpoints, open)) violation("extractor ${all.indexOf(ex as Ex)} is open and nothing refers to it")
        for (ex in all) if (ex.releases > 1) violation("extractor ${all.indexOf(ex)} released ${ex.releases} times")
        for (o in owned) if (o is Ex && o.releases > 0 && o !== ix?.failed) violation("released extractor ${all.indexOf(o)} is referred to")
        val w = ix?.witness as Ex?
        if (w != null && !faulted && noWitness.isEmpty() && w.au != lead + ix!!.size) {
            violation("the witness is on ${w.au}, the index ends at ${lead + ix.size}")
        }
    }

    /** One AU from the decoder's extractor to the codec. False at its end. */
    fun feed(): Boolean {
        if (cursor.releases > 0) violation("feed on released extractor")
        if (cursor.au >= file.size) return false
        val ix = index
        if (ix != null && !checkedField.getBoolean(ix) && waitField.getInt(ix) == 0) {
            val next = nextField.getInt(ix)
            if (next >= 0 && lead + next != cursor.au) {
                val claimed = lead + next  // the sample of the file the index takes this one for
                if (claimed < file.size && file[claimed] == file[cursor.au]) {
                    if (!sameNow) sameEvents++
                    sameNow = true
                } else if (ix.witness == null &&
                    (next >= ix.size || (hashesField.get(ix) as IntArray)[next] == SampleIndex.hashOf(cursor.bytes(), 4))
                ) {
                    if (!noWitNow) noWitness += "$name: sample ${cursor.au} taken for $claimed, index ${ix.size}, after $lastOp"
                    noWitNow = true
                }
            }
        }
        val t = cursor.timeUs()
        val buf = cursor.bytes()
        // The sample is about to be appended after a placed decoder: the comparison with the witness.
        val compared = ix != null && ix.witness != null && !checkedField.getBoolean(ix) && nextField.getInt(ix) == ix.size
        val before = calls
        checkpoints.fed(buf, 4, t)
        witnessCalls += calls - before
        if (compared && astray) caught++
        fedSamples++
        cursor.advance()
        return true
    }

    override fun read(dst: FloatArray): Int {
        if (closed) violation("read after close")
        if (failRead) throw java.io.IOException("boom")
        var n = minOf(dst.size / 2, total - pos).coerceAtLeast(0)
        if (wall > pos) n = minOf(n, wall - pos)
        for (i in 0 until n) dst[2 * i] = value((pos + i).toLong()).toFloat()
        pos += n
        while (cursor.au.toLong() * AU < pos && cursor.au < file.size) feed()
        atEnd = n == 0
        check()
        return n
    }

    private fun op(what: String, block: () -> Unit) {
        lastOp = "$what, $lastOp".take(160)
        sameNow = false
        noWitNow = false
        val before = calls
        block()
        val used = (calls - before).toInt()
        seekOps++
        seekCalls += used
        maxSeekCalls = maxOf(maxSeekCalls, used)
        check()
    }

    private fun doSeek(us: Long) {
        val before = ixWitness
        checkpoints.seekTo(us)
        cursor = main
        if (before == null && ixWitness != null) holds++
        pos = minOf(total, cursor.au * AU)
        atEnd = false
    }

    override fun seekTo(us: Long) {
        if (closed) violation("seekTo after close")
        op("seekTo($us)") { doSeek(us) }
    }

    override fun keepCheckpoints() = checkpoints.keep()

    override val hasCheckpoints: Boolean get() = checkpoints.hasCheckpoints
    override val astray: Boolean get() = checkpoints.astray

    override fun resumeAt(frame: Long, from: Long): Long {
        if (closed) violation("resumeAt after close")
        var at = -1L
        op("resumeAt(${frame / AU})") {
            val wBefore = ixWitness
            at = checkpoints.resume(frame, sampleRate, from)
            cursor = main
            resumes++
            if (at >= 0 && wBefore != null && main === wBefore) takeovers++
            if (at == SampleIndex.NOT_KNOWN) {
                // A place is refused where nothing could check it: without a fault there is always something.
                val ix = index
                if (!faulted && ix != null && ixWitness == null && !ix.readToEnd && !ix.full) violation("nothing to check a place with")
                at = -1
            } else if (at < 0) {
                doSeek(0)
                at = 0
            } else {
                pos = cursor.au * AU + SampleIndex.warmFrames(sampleRate).toInt()
                atEnd = false
            }
        }
        return at
    }

    override fun close() {
        check()
        closed = true
        for (ex in open.toList()) ex.release()
    }

    private companion object {
        fun field(c: Class<*>, n: String) = c.getDeclaredField(n).also { it.isAccessible = true }
    }
}

/** What refers to an extractor: [Checkpoints]' own fields and its index's. */
internal fun owned(cp: Checkpoints): List<Any?> {
    fun read(o: Any, n: String): Any? = o.javaClass.getDeclaredField(n).also { it.isAccessible = true }.get(o)
    val ix = read(cp, "index") as SampleIndex?
    return listOf(cp.main, read(cp, "probe"), read(cp, "witness"), ix?.witness, ix?.failed)
}

/** Of the [open] extractors, the ones nothing refers to: nobody would release them. */
internal fun unreferenced(cp: Checkpoints, open: List<SampleCursor>): List<SampleCursor> {
    val owned = owned(cp)
    return open.filter { it !in owned }
}

private class Seg(val idx: Int, val ms: Long) {
    @Volatile var pushed = 0L
    @Volatile var wrong = 0L
    override fun toString() = "seg#$idx ms=$ms pushed=$pushed wrong=$wrong"
}

private class FlowNat : MrNative {
    @Volatile var src: FlowSource? = null
    @Volatile var capacity = SHORT
    @Volatile var pushed = 0
    @Volatile var seeks = 0
    @Volatile var pos = 0L
    @Volatile var expect = 0L
    val segs: MutableList<Seg> = Collections.synchronizedList(ArrayList<Seg>())
    @Volatile var cur = Seg(0, 0)

    @Synchronized override fun load(fileRate: Int, durationMs: Long): Int {
        capacity = SHORT
        pushed = 0
        pos = 0
        expect = 0
        cur = Seg(0, 0).also { segs += it }
        return 0
    }
    override fun unload() {}
    override fun setPlaying(on: Boolean) {}
    override fun setVolume(v: Float) {}
    @Synchronized override fun beginSeek(ms: Long) {
        pos = ms
        capacity = SHORT
        pushed = 0
        seeks++
        expect = ms * 44100 / 1000
        cur = Seg(seeks, ms).also { segs += it }
    }
    override fun freeFrames() = capacity - pushed
    override fun isRunning() = false
    @Synchronized override fun push(buf: ByteBuffer, frames: Int, ch: Int): Int {
        val n = minOf(frames, freeFrames())
        if (n > 0) {
            val fb = buf.asFloatBuffer()
            val s = src!!
            val c = cur
            for (i in 0 until n) if (fb.get(2 * i).toLong() != s.value(expect + i)) c.wrong++
            c.pushed += n
            expect += n
        }
        pushed += n
        return n
    }
    override fun markEnd() {}
    override fun positionMs() = pos
    override fun state() = 0
    override fun endCount() = 0
}

private class FlowPlayer(@Volatile var src: FlowSource, val nat: FlowNat) {
    val errors: MutableList<String> = Collections.synchronizedList(ArrayList<String>())
    @Volatile var path = "a"
    val t = MrTransport(nat, { src }, 1 shl 17) { errors += it }
    val trueMs = src.total * 1000L / 44100

    fun load(decoded: Boolean = false) {
        nat.src = src
        val latch = CountDownLatch(1)
        t.load("a", if (decoded) trueMs else 0, decoded = decoded) { latch.countDown() }
        check(latch.await(5, TimeUnit.SECONDS))
    }

    private fun full() = nat.capacity - nat.pushed < MrTransport.CHUNK_FRAMES

    /** Nothing more will happen until the next command: the ring is full, or the stream ended, or it failed. */
    fun settle(): Boolean {
        var stable = 0
        return waitFor {
            if (full() || src.atEnd || errors.isNotEmpty()) stable++ else stable = 0
            stable >= 3
        }
    }

    fun playTo(frame: Long): Boolean {
        src.wall = minOf(src.total.toLong(), frame).toInt()
        val more = src.wall - src.pos
        if (more <= 0) return true
        val to = nat.pushed + more
        nat.capacity = to + MrTransport.CHUNK_FRAMES - 1
        t.wake()
        waitFor { nat.pushed >= to || src.pos >= src.wall || src.atEnd || errors.isNotEmpty() }
        return settle()
    }

    fun seek(ms: Long): Boolean {
        val before = nat.seeks
        src.wall = 0
        t.seek(ms)
        if (!waitFor { nat.seeks > before || errors.isNotEmpty() }) return false
        return settle()
    }

    fun lengthKnown(ms: Long = src.total * 1000L / 44100): Boolean {
        src.wall = 0
        t.setDuration(path, ms)
        if (!waitFor { t.durationMs == ms || errors.isNotEmpty() }) return false
        Thread.sleep(2)
        return settle()
    }
}

private fun waitFor(ms: Long = 8000, cond: () -> Boolean): Boolean {
    val end = System.nanoTime() + ms * 1_000_000L
    while (!cond()) {
        if (System.nanoTime() > end) return false
        Thread.sleep(1)
    }
    return true
}

/** A seek to 0 is the start in every map. */
private fun sourceOf(name: String, s: SampleIndexPropertyTest.Shape) =
    FlowSource(name, s.file, { us -> if (us <= 0L) 0L else s.map(us) }, s.garbage, s.claimedUs, s.lead)

/**
 * The class of the pinned seeds (D1 of fixes 13), where the witness comparison has something to find: the read stops
 * inside a part that is in the file again further on, unread, at the place a linear map lands on for a time of the
 * first (the container claims about half the length).
 */
internal fun repeatedShape(seed: Int): SampleIndexPropertyTest.Shape {
    val rnd = Random(seed * 7919L + 1)
    val n = 3000 + rnd.nextInt(3000)
    val percent = 45 + rnd.nextInt(11)
    val len = 200 + rnd.nextInt(300)
    val src = n / 5 + rnd.nextInt((n - len) * percent / 100 - n / 5)
    val dst = src * 100 / percent
    val file = IntArray(n) { it * -1640531527 }
    System.arraycopy(file, src, file, dst, len)
    val claimedUs = n * AU * 1_000_000L / 44100 * percent / 100
    return SampleIndexPropertyTest.Shape(
        seed, n, 0, src + len / 2 + rnd.nextInt(len / 2), file, emptyList(), listOf(intArrayOf(src, dst, len)),
        percent, "linear", "none", { us -> us * n / claimedUs }, { false }, claimedUs,
    )
}

/**
 * The flows of a song through [MrTransport], of [mode]: "early", a seek before the length is known, then the length,
 * then seeks; "late", the length arrives before any seek; "known", the length is stored with the song; "restart", two
 * seeks ahead, the start again, then seeks; "tk", back, past the witness, the start, below the end of what was read.
 */
internal fun flows(mode: String, seeds: Iterable<Int>, rounds: Int = 8, repeated: Boolean = false): Found {
    val r = Found()
    for (seed in seeds) {
        val s = if (repeated) repeatedShape(seed) else SampleIndexPropertyTest().shapeOf(seed, Random(seed.toLong()))
        val name = "$mode seed $seed${if (repeated) " repeated" else ""}"
        val src = sourceOf(name, s)
        val trueMs = src.total * 1000L / 44100
        val claimedMs = s.claimedUs / 1000
        if (Math.abs(trueMs - claimedMs) <= 300) continue  // not seeked by decoding
        r.shapes++
        val nat = FlowNat()
        val p = FlowPlayer(src, nat)
        val sim = Random(seed * 31L + 7)
        val user = HashSet<Int>()
        var ok = true
        try {
            p.load(decoded = mode == "known" || mode == "restart" || mode == "tk")
            ok = p.playTo(s.read.toLong() * AU)
            if (mode == "early") {
                val ms0 = 1 + sim.nextInt(maxOf(1, minOf(claimedMs, trueMs, if (repeated) s.read * AU * 1000L / 44100 else trueMs).toInt() - 1))
                ok = ok && p.seek(ms0.toLong())
                if (sim.nextBoolean()) ok = ok && p.playTo(src.pos + sim.nextInt(600).toLong() * AU)
                if (sim.nextInt(4) == 0) ok = ok && p.seek(1L + sim.nextInt(maxOf(1, claimedMs.toInt() - 1)))
                user += nat.seeks + 1
                ok = ok && p.lengthKnown()
            } else if (mode == "late") {
                ok = ok && p.lengthKnown()
            }
            val span = src.total.toLong()
            fun userSeek(frame: Long, play: Long) {
                user += nat.seeks + 1
                ok = ok && p.seek(frame * 1000 / 44100)
                ok = ok && p.playTo(src.pos + play * AU)
            }
            // In the class of [repeatedShape] what goes ahead stops inside the first copy: the index is to end there.
            val stop = if (repeated) (s.copies[0][0] + s.copies[0][2] - 20).toLong() * AU else null
            fun on(k: Int) = if (repeated) 0L else k.toLong()
            // A frame of what was read of the first copy: a seek for its own time can land in the second.
            fun first() = (s.copies[0][0] + sim.nextInt(s.read - s.copies[0][0])).toLong() * AU
            if (mode == "restart") {
                // A seek ahead of what was read (a place is found at the end, the decoder's stays as the witness), a
                // second one further ahead (read on with the witness), then the song from its start again.
                val f1 = minOf(stop ?: (span - 400L * AU), (s.read + 300 + sim.nextInt(600)).toLong() * AU).coerceAtLeast(0)
                userSeek(f1, on(sim.nextInt(300)))
                val f2 = minOf(stop ?: (span - 200L * AU), src.pos + (300 + sim.nextInt(600)).toLong() * AU).coerceAtLeast(0)
                userSeek(f2, on(sim.nextInt(300)))
                user += nat.seeks + 1
                ok = ok && p.seek(0)
                ok = ok && p.playTo(sim.nextInt(300).toLong() * AU)
            }
            if (mode == "tk") {
                val back = (50 + sim.nextInt(maxOf(1, s.read - 100))).toLong() * AU
                // Not in the class: a search here learns the map, and the next one goes to the right place.
                if (!repeated) userSeek(back, sim.nextInt(100).toLong())
                val past = minOf(stop ?: (span - 300L * AU), (s.read + 30 + sim.nextInt(500)).toLong() * AU).coerceAtLeast(0)
                userSeek(past, on(sim.nextInt(200)))
                val end = src.pos.toLong()
                user += nat.seeks + 1
                ok = ok && p.seek(0)
                ok = ok && p.playTo(sim.nextInt(200).toLong() * AU)
                val below = (end - (20 + sim.nextInt(250)).toLong() * AU).coerceAtLeast(0)
                userSeek(if (repeated) (end - (20 + sim.nextInt(60)).toLong() * AU).coerceAtLeast(0) else below, 700L)
            }
            // The class: into the first copy, and on past its end.
            if (repeated && mode != "tk") userSeek(first(), 700L)
            var frame = 0L
            for (round in 1..rounds) {
                if (!ok || p.errors.isNotEmpty()) break
                frame = if (round == 1 || sim.nextInt(3) > 0) (sim.nextDouble() * span).toLong() else minOf(span - 1, frame + sim.nextInt(20 * AU))
                val ms = minOf(frame * 1000 / 44100, trueMs - 3000).coerceAtLeast(0)
                user += nat.seeks + 1
                ok = p.seek(ms)
                val k = when (sim.nextInt(4)) { 0 -> 0; 1, 2 -> sim.nextInt(600); else -> sim.nextInt(4000) }
                if (ok && k > 0) ok = p.playTo(src.pos + k.toLong() * AU)
            }
        } catch (e: Throwable) {
            r.violations += "$name: $e"
        }
        p.t.shutdown(3000)
        waitFor(3000) { src.all.all { it.releases >= 1 } }
        if (!ok) r.violations += "$name: timeout"
        if (p.errors.isNotEmpty()) r.violations += "$name: ${p.errors}"
        if (src.all.any { it.releases != 1 }) r.violations += "$name: releases ${src.all.map { it.releases }}"
        r.take(src)
        // Each seek of the user after the length was known: the segments up to the next one.
        val segs = nat.segs.toList()
        val starts = segs.indices.filter { segs[it].idx in user }
        for ((j, a) in starts.withIndex()) {
            val chain = segs.subList(a, if (j + 1 < starts.size) starts[j + 1] else segs.size)
            r.userSeeks++
            if (chain.last().wrong > 0) r.undetected += "$name: $chain"
            else if (chain.any { it.wrong > 0 }) r.redone++
        }
    }
    return r
}

/** Lifecycle fuzz: random commands, faults and endings. Only [Found.violations] is asserted on. */
internal fun chaos(seeds: Iterable<Int>): Found {
    val r = Found()
    for (seed in seeds) {
        val s = SampleIndexPropertyTest().shapeOf(seed, Random(seed.toLong()))
        val nat = FlowNat()
        val all = ArrayList<FlowSource>()
        fun mk() = sourceOf("chaos seed $seed source ${all.size}", s).also { all += it; nat.src = it }
        var src = mk()
        val trueMs = src.total * 1000L / 44100
        val claimedMs = s.claimedUs / 1000
        if (Math.abs(trueMs - claimedMs) <= 300) continue
        r.shapes++
        val sim = Random(seed * 131L + 3)
        val log = ArrayList<String>()
        val p = FlowPlayer(src, nat)
        var known = false
        var ok = true
        try {
            p.load()
            ok = p.playTo(s.read.toLong() * AU)
            val steps = 6 + sim.nextInt(14)
            for (step in 1..steps) {
                if (!ok || p.errors.isNotEmpty()) break
                val roll = sim.nextInt(100)
                fun rndMs(): Long = when (sim.nextInt(8)) {
                    0 -> 0L
                    1 -> trueMs + 5000
                    2 -> maxOf(claimedMs, trueMs) + 1
                    3 -> minOf(claimedMs, trueMs) - 1
                    4 -> (src.pos.toLong() * 1000 / 44100 - sim.nextInt(3000)).coerceAtLeast(0)
                    else -> (sim.nextDouble() * trueMs).toLong()
                }
                when {
                    roll < 40 -> { val ms = rndMs(); log += "seek $ms"; ok = p.seek(ms) }
                    roll < 48 -> {
                        val a = rndMs()
                        val b = rndMs()
                        log += "seek2 $a $b"
                        val before = nat.seeks
                        src.wall = 0
                        p.t.seek(a)
                        p.t.seek(b)
                        ok = waitFor { nat.seeks >= before + 2 || p.errors.isNotEmpty() } && p.settle()
                    }
                    roll < 68 -> { val k = sim.nextInt(900); log += "play $k"; ok = p.playTo(src.pos + k.toLong() * AU) }
                    roll < 73 -> { log += "playEnd"; ok = p.playTo(src.total.toLong()) }
                    roll < 83 -> if (!known) { known = true; log += "length"; ok = p.lengthKnown() } else { log += "wake"; p.t.wake() }
                    roll < 87 -> { src.faulted = true; src.openFails = !src.openFails; log += "openFails=${src.openFails}" }
                    roll < 90 -> { src.faulted = true; src.openEmpty = !src.openEmpty; log += "openEmpty=${src.openEmpty}" }
                    roll < 93 -> { src.faulted = true; src.openBroken = !src.openBroken; log += "openBroken=${src.openBroken}" }
                    roll < 97 -> { val w = src.ixWitness; if (w != null) { src.faulted = true; w.broken = true; log += "witness broken" } }
                    else -> {  // another track: the old source is closed by the load
                        log += "load another"
                        val old = src
                        src = mk()
                        known = false
                        p.src = src
                        p.path = "b$step"
                        val latch = CountDownLatch(1)
                        p.t.load("b$step", 0) { latch.countDown() }
                        ok = latch.await(5, TimeUnit.SECONDS) && waitFor { old.closed }
                        ok = ok && p.playTo(sim.nextInt(400).toLong() * AU)
                    }
                }
            }
            // The ending: stop at once, after a seek that was not waited for, an unload, or an error of the read.
            when (sim.nextInt(5)) {
                0 -> { log += "end: seek+shutdown"; p.t.seek((sim.nextDouble() * trueMs).toLong()) }
                1 -> { log += "end: unload"; val l = CountDownLatch(1); p.t.unload { l.countDown() }; l.await(3, TimeUnit.SECONDS) }
                2 -> {
                    log += "end: read fails"
                    src.failRead = true
                    src.wall = 0
                    nat.capacity = Int.MAX_VALUE / 2
                    p.t.seek(0)
                    waitFor(3000) { p.errors.isNotEmpty() }
                    Thread.sleep(5)
                    p.errors.clear()
                }
                else -> log += "end: shutdown"
            }
        } catch (e: Throwable) {
            r.violations += "chaos seed $seed: $e $log"
        }
        p.t.shutdown(3000)
        waitFor(3000) { all.all { x -> x.closed && x.all.all { it.releases >= 1 } } }
        if (!ok) r.violations += "chaos seed $seed: timeout $log"
        // A probe that is broken when it is opened is a fault that may end the song; nothing else may.
        if (p.errors.isNotEmpty()) r.violations += "chaos seed $seed: ${p.errors} $log"
        for (x in all) {
            if (!x.closed) r.violations += "chaos seed $seed: not closed $log"
            if (x.all.any { it.releases != 1 }) r.violations += "chaos seed $seed: releases ${x.all.map { it.releases }} $log"
            r.take(x)
        }
    }
    return r
}

/**
 * The session sim of [SampleIndexPropertyTest] over the real [Checkpoints], without the transport: a resume, the
 * landing played 300 samples, and with [toTarget] on to the target; no place or astray is redone from 0 to the target.
 */
internal fun session(seeds: Iterable<Int>, toTarget: Boolean, rounds: Int = 20): Found {
    val r = Found()
    for (seed in seeds) {
        val s = SampleIndexPropertyTest().shapeOf(seed, Random(seed.toLong()))
        if (s.mapKind == "back") continue
        r.shapes++
        val src = sourceOf("session${if (toTarget) " to target" else ""} seed $seed", s)
        src.keepCheckpoints()
        while (src.main.au < s.read && src.feed()) {}
        val sim = Random(seed * 31L + 7)
        val span = src.total.toLong()
        var frame = 0L
        try {
            for (round in 1..rounds) {
                frame = if (round == 1 || sim.nextInt(3) > 0) (sim.nextDouble() * span).toLong() else minOf(span - 1, frame + sim.nextInt(20 * AU))
                val target = (frame / AU).toInt()
                r.userSeeks++
                val at = src.resumeAt(frame, -1)
                var redo = at <= 0  // no place, or back at the start
                if (!redo) {
                    var claimed = (at / AU).toInt()  // the sample of the file the decoder is taken to be on
                    var k = 0
                    while ((k < 300 || toTarget && claimed < target) && src.feed()) {
                        k++
                        claimed++
                        if (src.astray) {
                            redo = true
                            r.redone++
                            break
                        }
                    }
                }
                if (redo) {
                    src.seekTo(0)
                    while (src.main.au < minOf(s.file.size, target + 200) && src.feed()) {}
                }
            }
        } catch (e: Throwable) {
            r.violations += "session seed $seed: $e"
        }
        src.close()
        if (src.all.any { it.releases != 1 }) r.violations += "session seed $seed: releases ${src.all.map { it.releases }}"
        r.take(src)
    }
    return r
}
