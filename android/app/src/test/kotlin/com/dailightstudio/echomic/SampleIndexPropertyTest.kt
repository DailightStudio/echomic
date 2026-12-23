package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Random
import java.util.TreeMap
import java.util.TreeSet

/**
 * [SampleIndex.resume] against a brute-force oracle (.agent_handoff/waveform_search_redesign.md, step 3).
 *
 * 1500 seeded shapes of file (silences, copies of earlier parts, a read part that ends anywhere) and of seek map
 * (linear, a table of contents, VBRI steps; a container 50 to 200 % of the file; a false sync on landing in some).
 * Each shape gets 3 resumes on one index, so that the anchors of one are met by the next. The oracle does not
 * search: it seeks the fake at every step of a fine grid of times and so knows every sample a seek can land on,
 * and from the index which of those a run of [SampleIndex.RUN] hashes tells.
 *
 * Soundness is asked of every resume of every shape, strictly (P1 to P4). Closeness (P5) is asked of the shapes
 * that have nothing to confuse a search: no copy, no false sync, a map that is linear, a table of contents or steps. Where
 * the search does not meet it, [exemptWhy] says which class and why, and the count of that class has a ceiling.
 */
class SampleIndexPropertyTest {
    private val rate = 44100
    private val au = 1152
    private val warm = SampleIndex.warmFrames(rate)

    /** The drop bound of the contract (12 s), not the constant of the code: a code that widens it is to fail this. */
    private val DROP_MAX_US = 12_000_000L

    /** The extractor on a file of hashes, as the fake of [SampleIndexTest] has it (a seek labels the landing with its time). */
    private inner class Fake(val file: IntArray, val map: (Long) -> Long, val garbage: (Long) -> Boolean, start: Int) : SampleCursor {
        var at = start
        var calls = 0
        var seeks = 0
        var lastSeekUs = -1L
        /** Every seek: the time asked and the sample it landed on (cleared by the test before a resume). */
        val log = ArrayList<LongArray>()
        private var junk = false
        private var basisUs = 0L
        private var basisAt = 0

        override fun seekTo(us: Long) {
            calls++
            seeks++
            at = map(us).coerceIn(0L, file.size.toLong()).toInt()
            basisUs = us
            basisAt = at
            lastSeekUs = us
            log += longArrayOf(us, at.toLong())
            junk = garbage(us)
        }

        override fun timeUs(): Long {
            calls++
            return if (at >= file.size) -1L else basisUs + (at - basisAt) * au * 1_000_000L / rate
        }

        override fun hash(): Int {
            calls++
            return if (junk || at >= file.size) FALSE_SYNC else file[at]
        }

        override fun advance() {
            calls++
            if (junk) junk = false else at++
        }

        /** As an extractor that read in order from the start as far as [n]: the times of no earlier seek. */
        fun fromStart(n: Int) {
            at = n
            basisUs = 0
            basisAt = 0
            junk = false
        }
    }

    private fun music(i: Int) = i * -1640531527
    private val FALSE_SYNC = 0x5ca1ab1e
    private val SILENCE = 7

    private fun timeOf(sample: Int) = sample.toLong() * au * 1_000_000L / rate

    private fun linear(claimedUs: Long, n: Int): (Long) -> Long = { us -> us * n / claimedUs }

    /** 100 knots, never going back (and flat in some places: nothing checks a table of contents). */
    private fun toc(claimedUs: Long, n: Int, rnd: Random): (Long) -> Long {
        val knots = 100
        val w = DoubleArray(knots - 1) { if (rnd.nextInt(10) == 0) 0.0 else 0.2 + rnd.nextDouble() * 3 }
        w[rnd.nextInt(w.size)] += 1.0
        val sum = w.sum()
        val ts = LongArray(knots) { it * claimedUs / (knots - 1) }
        val ss = LongArray(knots)
        var acc = 0.0
        for (k in 1 until knots) {
            acc += w[k - 1]
            ss[k] = (acc / sum * n).toLong()
        }
        return { us ->
            var k = 1
            while (k < knots - 1 && us >= ts[k]) k++
            ss[k - 1] + (us - ts[k - 1]) * (ss[k] - ss[k - 1]) / (ts[k] - ts[k - 1])
        }
    }

    /** VBRI: [k] segments of the same time, a seek lands on the start of the one it is in. */
    private fun steps(claimedUs: Long, n: Int, k: Int): (Long) -> Long = { us -> (us * k / claimedUs) * n / k }

    /** A table of contents nobody checked: the sample goes back as the time grows. */
    private fun back(claimedUs: Long, n: Int): (Long) -> Long = { us -> n - 1 - us * n / claimedUs }

    internal class Shape(
        val seed: Int,
        val n: Int,
        val lead: Int,
        val read: Int,
        val file: IntArray,
        val silences: List<IntArray>,
        val copies: List<IntArray>,
        val percent: Int,
        val mapKind: String,
        val garbageKind: String,
        val map: (Long) -> Long,
        val garbage: (Long) -> Boolean,
        val claimedUs: Long,
    ) {
        /** No copy, no false sync, a map that is linear or a table of contents: nothing to confuse a search. */
        val clean get() = copies.isEmpty() && garbageKind == "none" && (mapKind == "linear" || mapKind == "toc" || mapKind == "steps")

        val classes: List<String>
            get() = buildList {
                add(mapKind)
                if (copies.isNotEmpty()) add("copies")
                if (garbageKind != "none") add("garbage")
                if (silences.isNotEmpty()) add("silence")
                if (clean) add("clean")
            }

        override fun toString() = "seed $seed: n=$n lead=$lead read=$read $mapKind at $percent % garbage=$garbageKind " +
            "silences=${silences.joinToString { "${it[0]}+${it[1]}" }} copies=${copies.joinToString { "${it[0]}->${it[1]}+${it[2]}" }}"
    }

