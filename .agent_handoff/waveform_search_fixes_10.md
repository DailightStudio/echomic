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
