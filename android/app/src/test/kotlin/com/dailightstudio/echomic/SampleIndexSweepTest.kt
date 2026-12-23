package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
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

    @Test fun aSeekBeforeTheLengthIsKnown() = sweep("early", flows("early", seeds(60)))

    @Test fun theLengthBeforeAnySeek() = sweep("late", flows("late", seeds(60)))

    @Test fun aStoredLength() = sweep("known", flows("known", seeds(200)))

    @Test fun aheadTwiceAndTheStartAgain() = sweep("restart", flows("restart", seeds(100)))

    @Test fun aTakeoverAndTheStartAgain() = sweep("tk", flows("tk", seeds(100)))

    @Test fun theSessionWithShortPlay() = sweep("session", session(seeds(1500), toTarget = false))

    @Test fun theSessionReadingToTheTarget() = sweep("sessionToTarget", session(seeds(600), toTarget = true))

    /** At most three extractors, each released once, none left open and unreferenced, under faults and endings. */
    @Test fun lifecycleFuzz() {
        val r = chaos(seeds(420))
        report("chaos", r)
        assertEquals("extractors and lifecycle: ${r.violations.size}", emptyList<String>(), r.violations.take(5))
    }
}