    internal fun shapeOf(seed: Int, rnd: Random, longCopy: Boolean = false): Shape {
        val n = 2000 + rnd.nextInt(10_001)
        val lead = rnd.nextInt(4)
        val read = SampleIndex.RUN + 1 + rnd.nextInt(n - SampleIndex.RUN)
        val file = IntArray(n) { music(it) }
        val silences = ArrayList<IntArray>()
        repeat(rnd.nextInt(5)) {
            val len = minOf(n, maxOf(1, StrictMath.exp(rnd.nextDouble() * StrictMath.log(5000.0)).toInt()))
            val at = rnd.nextInt(n - len + 1)
            for (i in at until at + len) file[i] = SILENCE
            silences += intArrayOf(at, len)
        }
        val copies = ArrayList<IntArray>()
        repeat(rnd.nextInt(3)) {
            val len = 8 + rnd.nextInt(493)
            val dst = len + rnd.nextInt(n - 2 * len + 1)
            val src = rnd.nextInt(dst - len + 1)
            for (i in 0 until len) file[dst + i] = file[src + i]
            copies += intArrayOf(src, dst, len)
        }
        // In one shape of three, what was not read holds silence and copies of what was: a seek that lands there
        // reads runs the index has (weak ones of silence, strong ones of the copies) and is on a place that is not in
        // it. Drawn apart from [rnd], so that the rest of the shape is what it would be.
        val tail = Random(seed * 104729L + 5)
        if (read in 400..n - 700 && tail.nextInt(3) == 0) {
            val inLen = 20 + tail.nextInt(180)
            val inAt = tail.nextInt(read - inLen - SampleIndex.RUN)
            for (i in inAt until inAt + inLen) file[i] = SILENCE
            silences += intArrayOf(inAt, inLen)
            var at = read + tail.nextInt(100)
            repeat(1 + tail.nextInt(3)) {
                val len = 20 + tail.nextInt(300)
                if (at + len < n) {
                    if (tail.nextBoolean()) {
                        for (i in at until at + len) file[i] = SILENCE
                        silences += intArrayOf(at, len)
                    } else {
                        val src = tail.nextInt(read - len)
                        for (i in 0 until len) file[at + i] = file[src + i]
                        copies += intArrayOf(src, at, len)
                    }
                    at += len + tail.nextInt(60)
                }
            }
        }
        // Fixes 5, item 1: a copy of 600 to 3000 samples, longer than what the index counts on (COPY_REACH, 600; the
        // copies above are 500 at most). In one of two the stretch ends about where the read part does, and the copy
        // is past it (a landing on the copy, read on past the end of the index, is the case the reach is a bet on).
        // Drawn apart from [rnd] and [tail]: the rest of the shape is what it would be.
        if (longCopy) {
            val lc = Random(seed * 15485863L + 3)
            val len = LONG_COPY_MIN + lc.nextInt(2400)
            if (n >= 2 * len + 100) {
                val src = if (lc.nextBoolean()) lc.nextInt(n - 2 * len + 1) else maxOf(0, minOf(n - 2 * len, read - len - 30 + lc.nextInt(100)))
                val dst = src + len + lc.nextInt(n - src - 2 * len + 1)
                for (i in 0 until len) file[dst + i] = file[src + i]
                copies += intArrayOf(src, dst, len)
            }
        }
        val percent = 50 + rnd.nextInt(151)
        val claimedUs = timeOf(n) * percent / 100
        val kind = rnd.nextInt(4)
        val mapKind = listOf("linear", "toc", "steps", "back")[kind]
        val map = when (kind) {
            0 -> linear(claimedUs, n)
            1 -> toc(claimedUs, n, rnd)
            2 -> steps(claimedUs, n, 20 + rnd.nextInt(181))
            else -> back(claimedUs, n)
        }
        val garbageKind = if (rnd.nextInt(10) == 0) listOf("every landing", "some landings")[rnd.nextInt(2)] else "none"
        val garbage: (Long) -> Boolean = when (garbageKind) {
            "every landing" -> { t -> t > 0 }
            "some landings" -> { t -> t > 0 && (((t * -7046029254386353131L) ushr 33) and 1L) == 0L }
            else -> { _ -> false }
        }
        return Shape(seed, n, lead, read, file, silences, copies, percent, mapKind, garbageKind, map, garbage, claimedUs)
    }

    /**
     * Every index sample a seek can land on, and read as a strong landing (what the contract says: [SampleIndex.RUN]
     * pairwise distinct hashes, in the index once, and the first not like the one before it, which is the end of a
     * silence). The fake is seeked at every quarter sample of the container's time, 10 % past it. A seek lands on
     * [L] and, where there is no false sync, the run may also be read from [L] + 1; with one, from [L] only.
     */
    private fun reachable(s: Shape, idx: IntArray): BooleanArray {
        val size = idx.size
        val ok = BooleanArray(maxOf(0, size - SampleIndex.RUN + 1))
        if (ok.isEmpty()) return ok
        val count = HashMap<Long, Int>()
        val key = LongArray(ok.size)
        for (p in ok.indices) {
            var k = 0L
            for (m in 0 until SampleIndex.RUN) k = k * 1_000_003L + idx[p + m]
            key[p] = k
            count[k] = (count[k] ?: 0) + 1
        }
        fun strong(p: Int): Boolean {
            if (p !in ok.indices) return false
            for (a in 0 until SampleIndex.RUN) for (b in a + 1 until SampleIndex.RUN) if (idx[p + a] == idx[p + b]) return false
            return count[key[p]] == 1 && !(p > 0 && idx[p - 1] == idx[p])
        }
        val step = maxOf(1L, s.claimedUs / (4L * s.n))
        var t = 0L
        val end = s.claimedUs * 11 / 10
        while (t <= end) {
            val landed = s.map(t).coerceIn(0L, s.n.toLong()).toInt() - s.lead
            if (landed >= 0) {
                if (strong(landed)) ok[landed] = true
                if (!s.garbage(t) && strong(landed + 1)) ok[landed + 1] = true
            }
            t += step
        }
        return ok
    }

    private class Stats {
        val shapes = TreeMap<String, Int>()
        val resumes = TreeMap<String, IntArray>()  // per class: resumes, found, not known, suppressed, P5 asked, P5 exempt
        var aliased = 0
        var aliasedAstray = 0
        var aliasedUnseen = 0
        var searched = 0
        var maxCalls = 0
        var maxProbes = 0
        var edgeAsked = 0
        var p5Asked = 0
        var provAsked = 0
        var grown = 0
        var playedOn = 0
        var taken = 0
    }

