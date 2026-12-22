# Waveform search fixes 10 (short review of 8154b01; verdict was ship)

Low defects, all slower or repeated seeks, none wrong audio. Repros: `.scratch/rev9/` (`Rev9.kt`, `Rev9c.kt`, `Rev9d.kt`,
`SI_old.kt`, `SI_new.kt`, `SI_fix.kt`). Line numbers are `SampleIndex.kt` at 8154b01.

- **H1** `:590` (from fixes 9). The bar stops at any backward step of the timestamps, even 1 us. With every 10th timestamp 1 us
  back, the same target goes astray 20 of 20 (2 before). Stop only at a real restart (a step back of more than 1 s), or measure
  the reach in samples if that is simpler. The restart test of fixes 9 must still pass. Correct the comment at `:573-574`.
- **H2** `:393-402`, `past()` `:952`, re-settle loop `:782-802` (older, partly fixed). A probe that said nothing in a silence is re-settled
  to "past what was read" by an empty read below it, and its time is not in `emptyT`, so the false anchor stays (43 of 728 runs).
  Trial fix in `SI_fix.kt`: also drop weak anchors with `aLo >= size` above the lowest empty time (0 of 728). Correct `:390`.
- **H3** `:320-324`, `:366` (older). A throw from `m.seekTo` skips `afterEmptyReads`; the bad anchor stays (20 of 40 NOT_KNOWN, 0 without the
  throw). Do the anchor cleanup in a `finally`.
- **H4** `:398` (from fixes 9). On a healthy file whose seeks past the middle land past the end, the good anchors are dropped, so every seek
  searches again (18 -> 657 extractor seeks in 30 resumes). When the probe turns out alive at 0, remember that those times
  land past the end until a landing contradicts them. H2 must not come back through this: one bad seek on a
  healthy file must still leave no lasting NOT_KNOWN. If both cannot hold, H2 wins; say so with numbers.
- **H5** (older). A probe that reads 1 to 7 samples and then stops: 38 of 40 NOT_KNOWN and it is never replaced. Treat a read
  shorter than RUN that ends in -1 well before the known end of the file like an empty one (seek to 0, read, replace if it stops
  again). A read that is short because the file really ends there must not count.
- **Test** for cost across resumes in `SampleIndexPropertyTest` or `SampleIndexFixes10Test`: total extractor seeks over 30 resumes, so H4 is seen.

Accept: `:app:testDebugUnitTest` green; 60000-seed sweeps and longSeeds=15000 in both modes, unsound 0 with a witness and exactly the
known seeds without one; the fixes 9 tables (40-resume cases, 235 s copy) no worse. Prefer the smallest change; if an item needs
a new mechanism, leave it out and say so. Append a "Results" section here.

## Results

All five done; tests in `SampleIndexFixes10Test.kt` (7). At 8e2855a the H1-H5 tests fail (5 of 7); the end-of-file
guard and the bad-stretch test pass there and guard the new code. Numbers below are 8154b01 -> now.

- **H1** Done. The reach stops only at a step back of more than 1 s. Jitter back 1 us / 1 ms / 30 ms: 20 of 20 astray ->
  6 astray, 14 NOT_KNOWN (as with no jitter). Same target again with jitter: 20 of 20 astray -> 2. A copy with a real
  restart inside stays unprotected (kdoc says so).
- **H2** Done. Weak "past what was read" anchors above the lowest short read are dropped, but only those that were not
  there before the resume's first short read (`pastT`): the wide rule of `SI_fix.kt` breaks
  `anAnchorAfterALandingPastWhatWasReadIsNotACheckpointAnyMore`. 728 runs: false past anchor kept 43 -> 0, NOT_KNOWN
  with the bad seek 1525 -> 1074 (healthy 864), 4 or more worse 37 -> 0.
- **H3** Done (`finally`). Throw after a bad seek: 20 of 40 NOT_KNOWN -> 0.
- **H4** Done, H2 holds too. Only a resume that found no place keeps them: the start reads a run, the lowest short time
  reads short again, the start still reads a run. 30 resumes, total seeks, target 12000 / 15500: 657 / 714 -> 21 / 20
  (silences: 660 / 714 -> 24 / 20). Without the second start read a stretch of 20 bad seeks left 38 of 40 NOT_KNOWN;
  with it, stretches of 1..40 leave 0.
- **H5** Done. A read shorter than RUN counts like an empty one, and the start must read RUN. Probe reading 1..7: 38 of
  40 NOT_KNOWN -> 1, replaced. A file that ends there replaces nothing.
- Cost: the check is up to 3 more seeks in a resume that found no place. Most calls 869 -> 910 without a witness,
  1018 / 1020 unchanged, probes 32. Where the budget has no room for it, the start is asked for one sample and the
  anchors go. Healthy repro rows unchanged but one (200 resumes: 802 -> 814 seeks).
- Beyond the plan: `pastT`, the start read on both sides, `meter` is a field. The property test's probe count leaves
  out the seeks of the check.
- Limits (by reasoning, not tested): a successful resume still drops past-end anchors; two separate bad reads that
  match both reads of the lowest time, with a good start between, would keep a false one; a probe that reads short is
  replaced only by a resume that found no place.
- Mutants (13, each fails a test): old monotonic stop, no restart stop, no drop above the lowest, wide drop, no
  `finally`, no second read, never keep, no first start read, alive on one sample, empty reads only, no room check,
  never failed, meter not reset.
- `:app:testDebugUnitTest`: 231 tests, 0 failures.
- Sweeps (1-30000 / 30001-60000), before -> after: astray with witness 594/612 -> 594/611, play-on 412/420 -> 412/419,
  without 481/515 -> 481/514; most 2 in one shape. Unsound without a witness the same six seeds, 0 with one.
  longSeeds=15000: identical (29 without, 0 with). The oracle sweeps fail the same P5 ceilings (26, 9).
- Fixes 9 repro tables (`.scratch/f9/Rev8*.kt`: 40-resume cases, 235 s copy, bars, end of file): output identical.
