# Waveform search fixes 3 (review of f54e1ea: do not ship). Lines at f54e1ea, SampleIndex.kt.
Reviewer artifacts: .scratch/review-sf2/ (extra/ReviewUnit.kt repros provisionalAfterForwardSeek and copyMemoryAfterGrowth,
sweep30k.txt, p30_*.txt mutant sweeps, sess_*.txt, mut.sh). Reuse them.

1. Regression: provisional is far too wide (184, 169-170, 698). Every resume sets checked=false, so all playback after any
   resume is provisional and never backs a strong anchor; rewind then play on to 25000, then seeks back to 24000/22000/
   15000/5000 all return NOT_KNOWN after 32 probes (a39d6d9: found ~0.8 s back in 1-2 probes), and MrTransport decodes
   from 0. Restrict provisional to the seed-65 shape (a suffix appended after a checkpoint within the copy bound of the
   index end), or confirm it by other means. Add a P5 check on an index that grew after a resume (property test oracle
   must also grow by playing on after a resume, not only by reading from 0).
2. Copy memory not cleared on growth past the copy (156, 164-166, 698): drop the ring entry when an append reaches past the
   copy's end. Test copyMemoryAfterGrowth (targets 470/600/800/860 back to a39d6d9 figures or better).
3. Narrow-gap break (380-387, 443): when the below-weak-anchor gap has no unused seek time, use the main bracket for that
   probe instead of ending the search. Seed 13688 must find its checkpoint.
4. Tests/mutants: each surviving mutant must fail a default-suite test: isCopied check (698), "below a weak anchor",
   xN=0 on cut-back, item-5 past-anchor logic (587, 634-641) in the property test. Remove the `same` detection (458-460)
   if it still has no observable effect (identical at 30k), and fix the commit/comment claims about it.
   Make SESSION_ASTRAY_CEILING a per-shape rate, not an absolute count.
5. (plausible) A correct landing flagged astray because the index holds wrong samples beyond it must not bar a correct region
   via copied(); check with seeds 3821, 9940, 19959 and handle if reproduced.
Keep: 0 soundness failures at 30k, probes <= 32, cursor <= 1024, astray repeats per shape <= 1 on the same copy.