    /**
     * P5 is not met by the search in two classes, which are named here with their reasons and counted together (see
     * the test for the ceiling). Nothing in them is unsound: P1 to P4 are asked of them like of the rest, and a
     * resume that answers [SampleIndex.NOT_KNOWN] there is accepted: the caller starts from 0, as it does for any
     * target the search does not find a place for.
     *
     * The silence edge: the nearest checkpoint the seeks can reach ([best]) is the last run before a silence that
     * covers the limit [g] (every sample after the run's own first silent one up to [g] is silence). A seek lands on
     * that run only in a window of a few samples of seek time, with silence of hundreds of samples on one side, and
     * the other silences of the file make most probes say nothing, so [SampleIndex.PROBES_MAX] runs out (it ends on
     * a run a few samples before it, which is a safe checkpoint, or on none).
     *
     * (What is left of these classes is the borderline: a checkpoint a sample or two outside [SampleIndex.WINDOW_US],
     * and a map of steps that has one landing for the checkpoint.)
     *
     * Steps over a silence: a map of segments (VBRI) lands on one sample per segment, and a silence lies between
     * the nearest checkpoint and [g]. The landing before the silence reads a run that has a few silent samples
     * at its end: it is in the index once, but it is no checkpoint (a weak anchor, at or before [g]). The search
     * then looks after it, where the landings are in the silence (they say nothing) and the first checkpoint is
     * past [g], and does not look before it, where the nearest checkpoint is. Looking before every weak anchor that
     * is at or before [g] costs probes the other shapes need (two tests of [SampleIndexTest] fail with it).
     */
    private fun exemptWhy(s: Shape, idx: IntArray, best: Int, g: Int, prov: Int): String? {
        if (best + SampleIndex.RUN > prov) return PROVISIONAL
        if (silenceEdge(idx, best, g)) return "the nearest checkpoint is the run before a silence that covers the limit"
        if (s.mapKind == "steps") {
            for (q in best + SampleIndex.RUN..g) if (idx[q] == SILENCE) return "steps, and a silence between the nearest checkpoint and the limit"
        }
        return null
    }

    private fun silenceEdge(idx: IntArray, best: Int, g: Int): Boolean {
        if (best + SampleIndex.RUN > g) return false
        for (q in best + SampleIndex.RUN..g) if (idx[q] != SILENCE) return false
        return true
    }

    /** The run of [SampleIndex.RUN] hashes at [p] is in [idx] once, its samples differ, and the one before is not its first. */
    private fun strongRun(idx: IntArray, p: Int): Boolean {
        val r = SampleIndex.RUN
        for (a in 0 until r) for (b in a + 1 until r) if (idx[p + a] == idx[p + b]) return false
        if (p > 0 && idx[p - 1] == idx[p]) return false
        var count = 0
        for (i in 0..idx.size - r) {
            var m = 0
            while (m < r && idx[i + m] == idx[p + m]) m++
            if (m == r) count++
        }
        return count == 1
    }

    /**
     * The run of [SampleIndex.RUN] hashes the file has at [at] is somewhere in [idx]. (A probe is read from its first or
     * its second sample: AOSP takes a header at the landing unchecked, so the first may be a false sync. A landing one
     * sample before a copy is that, and the search cannot tell.)
     */
    private fun inIndex(s: Shape, idx: IntArray, at: Int): Boolean {
        val r = SampleIndex.RUN
        if (at + r > s.n) return false
        for (i in 0..idx.size - r) {
            var m = 0
            while (m < r && idx[i + m] == s.file[at + m]) m++
            if (m == r) return true
        }
        return false
    }

    private fun field(name: String) = SampleIndex::class.java.getDeclaredField(name).also { it.isAccessible = true }
    private val hashesField = field("hashes")
    private val timesField = field("times")
    private val provFromField = field("provFrom")
    private fun provFromOf(index: SampleIndex) = provFromField.getInt(index)
    private val usedPField = field("usedP")
    private fun usedPOf(index: SampleIndex) = usedPField.getInt(index)

    private val failures = ArrayList<String>()
    private val p5Failures = TreeMap<String, ArrayList<String>>()
    private val stats = Stats()

    private fun fail(s: Shape, round: Int, what: String) {
        failures += "$s, resume $round: $what"
    }

