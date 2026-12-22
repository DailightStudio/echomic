# Waveform search fixes 9 (short review of dfd63cd; verdict was ship)

Two confirmed low defects and two test gaps. No wrong audio in any of them. Repros and mutants: `.scratch/rev8/`
(`Rev8.kt`, `Rev8b.kt`, `SI_*.kt`). Line numbers are at dfd63cd.

- **G1** `SampleIndex.kt:718`, `:891`, `past()` :906, `Checkpoints.resume` :1131. A probe that reports -1 without throwing reads
  0 samples, and that is taken as "landed past what was read": `failed` stays unset and good anchors above become weak for good.
  Measured: probe dead for good 40 of 40 resumes NOT_KNOWN; one bad seek 13 of 40 later ones; a witness that died silently
  during a read from 0 and became the probe, 19 of 20.
  When a resume ends NOT_KNOWN and a probe read 0 samples, seek that probe to 0. Still -1: failed, released, the next resume opens
  a new one (F4 path). In both cases drop the anchors made from the empty reads. A seek that truly lands past the end of the
  file must keep working and must not reopen extractors each time.
- **G2** `SampleIndex.kt:545-548`, comment :535-537. A widened bar moves down a fixed 12 s, so astrays grow with the copy's length
  (235 s copy, seeks stepping back 10 s and played on: 20 of 23, before 5). Measure a reach that doubles with each widening of
  the same bar (12, 24, 48 s). Take it if the 235 s case drops to 8 or fewer, copies of 700 and 2500 stay at 2, and targets
  4250/3900/3600/3300 stay at 0 NOT_KNOWN. Otherwise keep 12 s. Either way correct the comment: "not met a third time" holds
  only for repeated seeks to the same target. Report both sets of numbers.
- **G3** The loop at :547 with timestamps that restart mid-file could bar down to sample 0 (by reading, not shown). Write the case; bound
  the loop if it does, change nothing if it does not.
- **G4** Tests that kill two mutants: removing `if (stays) ix.failed = p` (:1148), and dropping the budget check in `probeThrew` (:378).

Accept: `:app:testDebugUnitTest` green; 60000-seed sweeps and longSeeds=15000 in both modes, unsound 0 with a witness and exactly the
known seeds without one. Append a "Results" section here.
