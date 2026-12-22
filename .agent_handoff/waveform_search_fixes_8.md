# Waveform search fixes 8 (re-review of fixes 7; verdict was ship)

Small ones, fixed because the owner wants confirmed defects fixed whatever their size. Repros and mutants: `.scratch/rev7/`.
Line numbers are at b3de191.

- **F1** `SampleIndex.kt:525`. The extended bar doubles its whole width (`2 * xLo - end`), so after two astrays it covers up to
  2500 samples below the landing with nothing behind it (149 of 230 good targets NOT_KNOWN; 0 at 29c3195).
  Double a margin below the lowest landing instead (start at RUN * 2: 16, 32, 64, ..). Report astrays in six rounds for
  copies of 700 and 2500 (6 before fixes 7, 2 now) and the NOT_KNOWN count of the reviewer's four targets. Up to 3 astrays
  in six rounds is accepted; the committed test's number may move to the measured one.
- **F3** `SampleIndex.kt:241-248`. MediaExtractor most likely reports a read error as end of stream (time -1), not by
  throwing. The code takes a dead witness for a copy, sets a bar over good samples and keeps the witness. When the witness
  is at its end (`timeUs() < 0`) and the decoder still has a sample: astray, drop the witness, no bar. This also covers a
  real end of file under the witness: a redo from 0 without a bar. Check with the sweeps that the same copy is not met
  again and again there; if it is, a bar of at most COPY_REACH, and say so. Correct the comments at :89 and :148.
- **F4** `SampleIndex.kt:1118-1122`. A witness that failed (threw, or F3) becomes the probe and is never replaced: every later
  resume is NOT_KNOWN. Release a failed extractor and let the next resume open a new probe; never more than three open.
  `PcmDecoder.extractors` must drop the released one so `close()` does not release it twice. The same for a probe that
  throws in `resume()`.
- **F2** `SampleIndexPropertyTest.kt:672`. Keep the play-on witness session and bring the 300-sample witness session back
  beside it with its own ceilings: the "last run" forget rule (the C2 bug) passes the play-on one.
- **F5** Tests that kill three mutants: `again()` from `softSize - RUN + 1` (:500, see `RevSplit.kt`), `xFrom = from` instead of the
  minimum (:526), `rejectRoot()` passing `provFrom - RUN` instead of `rootP` (:441). If a rule cannot be shown to matter, remove it.
- **COPIES** (:528): an extended bar counts as the newest, so a widened one is not evicted first.
- Comment at `SampleIndexPropertyTest.kt:915`: without a witness the wrong part plays until the end of the file (39 to 60 s in
  three of the four seeds) and only then `endsShort` redoes it.

Accept: `:app:testDebugUnitTest` green; the 60000-seed sweeps and longSeeds=15000 in both modes with unsound 0 with a witness and
exactly the known seeds without one. Astray counts may move by a few; report them. Append a "Results" section here.