    /**
     * [witness]: the harness does what [Checkpoints] does (see [SampleIndex.witness]): a resume that is asked while the
     * index is read to its end searches and places with the probe, and the extractor that stood at the end of the index
     * stays there as the witness; the probe becomes the decoder's. Without it, the decoder's extractor is placed.
     * A target past the witness is read on with it ([SampleIndex.takeWitness]). [seekFirst]: a seek was made before
     * the length of the file was known, and [Checkpoints.holdWitness] left the witness before the first resume.
     */
    private fun runShape(seed: Int, longCopy: Boolean = false, witness: Boolean = false, seekFirst: Boolean = false) {
        val rnd = Random(seed.toLong())
        val s = shapeOf(seed, rnd, longCopy)

        for (c in s.classes) stats.shapes.merge(c, 1, Int::plus)
        val index = SampleIndex(lead = s.lead)
        var idx = s.file.copyOfRange(s.lead, s.read)
        for (i in s.lead until s.read) index.fed(s.file[i], timeOf(i))
        var size = idx.size
        var times = LongArray(size) { timeOf(it + s.lead) }
        // What the index holds, as it holds it: the decoder reads on from a checkpoint, and what it appends is not
        // always the file's prefix (a copy was taken for its original).
        fun sync() {
            size = index.size
            idx = (hashesField.get(index) as IntArray).copyOf(size)
            times = (timesField.get(index) as LongArray).copyOf(size)
        }
        val play = Random(seed * 104723L + 29)  // apart from rnd and growth: what they draw is what it was
        var main = Fake(s.file, s.map, s.garbage, s.read)
        var probe = Fake(s.file, s.map, s.garbage, 0)
        var spare: Fake? = null  // a witness the index dropped: the next probe
        var wit: Fake? = null
        if (seekFirst) {
            index.witness = main
            wit = main
            main = Fake(s.file, s.map, s.garbage, 0)
            index.lost()
        }
        var reach = if (s.clean) reachable(s, idx) else BooleanArray(0)
        val growth = Random(seed * 7919L + 13)  // apart from rnd: the shapes and the targets are what they were
        var read = s.read
        val span = s.n.toLong() * au
        var frame = 0L
        var from = -1L
        for (round in 1..3) {
            if (round > 1 && read < s.n && growth.nextInt(2) == 0) {
                // The decoder read on from 0, and the index grew: what the anchors said of it may not be true now.
                read += 1 + growth.nextInt(s.n - read)
                index.atStart()
                for (i in 0 until read) index.fed(s.file[i], timeOf(i))
                main.fromStart(read)
                sync()
                if (s.clean) reach = reachable(s, idx)
                stats.grown++
            }
            if (round == 1 || rnd.nextInt(3) > 0) {
                frame = (rnd.nextDouble() * span).toLong()
                from = if (rnd.nextBoolean()) -1L else (rnd.nextDouble() * span).toLong()
            } else {
                frame += rnd.nextInt(10 * au)  // near the one before: the anchors are met
            }
            val targetUs = frame * 1_000_000L / rate
            var g = size - SampleIndex.RUN
            while (g >= 0 && times[g] > targetUs - SampleIndex.WARM_US) g--
            val forward = from in 0..frame
            val fromUs = if (forward) from * 1_000_000L / rate else Long.MIN_VALUE
            val suppressed = g < 0 || times[g] - SampleIndex.WINDOW_US <= 0 ||
                (forward && times[g] - SampleIndex.WINDOW_US < fromUs)

            if (wit != null && index.witness == null) {  // the index dropped it
                spare = wit
                wit = null
            }
            val w = wit
            if (w != null && w.at != s.lead + index.size) fail(s, round, "the witness is on ${w.at}, the index ends at ${s.lead + index.size}")
            val taken = if (wit != null) index.takeWitness(frame, rate, from) else SampleIndex.NOT_KNOWN
            if (taken >= 0) {
                main = wit!!
                wit = null
                stats.taken++
                // P1 and P3: it is on the sample the frame says, past all of the index, and not past the target or before [from].
                if (taken > frame || (forward && taken <= from)) fail(s, round, "frame $frame from $from -> $taken: taken over past the target, or not past from")
                if (taken - warm != main.at.toLong() * au || main.at != s.lead + size) {
                    fail(s, round, "frame $frame from $from -> $taken: the extractor is on ${main.at}, the frame says ${(taken - warm) / au}")
                }
            }
            val m0 = main.calls
            val p0 = probe.calls
            val ps0 = probe.seeks
            val at0 = main.at
            val stays = witness && index.readToEnd && taken < 0
            if (stays && main.at != s.lead + index.size) fail(s, round, "readToEnd, and the extractor is on ${main.at}, the index ends at ${s.lead + index.size}")
            val mainWas = main
            val probeWas = probe
            probeWas.log.clear()
            val got = if (taken >= 0) taken else try {
                index.resume(probe, if (stays) probe else main, frame, rate, from)
            } catch (e: Throwable) {
                fail(s, round, "threw $e")
                continue
            }
            val calls = mainWas.calls - m0 + probeWas.calls - p0
            var probes = probeWas.seeks - ps0
            if (stays && got >= 0) {
                probes--  // the seek that put it on the place is not a probe
                index.witness = main
                val dropped = wit ?: spare
                wit = main
                main = probe
                probe = dropped ?: Fake(s.file, s.map, s.garbage, 0)
                spare = null
            }
            // Nor are those that check a probe whose read was short: of the start, and (where the budget has room and the
            // start reads a run) of the start, the lowest such time again and the start. The search never asks for 0.
            val ends = s.file.size.toLong()
            val seeks = probeWas.log.map { it[0] }
            if (got < 0 && seeks.lastOrNull() == 0L && probeWas.log.any { it[1] > ends - SampleIndex.RUN }) {
                val k = seeks.size - 3
                probes -= if (k > 0 && seeks[k] == 0L && seeks[k + 1] in seeks.take(k)) 3 else seeks.size - 1 - seeks.indexOfLast { it != 0L }
            }
            stats.maxCalls = maxOf(stats.maxCalls, calls)
            stats.maxProbes = maxOf(stats.maxProbes, probes)
            val where = "frame $frame from $from -> $got"
            // P4, the budget.
            if (calls > SampleIndex.CURSOR_BUDGET) fail(s, round, "$where: $calls cursor calls")
            if (probes > SampleIndex.PROBES_MAX) fail(s, round, "$where: $probes probes")
            // Contract 1: no search at all.
            if (suppressed && taken < 0) {
                if (got != SampleIndex.NOT_KNOWN || calls != 0) fail(s, round, "$where: no search was due, $calls calls")
                for (c in s.classes) stats.resumes.getOrPut(c) { IntArray(6) }.let { it[0]++; it[3]++ }
                continue
            }
            if (taken < 0) stats.searched++
            var found = got >= 0
            when {
                got == SampleIndex.LOST -> fail(s, round, "$where: LOST, and the extractors are the same")
                got == SampleIndex.NOT_KNOWN -> {
                    // P2
                    if (main.calls != m0 || main.at != at0) fail(s, round, "$where: NOT_KNOWN moved the decoder's extractor")
                }
                got < 0 -> fail(s, round, "$where: not a return code")
            }
            var p = -1
            if (found && taken < 0) {
                // P3
                if (got > frame || got == 0L) fail(s, round, "$where: past the target, or 0")
                val f = got - warm
                if (f % au != 0L || f / au - s.lead !in 0..size - SampleIndex.RUN) {
                    fail(s, round, "$where: not the frame of an index sample")
                    found = false
                } else {
                    p = (f / au).toInt() - s.lead
                    if (p > g) fail(s, round, "$where: sample $p is past the checkpoint limit $g")
                    if (times[p] > targetUs - SampleIndex.WARM_US) fail(s, round, "$where: a checkpoint after the target")
                    if (times[g] - times[p] > DROP_MAX_US) fail(s, round, "$where: dropped ${(times[g] - times[p]) / 1000} ms")
                    if (forward && times[p] < fromUs) fail(s, round, "$where: not past from")
                    val inside = targetUs - SampleIndex.WARM_US <= times[size - SampleIndex.RUN]
                    if (inside && targetUs - times[p] > DROP_MAX_US + SampleIndex.WARM_US + timeOf(1)) {
                        fail(s, round, "$where: dropped ${(targetUs - times[p]) / 1000} ms of a target in the read part")
                    }
                    // The run the checkpoint is is in the index once (its samples differ, and it is not the end of a silence).
                    if (!strongRun(idx, p)) fail(s, round, "$where: the run at sample $p is not a strong one in the index")
                    // P1, soundness: the extractor is on the sample the frame says.
                    if (main.at != p + s.lead) {
                        var same = s.copies.isNotEmpty()
                        for (m in 0 until SampleIndex.RUN) {
                            if (main.at + m >= s.n || s.file[main.at + m] != s.file[p + s.lead + m]) same = false
                        }
                        if (!same) {
                            fail(s, round, "$where: the extractor is on ${main.at}, the frame says ${p + s.lead}")
                        } else if (main.at >= s.lead && main.at - s.lead + SampleIndex.RUN <= size) {
                            // The copy is in the index: the run would be in it twice. Only what was not read (or the lead) is a copy.
                            fail(s, round, "$where: the extractor is on ${main.at}, in the index, the frame says ${p + s.lead}")
                        } else {
                            stats.aliased++
                            // A probe at an earlier time that landed past what was read, on a run the index does not hold, says
                            // the later seek lands past it too (the map does not go back): the search has a past anchor below
                            // it, and does not answer with a place in the index.
                            if (s.mapKind != "back" && s.garbageKind == "none") for (l in probeWas.log) {
                                if (l[0] < main.lastSeekUs && l[1] >= s.lead + size && !inIndex(s, idx, l[1].toInt()) && !inIndex(s, idx, l[1].toInt() + 1)) {
                                    fail(s, round, "$where: the extractor is on the unread ${main.at}, and a probe at ${l[0]} us, " +
                                        "before the seek at ${main.lastSeekUs} us, landed on the unread ${l[1]}")
                                    break
                                }
                            }
                            checkAstray(s, round, index, idx, p, main.at - s.lead)
                        }
                    }
                }
            }
            // P5, closeness, of a shape with nothing to confuse a search.
            var asked = false
            var exempted = false
            if (s.clean) {
                var best = -1
                for (q in minOf(g, reach.size - 1) downTo 0) {
                    if (times[g] - times[q] > DROP_MAX_US) break
                    if (forward && times[q] < fromUs) break
                    if (reach[q]) {
                        best = q
                        break
                    }
                }
                if (best >= 0 && times[g] - times[best] <= SampleIndex.WINDOW_US) {
                    asked = true
                    stats.p5Asked++
                    val kind = exemptWhy(s, idx, best, g, provFromOf(index))
                    if (kind == PROVISIONAL) stats.provAsked++ else if (kind != null) stats.edgeAsked++
                    val good = taken >= 0 || found && p >= 0 && times[g] - times[p] <= SampleIndex.WINDOW_US
                    if (!good) {
                        val why = exemptWhy(s, idx, best, g, provFromOf(index))
                        val msg = "$s, resume $round: frame $frame from $from -> $got, nearest reachable ${times[g] - times[best]} ms " +
                            "before the limit" + (if (p >= 0) ", found ${times[g] - times[p]} ms" else "")
                        if (why == null) p5Failures.getOrPut("unexplained") { ArrayList() } += msg
                        else {
                            p5Failures.getOrPut(why) { ArrayList() } += msg
                            exempted = true
                        }
                    }
                }
            }
            for (c in s.classes) {
                val r = stats.resumes.getOrPut(c) { IntArray(6) }
                r[0]++
                if (found) r[1]++ else r[2]++
                if (asked) r[4]++
                if (exempted) r[5]++
            }
            // The decoder plays on from the checkpoint, and the index grows by what it reads (the next resume is asked
            // of that index): past the end of it, and in a shape with a copy, what follows a copy is appended too.
            if (found && !index.astray && play.nextInt(3) > 0) {
                var k = play.nextInt(if (longCopy) 4000 else 1500)  // the long shapes also play on for minutes: the samples that follow are what a later resume meets

                while (k-- > 0 && main.timeUs() >= 0 && !index.astray) {
                    index.fed(main.hash(), main.timeUs())
                    main.advance()
                }
                if (index.size > size) stats.playedOn++
                sync()
                if (s.clean) reach = reachable(s, idx)
            }
        }
    }

