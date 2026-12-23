package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The sweeps of [MrFlowHarness] at a size for every run. Wider: run the class with java and JUnitCore, with
 * -Dfrom= -Dto= (and -Dlist for every event).
 */
class SampleIndexSweepTest {
    private fun seeds(to: Int) = Integer.getInteger("from", 1)..Integer.getInteger("to", to)

    private fun report(what: String, r: Found) {
        println("SWEEP $what $r")
        if (System.getProperty("list") != null) {
            for (e in r.undetected) println("UNDETECTED $e")
            for (e in r.noWitness) println("NOWITNESS $e")
            for (e in r.violations) println("VIOLATION $e")
        }
    }

    private fun sweep(what: String, r: Found) {
        report(what, r)
        assertEquals("another part played, undetected", emptyList<String>(), r.undetected.take(5))
        assertEquals("differing samples fed with no witness: ${r.noWitness.size}", emptyList<String>(), r.noWitness.take(5))
        assertEquals("extractors and lifecycle: ${r.violations.size}", emptyList<String>(), r.violations.take(5))
    }

    /** A sweep in which the comparison with the witness has something to find: without it, a sweep cannot fail on it. */
    private fun sweepThatFinds(what: String, r: Found) {
        sweep(what, r)
        assertTrue("$what: the comparison with the witness found nothing", r.caught > 0)
    }

    /** The shapes at random, then the class where a seek lands on an unread copy ([repeatedShape]). */
    private fun flow(mode: String, to: Int) {
        sweep(mode, flows(mode, seeds(to)))
        sweepThatFinds("$mode repeated", flows(mode, seeds(12), repeated = true))
    }

    @Test fun aSeekBeforeTheLengthIsKnown() = flow("early", 60)

    @Test fun theLengthBeforeAnySeek() = flow("late", 60)

    @Test fun aStoredLength() = flow("known", 200)

    @Test fun aheadTwiceAndTheStartAgain() = flow("restart", 100)

    @Test fun aTakeoverAndTheStartAgain() = flow("tk", 100)

    @Test fun theSessionWithShortPlay() = sweepThatFinds("session", session(seeds(1500), toTarget = false))

    @Test fun theSessionReadingToTheTarget() = sweepThatFinds("sessionToTarget", session(seeds(600), toTarget = true))

    /** At most three extractors, each released once, none left open and unreferenced, under faults and endings. */
    @Test fun lifecycleFuzz() {
        val r = chaos(seeds(420))
        report("chaos", r)
        assertEquals("extractors and lifecycle: ${r.violations.size}", emptyList<String>(), r.violations.take(5))
    }
}
