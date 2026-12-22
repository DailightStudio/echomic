# Waveform search fixes 11 (short review of 1fa90cc; verdict was ship)

One low defect, slower seeks only. Repro: `.scratch/rev10/Rev10b.kt`. Line numbers are `SampleIndex.kt` at 1fa90cc.

- **I1** `:411-412`, kdoc `:399-401`. "The start reads, the lowest short time reads short twice" is taken as proof of the end of the file.
  An extractor that cannot read one region for a moment answers the same, so on a fully read file the kept anchors are false
  for good: NOT_KNOWN in the next 400 resumes 338 / 237 / 125 for a region from sample 3000 / 6000 / 10000 (0 at 8154b01).
  Kept anchors are provisional: the next resume that relies on them reads the lowest one again (one seek) and drops them
  all if it reads RUN samples. Correct the kdoc.
- The same repro where reads also stop on running into the region gave 339 / 237 / 125 on both commits; the fix must cover it too.
- Keep: H4 (30 resumes past an unreachable middle, 21 / 20 seeks; one more seek per resume is accepted), H2 (0 of 728), and the
  1200-resume mix of the review (5838 seeks) no more than 5% worse.

Accept: `:app:testDebugUnitTest` green; 60000-seed sweeps in both modes, unsound 0 with a witness and exactly the known six seeds
without one. Smallest change; no new mechanism beyond the recheck. Append a "Results" section here.

## Results

Done. Test `SampleIndexFixes11Test.kt` (both forms); both fail at 63a1532 (35 of 40 NOT_KNOWN) and pass now.
Numbers are 1fa90cc -> now.

- **I1** `keptT` is the lowest short time the anchors were kept by. A search reads it again (one seek, counted as a
  probe, once a resume) and drops the weak past-end anchors from it up if it reads RUN samples.
- Narrower than "relies on them": only while the resume has no checkpoint and its bracket ends at a kept anchor.
  Rechecking in placed resumes too gave 6143 seeks in the review mix (+5.2%, over the limit).
- Repro, NOT_KNOWN of 400 (from 3000 / 6000 / 10000): seek form 338 / 237 / 125 -> 0; run-into form 339 / 237 / 125 -> 0.
- H4: 21 / 20 -> 50 / 49 seeks in 30 resumes (silences 24 / 20 -> 53 / 49). H2: 0 of 728, unchanged.
- Review mix (end-3, end-7): 5838 -> 6104 seeks (+4.6%); other healthy rows +0 or +1. `.scratch/f10/M.kt` past-end map,
  100 resumes: 143 -> 192 and 481 -> 530 (one per NOT_KNOWN resume).
- `:app:testDebugUnitTest`: 233 tests, 0 failures.
- Sweeps (1-30000 / 30001-60000): astray unchanged (with witness 594/611, play-on 412/419, without 481/514); unsound
  the same six seeds without a witness, 0 with one; most calls 910; longSeeds=15000 identical; P5 ceilings fail as before.
- Mutants: no recheck, `keptT` not set, nothing dropped, drop on a short read, drop on any read, recheck every loop,
  recheck not counted as a probe each fail a test. Two survive, both cost only: recheck in placed resumes too, and
  drop the past-end anchors below `keptT` as well.
- Limits (by reasoning, not tested): only a resume with no checkpoint rechecks, so a false anchor stays while
  every resume finds some checkpoint, however far back; a probe that dies after the keep answers the recheck short.
