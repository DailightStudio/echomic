# Waveform search fixes 7 (negative review of b3466fa..29c3195)

The review said ship, with no regression against b3466fa. The owner wants small confirmed defects fixed too.
Reviewer repros, as the shell heredocs that wrote them: `.scratch/rev6/cmd01.sh`..`cmd13.sh` (RevModel 02-04, RevBar 05,
mutants 06-07, RevBar2 08, RevMut 09-10, RevOld 11, the session sim with play-on 12-13). Read them as text, take the
Kotlin out; do not run the scripts as they are, their worktree is gone. Build scripts: `.scratch/arch-sf6/{build,run,one}.sh`.

Paths: `SampleIndex.kt` = android/app/src/main/kotlin/com/dailightstudio/echomic/SampleIndex.kt.

## Step 1. The search rules (C1, C2, C3, C4, C7)

- **C1** `copied()` calls in `fed()`. For a copy longer than COPY_REACH (600) the bar starts at the landing itself, so the
  next search picks an anchor a few samples earlier on the same copy: one astray and one redo from 0 per resume
  (copy of 700 or 2500: 6 astrays in 6 rounds; copy of 300: 1).
  Direction: when a new bar ends where a remembered one ends (same mismatch sample), it is the same copy: extend that
  entry downwards instead of adding one, by a reach that doubles, so the number of astrays is logarithmic in the copy.
- **C2** `xOnce` is true for a silence of exactly RUN (8) samples before the mismatch, so any later silence forgets the bar.
- **C3** An `xOnce == false` bar is never forgotten by reading the copy, only by the checked cut (45 of 141 targets
  NOT_KNOWN after the whole file was read, 18 with the old rule).
  Direction for both: the last run is the wrong evidence. Remember the whole stretch the extractor matched
  (landing..mismatch) and forget the bar when that whole stretch is in the index a second time. Then `xOnce` goes.
  For `rejectRoot()` pick the stretch that was really matched, and say in a comment why.
- **C4** A witness that throws in `hash()`/`timeUs()`/`advance()` is taken as "same", and a wrong sample can stay in the
  index for good. Direction: a wrong sound is worse than a redo. Drop the witness and go astray, with no bar (nothing says
  it was a copy). Check in MrTransport that this cannot loop: the redo from 0 must run without the failed witness.
- **C7** Stale comments: `PcmDecoder.kt` ~219-222 (LOST), `SampleIndex.kt` class doc ~64-66 and field doc ~117-119.

The directions are not proofs. If one adds an unsound shape or raises NOT_KNOWN / astray above the "Fixes 6 results"
table in `waveform_search_fixes_6_plan.md`, do not ship that part: report it with numbers.

Regression tests (each must fail at HEAD): long copy of 700 and 2500 over six rounds through `Checkpoints`; silence of 8
exactly; the C3 file with its 141 targets (at most 18 NOT_KNOWN, 0 wrong); a witness that throws in hash() on a sample
that is not the file's, and in advance().

Accept: all of `:app:testDebugUnitTest`; the 60000-seed sweeps (two halves) and longSeeds=15000 in both modes. Unsound with
a witness stays 0 / 0; without one exactly KNOWN_UNSOUND and KNOWN_UNSOUND_LONG, or fewer.

## Step 2. The tests (C5, C6)

- **C5** 10 of 11 mutants pass every committed test. Add tests that kill M1/M15 (the dropped witness becomes the probe:
  3 extractors at most), M3 (witness advance), M5 (bar after a witness astray), M13 (`next = -1` after a witness astray:
  the index must not grow). M2 is covered by C4. For M6, M10, M11, M16, where no effect could be shown: delete the line
  if it is really dead (prove it with the sweeps), else a test.
- **C6** The session sim plays 300 samples after a resume, too short for a witness astray, and allows two astrays a shape.
  In witness mode play on to astray or end of stream, and count astrays per landing. Set the ceilings from the measured run.

## Decision on C3 (12-23): take it

Step 1 (8cd6cc4) left C3 out because session astray rose by one in half b (608 to 609 with a witness, 511 to 512 without,
seed 41590 only). Accepted: the extra astray is on another, unread copy that the bar had hidden by accident, and an astray
is a redo from 0, not a wrong sound. The gain is every back-seek near a copy that has been read (45 to 18 of 141).
Expected numbers from here on: astray b 609 / 512, everything else as in fixes 6, unsound with a witness 0.
Source: `.scratch/coder7/SI_with_c3.kt`, `.scratch/coder7/Fixes7Test_with_c3.kt`. Its own commit, before step 2.
