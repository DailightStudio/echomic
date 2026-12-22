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