    /**
     * The extractor is on an unread copy of what the index holds at [p] (it is at [q] in the index's samples): the
     * bytes cannot tell. What follows does: fed on from there, the first sample that is not what follows [p] sets
     * [SampleIndex.astray], and not before.
     */
    private fun checkAstray(s: Shape, round: Int, index: SampleIndex, idx: IntArray, p: Int, q: Int) {
        var k = 0
        while (q + k + s.lead < s.n && p + k < idx.size && s.file[q + k + s.lead] == idx[p + k]) k++
        if (q + k + s.lead >= s.n || p + k >= idx.size) {
            stats.aliasedUnseen++  // the file or the index ends first: nothing to compare with
            return
        }
        for (i in 0 until k) {
            index.fed(s.file[q + i + s.lead], 0L)
            if (index.astray) {
                fail(s, round, "astray after $i samples of a copy, which are the same as what follows the original")
                return
            }
        }
        index.fed(s.file[q + k + s.lead], 0L)
        if (!index.astray) fail(s, round, "the copy went on past its end by $k samples and astray was not set")
        else stats.aliasedAstray++
    }

    /**
     * The session: the index grows as the decoder plays, and a seek that ended astray is redone from 0 as far as the
     * target (what MrTransport does), over and over. A seek that landed on an unread copy lands there again: what was
     * learned of it is kept, and a shape does not go astray at the same copy again and again (2342 did it 6 times,
     * 682 8 times, before). Played on from the landing, a landing that is not what the frame says is astray at the
     * first sample that is not what follows the checkpoint. With a witness that may be far on, past the end of the
     * index: the session plays on to it, or to the end of the stream.
     */
    @Test fun aSessionDoesNotGoAstrayAtTheSameCopyAgain() = sessionSweep(witness = false)

    @Test fun aSessionWithAWitnessDoesNotGoAstrayAtTheSameCopyAgain() = sessionSweep(witness = true)

    /**
     * The session with a witness, each landing played on for 300 samples only, as the one without: seeks that follow each
     * other closely. Playing on to astray reads much more of the file and passes what this one fails (a copy forgotten
     * as soon as its last run was read again).
     */
    @Test fun aSessionWithAWitnessAndShortPlayDoesNotGoAstrayAtTheSameCopyAgain() = sessionSweep(witness = true, playOn = false)

    private fun sessionSweep(witness: Boolean, playOn: Boolean = witness) {
        val r = runSession(SESSION_SEEDS, witness, playOn)
        val astrays = r.astrays
        val shapes = r.shapes
        val silentShapes = r.silentShapes
        println("session: astray $astrays in ${r.shapesAstray} shapes, most ${r.most} in one, on the right place ${r.wrongAstray}")
        println("session: wrong place, not astray: ${r.silentWrong} resumes in ${silentShapes.size} of $shapes shapes")
        assertTrue("a shape went astray more than once again: ${r.worst}", r.worst.isEmpty())
        assertTrue("astray again from the same landing: ${r.repeated.take(10)}", r.repeated.isEmpty())
        val astrayRate = if (playOn) SESSION_WITNESS_ASTRAY_RATE else if (witness) SESSION_SHORT_ASTRAY_RATE else SESSION_ASTRAY_RATE
        val silentRate = if (playOn) SESSION_WITNESS_SILENT_RATE else if (witness) SESSION_SHORT_SILENT_RATE else SESSION_SILENT_RATE
        if (playOn) assertEquals("wrong place, not astray, at the end of the stream with a witness there", 0, r.silentWitnessed)
        assertTrue("astray $astrays times in $shapes shapes", astrays <= astrayRate * shapes)
        assertTrue("wrong place, not astray, in ${silentShapes.size} of $shapes shapes: ${silentShapes.sorted().take(20)}", silentShapes.size <= silentRate * shapes)
    }

    private class SessionResult(
        val astrays: Int, val shapesAstray: Int, val wrongAstray: Int, val shapes: Int, val silentWrong: Int,
        val silentShapes: Set<Int>, val most: Int, val worst: List<String>, val repeated: List<String>,
        val silentWitnessed: Int,
    )

