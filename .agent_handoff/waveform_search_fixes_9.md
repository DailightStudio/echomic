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

## Results

- **G1** Done. Anchors that are not strong, made from a read of 0 samples, are dropped after every resume that had one,
  also a successful one (one bad seek leaves its poison behind in a resume that succeeds, so NOT_KNOWN only was not
  enough). A resume that ends NOT_KNOWN or LOST then seeks the probe to 0; no sample there: `failed`. LOST is included
  because the silent witness, as the probe that is put on the place, ends LOST first. NOT_KNOWN before -> after: probe
  dead for good 40/40 -> 1/40; one bad seek 13/40 -> 0/40; three 25/40 -> 1/40; silent witness 19/20 -> 1/20.
  Not covered: a probe that reads 1..7 samples and then nothing; the read in `cross` is not recorded (no anchor made).
  The property test does not count the seek to 0 as a probe (without that it sees 33).
- **G2** Taken. Fixed 12 s -> doubling, 235 s copy (walk back, each played on): step 10 s 19/23 astray, 3 NOT_KNOWN ->
  6/23, 17; step 5 s 20/45, 25 -> 6/45, 39; 15 s 15/15, 0 -> 6/15, 9; 26 s 9/9, 0 -> 5/9, 4. Copies of 700 and 2500:
  2 and 2 both. Targets 4250/3900/3600/3300: 0 of 230 NOT_KNOWN both. The price is the NOT_KNOWN (a read from 0).
- **G3** Shown: it barred to sample 0. The loop now stops where the times go back.
- **G4** Both mutants die. The budget one only by calling `probeThrew` directly: no public path exceeds the budget.
- Mutants (10, each fails a test): no drop, drop all weak, no seek-0 check, always fail, NOT_KNOWN only, no monotonic
  stop, no doubling, reach not moved with its entry, main-throw not flagged, no budget check.
- `:app:testDebugUnitTest`: 224 tests, 0 failures.
- Sweeps (1-30000 / 30001-60000), before -> after: astray with witness 594/609 -> 594/612, play-on 412/419 -> 412/420,
  without 482/512 -> 481/515; most 2 in one shape; most calls 869 and 1018/1020; probes 32. Unsound without a witness
  exactly 26098, 39198, 39949, 50371, 52736, 57677; 0 with one. longSeeds=15000: the same 29 without, 0 with. The two
  oracle sweeps still fail their P5 ceilings (exempt 26, unexplained 9).