    private fun runSession(seeds: Iterable<Int>, witness: Boolean = false, playOn: Boolean = witness): SessionResult {
        var astrays = 0
        var shapesAstray = 0
        var wrongAstray = 0
        var shapes = 0
        var silentWrong = 0
        var silentWitnessed = 0
        val silentShapes = HashSet<Int>()
        var most = 0
        val worst = ArrayList<String>()
        val repeated = ArrayList<String>()
        for (seed in seeds) {
            val rnd = Random(seed.toLong())
            val s = shapeOf(seed, rnd)
            if (s.mapKind == "back") continue
            shapes++
            val sim = Random(seed * 31L + 7)
            val index = SampleIndex(lead = s.lead)
            for (i in s.lead until s.read) index.fed(s.file[i], timeOf(i))
            var main = Fake(s.file, s.map, s.garbage, s.read)
            var probe = Fake(s.file, s.map, s.garbage, 0)
            var spare: Fake? = null
            var wit: Fake? = null
            val span = s.n.toLong() * au
            var frame = 0L
            var mine = 0
            val atLanding = HashMap<Int, Int>()  // astrays by the sample the extractor was put on
            for (round in 1..SESSION_ROUNDS) {
                frame = if (round == 1 || sim.nextInt(3) > 0) (sim.nextDouble() * span).toLong() else minOf(span - 1, frame + sim.nextInt(20 * au))
                val target = (frame / au).toInt()
                if (wit != null && index.witness == null) {
                    spare = wit
                    wit = null
                }
                val taken = if (wit != null) index.takeWitness(frame, rate) else SampleIndex.NOT_KNOWN
                if (taken >= 0) {
                    main = wit!!
                    wit = null
                }
                val stays = witness && index.readToEnd && taken < 0
                val got = if (taken >= 0) taken else index.resume(probe, if (stays) probe else main, frame, rate, -1)
                if (stays && got >= 0) {
                    index.witness = main
                    val dropped = wit ?: spare
                    wit = main
                    main = probe
                    probe = dropped ?: Fake(s.file, s.map, s.garbage, 0)
                    spare = null
                }
                var astray = false
                val rightPlace = if (taken >= 0) main.at.toLong() * au == taken - warm
                    else got >= 0 && main.at == usedPOf(index) + s.lead
                val landing = main.at
                if (got >= 0) {
                    var k = 0
                    // With a witness a wrong place shows at the first sample that is not the file's, however far on: with
                    // [playOn], play on to there, or to the end of the stream.
                    while ((playOn || k < 300) && main.timeUs() >= 0) {
                        index.fed(main.hash(), main.timeUs())
                        main.advance()
                        k++
                        if (index.astray) {
                            astray = true
                            break
                        }
                    }
                }
                if (got >= 0 && !rightPlace && !astray) {  // the extractor is not where the index says it is, and nothing shows it
                    silentWrong++
                    silentShapes += seed
                    if (index.witness != null) silentWitnessed++
                }
                if (astray) {
                    mine++
                    astrays++
                    atLanding.merge(landing, 1, Int::plus)
                    if (rightPlace) {  // the extractor was on the place the frame says, and the index held other samples after it
                        wrongAstray++
                        if (System.getProperty("showWrong") != null) println("wrong astray: seed $seed round $round")
                    }
                }
                if (got < 0 || astray) {  // the decoder redoes the seek from 0, as far as the target and a little past it
                    index.atStart()
                    val end = minOf(s.n, target + 200)
                    for (i in 0 until end) index.fed(s.file[i], timeOf(i))
                    main.fromStart(end)
                }
            }
            if (mine > 0) shapesAstray++
            if (mine > 0 && System.getProperty("sessionLog") != null) println("SESS $seed $mine")
            most = maxOf(most, mine)
            if (mine > 2) worst += "seed $seed: $mine"
            for ((landing, k) in atLanding) {
                if (k > 1) repeated += "seed $seed: $k at sample $landing"
            }
        }
        return SessionResult(astrays, shapesAstray, wrongAstray, shapes, silentWrong, silentShapes, most, worst, repeated, silentWitnessed)
    }

    /**
     * The session sim on two shapes that are wrong in place and silent, and still are after the crossing confirmation
     * (26 resumes): landings on unread copies that no probe tells apart. With a witness, played on to the end of the
     * stream, none is. Not in [SESSION_PINNED] until they are 0 without one.
     */
    @Test fun sessionWrongPlaceSeedsWithAWitness() {
        val r = runSession(listOf(20000, 29168), witness = true)
        println("sessionWrongPlaceSeedsWithAWitness: ${r.silentWrong} resumes in ${r.silentShapes.size} shapes ${r.silentShapes.sorted()}")
        assertEquals("resumes on the wrong place, not astray", 0, r.silentWrong)
    }

    @Test fun sessionWrongPlaceSeeds() {
        val r = runSession(listOf(20000, 29168))
        println("sessionWrongPlaceSeeds: ${r.silentWrong} resumes in ${r.silentShapes.size} shapes ${r.silentShapes.sorted()}")
        assertTrue("more than the 26 resumes known: ${r.silentWrong}", r.silentWrong <= 26)
    }

    /**
     * Fixes 6, step 1. A copy that ends in a silence: its last run was in the index many times already, so the index
     * growing is not "the copy has been read". Forgetting it let the same landing go astray again (2 at HEAD).
     */
    @Test fun aCopyThatEndsInASilenceIsNotMetAgainAfterTheIndexGrew() {
        val r = runSession(listOf(12164))
        assertEquals("astray in seed 12164", 1, r.astrays)
    }

    /**
     * Fixes 4, step 3. In this shape a probe lands on an unread full run that is nowhere in the index, with an anchor
     * above it on a copy; it must still be taken for past what was read, or a later seek on another copy is taken.
     */
    @Test fun aProbePastWhatWasReadIsPastWithAnAnchorAboveIt() {
        runShape(46709)
        assertTrue("soundness, ${failures.size} failures: " + failures.take(5).joinToString(", "), failures.isEmpty())
    }

    /**
     * Fixes 4, step 4. 26022: weak anchors between the bounds that may be at or before the target are no point of the
     * gap, so the probes were pushed down toward A. 8618: the silence's candidates straddle the target, and the
     * search never looked in the largest gap, just above it. Both must end within reach of the nearest checkpoint.
     */
    @Test fun theGapProbesLookWhereTheCheckpointsMayBe() {
        for (seed in listOf(8618, 26022)) runShape(seed)
        assertTrue("soundness, ${failures.size} failures: " + failures.take(5).joinToString(", "), failures.isEmpty())
        // 26022 is left with the provisional class (the checkpoint it should find is in appended samples), not unexplained.
        assertTrue("P5: $p5Failures", p5Failures["unexplained"].isNullOrEmpty())
    }

    /** The shapes of [PINNED]: no failure of any kind, not one of the exempt classes either. */
    @Test fun pinnedShapesFailNowhere() {
        for (seed in PINNED) runShape(seed)
        assertTrue("soundness, ${failures.size} failures:" + failures.take(20).joinToString(", "), failures.isEmpty())
        assertTrue("P5: $p5Failures", p5Failures.isEmpty())
    }

    /**
     * The shapes of [KNOWN_UNSOUND] fail, and only with the soundness message (the extractor is left on a sample the
     * frame does not say). One that passes is no longer known unsound: take it out of the list, and into [PINNED].
     */
    @Test fun knownUnsoundShapesFailOnlyWithTheKnownMessage() {
        for (seed in KNOWN_UNSOUND) {
            failures.clear()
            runShape(seed)
            assertTrue("seed $seed passes now: take it out of KNOWN_UNSOUND", failures.isNotEmpty())
            val other = failures.filter { !it.contains(": the extractor is on ") || !it.contains(", the frame says ") }
            assertTrue("seed $seed fails with another message: $other", other.isEmpty())
        }
    }

    /** What no witness settles is settled by one: [KNOWN_UNSOUND] and [PINNED] with the witness fail nowhere. */
    @Test fun theKnownUnsoundShapesAreSoundWithAWitness() {
        for (seed in KNOWN_UNSOUND + PINNED) runShape(seed, witness = true)
        assertTrue("soundness, ${failures.size} failures:" + failures.take(20).joinToString(", "), failures.isEmpty())
    }

    /** The same shapes where the witness is one a seek before the length was known left (.agent_handoff/waveform_search_fixes_12.md). */
    @Test fun theKnownUnsoundShapesAreSoundAfterAnEarlySeek() {
        for (seed in KNOWN_UNSOUND + PINNED) runShape(seed, witness = true, seekFirst = true)
        for (seed in KNOWN_UNSOUND_LONG) runShape(seed, longCopy = true, witness = true, seekFirst = true)
        assertTrue("soundness, ${failures.size} failures:" + failures.take(20).joinToString(", "), failures.isEmpty())
    }

    @Test fun searchAgainstABruteForceOracle() = oracleSweep(witness = false)

    /** The sweep of [searchAgainstABruteForceOracle] with the extractor left at the index end as the witness: nothing is unsound, with the same ceilings. */
    @Test fun searchWithAWitnessAgainstABruteForceOracle() = oracleSweep(witness = true)

    /** And where the witness is one that [Checkpoints.holdWitness] left: a seek before the length was known. */
    @Test fun searchAfterAnEarlySeekAgainstABruteForceOracle() = oracleSweep(witness = true, seekFirst = true)

    private fun oracleSweep(witness: Boolean, seekFirst: Boolean = false) {
        val t0 = System.nanoTime()
        for (seed in SEED_FROM..SEEDS) runShape(seed, witness = witness, seekFirst = seekFirst)
        val ms = (System.nanoTime() - t0) / 1_000_000
        println("SampleIndexPropertyTest: $SEEDS shapes in $ms ms, ${stats.searched} resumes searched")
        println("shapes by class: ${stats.shapes}")
        for ((c, r) in stats.resumes) {
            println("  $c: ${r[0]} resumes, ${r[1]} found, ${r[2]} not known, ${r[3]} without a search, P5 asked ${r[4]}, exempt ${r[5]}")
        }
        println("aliased (unread copy): ${stats.aliased}, astray set ${stats.aliasedAstray}, not decidable ${stats.aliasedUnseen}, grown ${stats.grown}, grown by playing on ${stats.playedOn}, read on with the witness ${stats.taken}")
        println("most calls in a resume ${stats.maxCalls}, most probes ${stats.maxProbes}")
        for ((why, list) in p5Failures) {
            println("P5 $why: ${list.size}")
            for (m in list.take(if (System.getProperty("listAll") != null) Int.MAX_VALUE else 12)) println("    $m")
        }
        if (System.getProperty("listAll") != null) for (f in failures) println("FAIL $f")
        assertTrue("soundness, ${failures.size} failures:\n" + failures.take(20).joinToString("\n"), failures.isEmpty())
        assertTrue("P5, ${p5Failures["unexplained"]?.size} unexplained:\n" + p5Failures["unexplained"]?.take(20)?.joinToString("\n"), p5Failures["unexplained"].isNullOrEmpty())
        val edge = p5Failures.entries.filter { it.key != "unexplained" && it.key != PROVISIONAL }.sumOf { it.value.size }
        println("P5 exempt: $edge of ${stats.edgeAsked} asked in the class, ceiling $EXEMPT_CEILING")
        assertTrue("the exempt class grew: $edge", edge <= EXEMPT_CEILING)
        val prov = p5Failures[PROVISIONAL]?.size ?: 0
        println("P5 provisional: $prov of ${stats.provAsked} asked in the class (of ${stats.p5Asked} asked), ceiling $PROVISIONAL_CEILING")
        assertTrue("the provisional class grew: $prov of ${stats.p5Asked}", prov <= PROVISIONAL_CEILING)
        println("aliased ceiling $ALIASED_CEILING")
        assertTrue("an unread copy is the only place the extractor may not be on: ${stats.aliased} times", stats.aliased <= ALIASED_CEILING)
        assertTrue("the run is only worth something if it asked: ${stats.searched} searched", stats.searched >= 2000)
    }

    /**
     * Fixes 5, item 1 (held back). Taking what an extractor appends after a resume for the file's once it has matched
     * [SampleIndex]'s COPY_REACH samples of the index assumes that copies are shorter than that. This asks the question of
     * shapes with a copy of 600 to 3000 samples: soundness of every resume, as of the others. The shapes that fail are
     * [KNOWN_UNSOUND_LONG] (of the first 15000 shapes, `-DlongSeeds=15000`); one more is a regression. With the change of item 1
     * it is 12519 and 12622 (see the handoff).
     */
    @Test fun searchWithCopiesLongerThanTheCopyReach() {
        val seeds = longCopySweep(witness = false)
        val other = seeds.filter { it !in KNOWN_UNSOUND_LONG }
        assertTrue("soundness failures with a long copy, not known: $other", other.isEmpty())
    }

    /** The long copies with a witness: what the appended samples are is settled by it, so no shape is unsound (no [KNOWN_UNSOUND_LONG]). */
    @Test fun searchWithAWitnessAndCopiesLongerThanTheCopyReach() {
        val seeds = longCopySweep(witness = true)
        assertTrue("soundness failures with a long copy and a witness: $seeds", seeds.isEmpty())
    }

    @Test fun searchAfterAnEarlySeekAndCopiesLongerThanTheCopyReach() {
        val seeds = longCopySweep(witness = true, seekFirst = true)
        assertTrue("soundness failures with a long copy after an early seek: $seeds", seeds.isEmpty())
    }

    private fun longCopySweep(witness: Boolean, seekFirst: Boolean = false): Set<Int> {
        var shapes = 0
        val seeds = TreeSet<Int>()
        for (seed in LONG_FROM..LONG_SEEDS) {
            failures.clear()
            runShape(seed, longCopy = true, witness = witness, seekFirst = seekFirst)
            shapes++
            if (failures.isNotEmpty()) seeds += seed
            if (failures.isNotEmpty() && System.getProperty("listAll") != null) for (f in failures) println("LONGFAIL $f")
        }
        println("long copies${if (seekFirst) " after an early seek" else if (witness) " with a witness" else ""}: $shapes shapes, ${seeds.size} unsound: $seeds")
        return seeds
    }

    private companion object {
        val SEEDS = Integer.getInteger("seeds", 1500)
        val LONG_FROM = Integer.getInteger("longFrom", 1)
        val LONG_SEEDS = Integer.getInteger("longSeeds", 1500)
        const val LONG_COPY_MIN = 600

        /** The shapes of [searchWithCopiesLongerThanTheCopyReach] that are unsound at the time it was written: see the test. */
        val KNOWN_UNSOUND_LONG = listOf(
            884, 1008, 1017, 1052, 1194, 1647, 1748, 1947, 2674, 2885, 3894, 4079, 4806, 4924, 7029,
            7218, 9225, 9753, 10719, 11014, 11816, 12172, 12200, 12576, 13240, 13369, 13597, 14528, 14919,
        )

        val SEED_FROM = Integer.getInteger("seedFrom", 1)
        const val SESSION_ROUNDS = 20

        /**
         * Shapes of a sweep of 30000 that a default run does not reach, and that a mutant of [SampleIndex] fails where the
         * code does not. Of the session sim: the ones where the astray of the same copy is repeated (3 or 4 times in one
         * shape) without the check for a copy that was found out ([SampleIndex.isCopied]).
         */
        val SESSION_PINNED = listOf(2533, 2738, 4238, 9464, 10108, 8363, 12164)

        val SESSION_SEEDS = ((Integer.getInteger("simFrom", 1)..Integer.getInteger("simSeeds", 2400)) + SESSION_PINNED).distinct()

        /**
         * Of the closeness and soundness: 14991, a probe that landed on an unread copy and was taken for a place without
         * the check for a copy that was found out; 13688, the search that ended at a gap below a weak anchor with no seek
         * time left, instead of going on with the bracket above it (13688); 2833, 3232 and 15280, where a probe that
         * landed past what was read is not taken for a place in it; and the others, where the search without a look below
         * a weak anchor does not find the nearest checkpoint (before a silence, or in a map of steps).
         *
         * 6852 guards the other side of the crossing confirmation. When the first provisional sample is far above the
         * root, [SampleIndex.cross] aims past the root and extrapolates the seek time, and a landing on a run that is
         * nowhere in the index rejects the root. That also rejects where the landing is just past the index end in a clean
         * file (P5 unexplained, 6 shapes of 60000: 9232, 13645, 35426, 38218, 44721, 47568), but it cannot be told apart
         * from 6852, where the landing is on an unread copy and the root was a copy. Not rejecting (mutant: no reject when
         * the aim is above the root) passes every default test and makes 6852 the seventh unsound shape.
         */
        val PINNED = listOf(13688, 14991, 2833, 3232, 15280, 370, 1662, 2280, 10868, 12672, 19304, 21987, 24685, 16774, 25431, 46709, 8618, 43400, 45950, 6852)

        /**
         * A copy appended at the index end, see D1: a resume landed on an unread copy near the end of the index and
         * appended its continuation, and a later landing on the copy agrees with those samples. No probe tells the two
         * apart (only a read from 0 does), so the extractor is left on the copy's sample. The rest of the 60000 are
         * [PINNED] or in the exempt classes. The soundness failures of the sweep of 1-60000 with the crossing confirmation:
         * exactly these (the cross landing is on the same copy: 26098; or the copy runs on identically past the index end
         * for more than a run: 39949, 57677).
         */
        val KNOWN_UNSOUND = listOf(26098, 39198, 39949, 50371, 52736, 57677)

        /** Astrays of the session sim per shape (of 20 rounds, not the "back" shapes): 37 of 2400 at the time it was written (81 of 3000 shapes of 30 before). */
        const val SESSION_ASTRAY_RATE = 0.03

        /** Shapes of the session sim with a resume on the wrong place that nothing shows (not astray), as a share of the shapes: 6 of 1807 shapes (56 resumes) at the default 2400 sims when it was written, 83 of 30000 shapes at HEAD. With the crossing confirmation: 8 of 1809 shapes (65 resumes, the same in three runs: the sim is seeded) at the default, so 9 is allowed and 1 shape is the margin; 93 of 22461 shapes (759 resumes) at 30000 sims, where 7A alone adds 8 to 10 shapes (7B: 81) and the root skip and the extrapolation of the seek 2 each. */
        const val SESSION_SILENT_RATE = 0.005

        /**
         * The two rates with a witness, the sim playing on to astray or the end of the stream: 35 astrays and no silent
         * shape in 1809 at the default 2400 sims; 412 and 419 astrays, 2 silent shapes each, in 22461 and 22575 (sims
         * 1-30000 and 30001-60000). The silent ones have no witness (no resume found a place while the extractor was at
         * the end of the index) and end the stream hundreds of samples early. Without a witness the wrong part plays until
         * the end of the file (39 to 60 s in three of the four seeds) and only then does MrTransport, which sees the stream
         * end short (endsShort), redo it from 0.
         */
        const val SESSION_WITNESS_ASTRAY_RATE = 0.022
        const val SESSION_WITNESS_SILENT_RATE = 0.0002

        /** The two rates with a witness and 300 samples played: 53 astrays and 3 silent shapes in 1809 at the default. */
        const val SESSION_SHORT_ASTRAY_RATE = 0.032
        const val SESSION_SHORT_SILENT_RATE = 0.0025

        /** Of the two classes of [exemptWhy]: 2 of their 17 closeness checks (of 665 asked) at the time it was written, 1 of each. */
        const val EXEMPT_CEILING = 3

        const val PROVISIONAL = "the nearest checkpoint is in what was appended after a resume (provisional: no crossing confirmation or read from 0 has been over it)"

        /** Of the closeness checks asked, the count the search may fail because the nearest checkpoint is provisional, of 1500 shapes: 21 with the crossing confirmation (38 before it), plus 2. An absolute count, so that every unchecked append taken for provisional (6.5% of the asked) fails it. */
        const val PROVISIONAL_CEILING = 23

        /** Resumes that left the extractor on an unread copy of the checkpoint, of 1500 shapes: 31 at the time it was written. */
        const val ALIASED_CEILING = 40
    }
}
