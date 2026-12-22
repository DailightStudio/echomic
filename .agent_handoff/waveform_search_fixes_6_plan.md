# Waveform search fixes 6: plan (architect)

Base: HEAD f1d5337. Scratch with every prototype and log quoted here: `.scratch/arch-sf6/`.
Nothing in the repo was changed by this analysis.

## Outcome

Confirming a provisional append with probes is not possible, at any budget: a probe cannot tell the file's continuation
from a long copy's. What can tell is an extractor that read the file in order. The plan therefore does not repair
`cross()`. It keeps the decoder's own extractor, which has read in order to the end of the index, standing there as a
**witness**, and gives the decoder the second extractor instead ("rotation"). Every sample appended after a resume is
then compared with the witness's sample: equal means it is the file's (appended as confirmed, nothing provisional),
different means the decoder was put on a copy (astray, redo from 0, nothing appended).

Measured on the prototype (`SI_wit2.kt`, harness `PT_w.kt -Dwitness=1`, tests `F6.kt`):

| target of the task | HEAD f1d5337 | witness |
|---|---|---|
| Rev4 wobble | fails (target 8900 NOT_KNOWN) | passes |
| Rev4b.sweep NOT_KNOWN | 757 of 2000 | 0 of 2000, 0 wrong |
| Rev4b.stepBack NOT_KNOWN | 391 of 500 | 0 of 500, 0 wrong |
| unsound, 60000 default shapes | 6 (KNOWN_UNSOUND) | 0 |
| unsound, 15000 long-copy shapes | 29 | 0 |
| P5 unexplained (halves a / b) | 3 / 14 | 0 / 9 |
| session wrong place, not astray (a / b) | 760 resumes in 94 shapes / 820 in 99 | 335 in 37 / 368 in 37 |
| most cursor calls / probes in a resume | 1018 and 1020 / 32 | 869 / 32 |
| SampleIndexTest (the step 6/7 repros) | 47 pass | 47 pass (two-cursor path is unchanged) |

Where there is no witness (see "Limits") the code path is HEAD's, unchanged: same 6 and same 29 unsound shapes, same
P5 and session numbers (measured, `*_wit2off.txt`).

## Current state

- `SampleIndex.kt:218-222`: an append by an extractor that a resume placed (`!checked`) makes everything from there
  provisional (`provFrom`, `rootT`, `rootP`).
- `SampleIndex.kt:312-375` `cross()`: one seek. With the root below the reach it interpolates; with the root nearer
  the end it extrapolates the seek time from the root with the local `slope()` (`:319-322`), and stops silently when
  the compare budget runs out (`:360`). `best()` skips the root (`:396-406`) and `strongAt` refuses runs past
  `provFrom`, so until a crossing confirms, targets more than `DROP_MAX_US` (12 s) past `provFrom` are NOT_KNOWN.
- `SampleIndex.kt:986-1034` `Checkpoints`: holds `main` (the decoder's cursor, a `val`) and one lazily opened `probe`.
- `PcmDecoder.kt:78` `private val extractor`, `:101-130` the cursor and `openProbe()`, `:213-228` `resumeAt`,
  `:311-328` `feedInput` (reads `extractor`, calls `checkpoints.fed`, advances).
- `MrTransport.kt:374` asks every loaded source to keep checkpoints; `:395-396` `seeksByDecoding()`; `:432-446` a
  decode seek is `src.resumeAt(want, counted)` or `src.seekTo(0)`; `:480` an astray source is redone from 0.

## Problems and risks

### 1. Why no crossing can confirm (reasoning; the measurements below agree with it)

The question a confirmation has to answer is "was the root a copy?". If it was, the decoder's extractor read a copy
C' of a stretch C, and what it appended after the end of the index is what follows C' in the file.

- A probe at a seek time **above** the root lands, in that case, on the very stream the decoder's extractor read
  (the seek is monotone). It finds the appended samples, so it "confirms". It lands on the same samples when the root
  was no copy. An accurate crossing above the root therefore always confirms: it carries no information. It can
  refute only by accident, when it overshoots what was read (seed 6852). Making the above-root crossing accurate
  (iterating it) converges on "always trust", which is a bet on copy length like the reviewer's rule.
- A probe **below** the root can refute (it lands on bytes that are not what the index holds before the root), and
  HEAD does this. It cannot confirm: the copy may start below the root too.
- Only an in-order read from 0 is ground truth in this seek model. That is what a checked read is, and what the
  witness is.

### 2. Measured: what the probe-only options do

All measured in `.scratch/arch-sf6/` except the reviewer's-rule column, which is from
`.agent_handoff/waveform_search_fixes_5.md` and was not re-run.

| | HEAD | iterative crossing above the root, 5 seeks (`SI_iter.kt`) | always confirm above the root: the limit of an accurate crossing (`SI_conf.kt`) | reviewer's rule (fixes 5 doc) | witness (`SI_wit2.kt`) |
|---|---|---|---|---|---|
| wobble | fails | passes | passes | passes | passes |
| sweep NOT_KNOWN of 2000 | 757 | 254 | 0 | 0 | 0 |
| stepBack NOT_KNOWN of 500 | 391 | 146 | 0 | 0 | 0 |
| unsound of 60000 | 6 | not run | 6 | 6 | 0 |
| unsound of 15000 long copies | 29 | not run (12519 and 12622 alone: pass) | 38 (the 29, 12622 and 8 more) | 31 | 0 |
| session wrong place (a / b) | 760 in 94 / 820 in 99 | not run | 798 in 95 / 841 in 99 | 759 in 93 / 820 in 99 | 335 in 37 / 368 in 37 |

Reading: iterating within the budget does not reach 0 (254 and 146 left after 5 seeks), and the point it converges
to is worse than the reviewer's rule (38 against 31 unsound). There is no probe-only design between "HEAD" and "new
unsound shapes"; the best probe-only trade is the reviewer's rule at +2 shapes, which D1 forbids.

### 3. A latent defect the witness exposes (must be fixed with it)

`refresh()` (`SampleIndex.kt:425-435`) forgets a remembered copy when its last run is "again" in newly read samples,
taking that for "the copy has been read". When the copy ends in a silence, that run was already in the index many
times, so any growth of the index drops the bar and the same copy is met again.
Traces (`-Dstrace=1`): seed 8363 (copy 782->1535+298, silence 982+633) goes astray at rounds 7, 8 and 9 on the same
landing (p=972), seed 12164 at rounds 5, 6 and 7 (p=930). At HEAD the same happens to 12164 twice (rounds 6 and 7);
8363 never gets that far because its index is stuck at 579 samples (the item 1 defect). With the witness the index
grows, both shapes go astray 3 times, and `aSessionDoesNotGoAstrayAtTheSameCopyAgain` fails
("[seed 8363: 3, seed 12164: 3]"). With the fix of step 1: 1 and 1.

### 4. Risks of the witness design

- Astrays in the session sim rise: 594 in 587 shapes / 608 in 596 (HEAD 483 in 474 / 513 in 497), most 2 in one shape
  in both. They are wrong places that were silent before: wrong-place resumes fall by 425 / 452, and "astray on the
  right place" falls from 6 / 12 to 0. Resumes that end in a redo from 0 (NOT_KNOWN plus astray), seeds 1 to 30000,
  449220 resumes: 82473 at HEAD, 82410 with the witness. At the default suite size the astray assertion has little
  room: 53 astrays in 1809 shapes against a limit of 54 (3 %). Do not raise the limit; the harness is seeded and the
  number reproduces.
- One more extractor per decoder that resumes (three at most). Memory and file-descriptor cost on a device: not
  verified. `attach(ex)` is the same call the probe already uses.
- Playing on past the end of the index after a resume reads each sample on two extractors (the witness: `timeUs`,
  `hash`, `advance`). A from-0 read that appends advances the witness once per sample. Cost on a device: not measured.
- The rotation was measured at the `SampleIndex` level (the harness does what `Checkpoints` will do). `Checkpoints`
  and `PcmDecoder` with the rotation were not run; `PcmDecoder` has no JVM test and there is no `androidTest`.

## Proposals

- **A. Witness by rotation (recommended).** Meets every target of the task and removes the 6 + 29 known unsound
  shapes instead of adding any. Cost: a third extractor, and the limits below.
- B. Reviewer's rule. Fixes the repros; 2 new unsound long-copy shapes (31). Rejected by D1.
- C. Iterative or lazy crossing with probes. Cannot be sound (problem 1); measured 254 / 146 NOT_KNOWN left at 5
  seeks and 38 unsound at its limit.
- D. Keep HEAD. Sound within D1; the defect stays (757 / 391).
- Not chosen, for the record: a third extractor that catches up from 0 is sound but costs a read of the whole index
  per resume, far over the 1024-call budget (estimate, not measured). Comparing a few samples past the end of the
  index (a "peek") is sound only for copies whose source ends within the peek (estimate).

### Design A in detail

1. `SampleIndex` gets `var witness: SampleCursor?` and `val readToEnd` (`checked && wait == 0 && next == size`: the
   decoder's extractor read in order from 0 and stands on the sample after the last of the index).
2. `Checkpoints.resume`: when `ix.witness == null && ix.readToEnd`, the search and the placing are both done with the
   probe (`ix.resume(p, p, ...)`); the decoder's extractor is not touched. If a place is found, the old main becomes
   `ix.witness`, the probe becomes `main`, and a new probe is opened lazily at the next resume. On NOT_KNOWN nothing
   changes (P2 holds for the real main).
3. `SampleIndex.fed`, appending (`next == size`) with a witness: if `!checked`, compare with the witness's sample.
   Different, or the witness is at the end of the file: `astray = true`, the copy is remembered exactly as the
   in-index mismatch at `:174` does, `next = -1`, `dropUsed()`, nothing appended. Equal: appended, not provisional.
   After every append the witness advances, so it always stands on the sample after the last of the index.
4. Invariant: a witness is set only when `readToEnd`, and a checked read to the end has been over everything
   provisional (`:199-205`), so `provFrom == INF` then; while there is a witness nothing provisional is appended. The
   provisional cuts (`:178`, `:381`) therefore never run with a witness (measured: 0 times in 60000 + 15000 shapes).
   Only the checked cut (`:192`) can, if the file is not what it was: it drops the witness.
5. With no witness, everything is HEAD: `provFrom`, `cross()`, `rejectRoot()` stay as they are.

### Limits (HEAD behaviour stays there; nothing gets worse)

- A witness is made only at a resume that finds a place while the decoder's extractor is in order at the end of the
  index. Not covered: (F2) a source that was seeked with the extractor before its length was known
  (`MrTransport.kt:406` -> `PcmDecoder.seekTo` -> `lost()`), and a decoder that was sent back to 0 for a target below
  the end of the index and resumes before it has read to the end again. In the session sim 344967 of 367404 found
  resumes had a witness (93.9 %), 22437 had none. How often F2 happens on real files: not measured.
- The two-cursor entry `SampleIndex.resume(probe, main)` without a witness still shows the fixes 5 repros (757, 391).
- 9 P5 unexplained and the 335 / 368 silent wrong-place resumes that remain are not analysed here; both are below
  HEAD.

## Implementation steps

Convention as in fixes 5: one `fix(waveform): search fixes 6, ...` commit per step with a `Root cause:` line.
Sources to copy from are in `.scratch/arch-sf6/`; `diff --strip-trailing-cr SI_head.kt SI_wit2.kt` is the whole
`SampleIndex` change of steps 1 and 2 (minus `witnessDrops`, which is instrumentation, and minus the witness drop at
the two provisional cuts, see step 2).

### Step 1. A remembered copy that ends in a silence is not forgotten when the index grows

File `android/app/src/main/kotlin/com/dailightstudio/echomic/SampleIndex.kt`.

- `:113-114`, current:
  ```kotlin
      private val xLo = IntArray(COPIES)
      private val xHi = IntArray(COPIES)
  ```
  add `private val xOnce = BooleanArray(COPIES)` (the last run was in the index once when the copy was remembered).
  Update the comment at `:111-112`.
- `:428-433` in `refresh()`, current:
  ```kotlin
          for (i in 0 until xN) {
              if (again(xHi[i], from)) continue
              xLo[k] = xLo[i]
              xHi[k] = xHi[i]
              k++
          }
  ```
  new:
  ```kotlin
          for (i in 0 until xN) {
              if (xOnce[i] && again(xHi[i], from)) continue
              xLo[k] = xLo[i]
              xHi[k] = xHi[i]
              xOnce[k] = xOnce[i]
              k++
          }
  ```
  Update the comment at `:425-426`: a run that was already in the index more than once says nothing by being there
  again.
- `:461-462` in `copied()`, current `xLo[i] = from` / `xHi[i] = hi`; add after them
  `xOnce[i] = hi + RUN <= size && !again(hi, 0)`.

Test (fails before), in `SampleIndexPropertyTest.kt` next to `sessionWrongPlaceSeeds` (`:655-659`):
`aCopyThatEndsInASilenceIsNotMetAgainAfterTheIndexGrew`: `runSession(listOf(12164)).astrays == 1`.
Measured: 2 at HEAD, 1 with the change. The rest of the suite is unchanged by this step (measured without the
witness: 60000 shapes exactly KNOWN_UNSOUND, long copies the same 29, P5 3 / 14, session wrong place 760 in 94 /
820 in 99, session astray 482 in 474 / 511 in 497).

### Step 2. `SampleIndex`: the witness

File `SampleIndex.kt`.

- After `:128` (`private var wMax = INF ...`) add:
  ```kotlin
      /**
       * A cursor that read the file in order as far as the end of the index and stands on the sample after its last: what
       * it reads is the file's. Set by the caller that left it there (see [readToEnd]); null: there is none.
       */
      var witness: SampleCursor? = null

      /** The decoder's extractor read in order from the start as far as the end of the index, and is on the sample after it. */
      val readToEnd: Boolean get() = checked && wait == 0 && next == size
  ```
- `:192` (the checked cut, current `size = next`): add `witness = null` after it. Not at `:178` and `:381`: they
  cannot run while there is a witness (design point 4); say so in the comment of `witness`.
- `:206-224`, current:
  ```kotlin
          if (next == size) {
              if (size >= cap) {  // past the cap: no longer followed
                  next = -1
                  return t
              }
              if (size == hashes.size) {
                  val n = minOf(cap, maxOf(1024, size * 2))
                  hashes = hashes.copyOf(n)
                  times = times.copyOf(n)
              }
              hashes[size] = hash
              times[size] = t
              if (!checked && provFrom == INF) {
                  provFrom = size
                  rootT = usedT
                  rootP = usedP
              }
              size++
          }
  ```
  new:
  ```kotlin
          if (next == size) {
              if (size >= cap) {  // past the cap: no longer followed
                  next = -1
                  return t
              }
              var w = witness
              if (w != null && !checked) {
                  // The witness is on the file's sample after the last of the index: an extractor that reads another one
                  // there was put on a copy.
                  val same = try {
                      w.timeUs() >= 0 && w.hash() == hash
                  } catch (e: Exception) {
                      witness = null
                      w = null
                      true
                  }
                  if (!same) {
                      astray = true
                      if (usedP >= 0) copied(minOf(usedP, maxOf(0, next - COPY_REACH)), next - RUN)
                      next = -1
                      dropUsed()
                      return t
                  }
              }
              if (size == hashes.size) {
                  val n = minOf(cap, maxOf(1024, size * 2))
                  hashes = hashes.copyOf(n)
                  times = times.copyOf(n)
              }
              hashes[size] = hash
              times[size] = t
              if (!checked && w == null && provFrom == INF) {
                  provFrom = size
                  rootT = usedT
                  rootP = usedP
              }
              size++
              if (w != null) {
                  try {
                      w.advance()
                  } catch (e: Exception) {
                      witness = null
                  }
              }
          }
  ```
- Class doc (`:18-85`): one paragraph on the witness (what it is, that appends compared with it are not provisional,
  that without one the provisional rules apply).

Tests (fail before): new file `android/app/src/test/kotlin/com/dailightstudio/echomic/SampleIndexFixes6Test.kt`,
copied from `.scratch/arch-sf6/F6.kt` (remove the `norot` property in `Deck.resume`). Its `Deck` does the rotation at
the `SampleIndex` level. Four tests; measured with the rotation off (`-Dnorot=1`, which is HEAD's behaviour) and on:

| test | rotation off | on |
|---|---|---|
| `whatIsAppendedAfterAResumeFarBelowTheEndOfTheIndexIsAPlaceOnAWobblingMap` | fails ("nothing provisional expected:<2147483647> but was:<8000>") | passes |
| `aResumeInTheReadPartThenPlayingOnPastItIsFoundOnTableOfContentsMaps` | fails (757 of 2000 NOT_KNOWN) | 0 of 2000, 0 wrong |
| `backFiveSecondsAfterThreeMinutesOfPlayingOnIsFound` | fails (391 of 500) | 0 of 500, 0 wrong |
| `aCopyThatRunsOnPastTheEndOfTheIndexIsFoundOutAtItsFirstOtherSample` | fails ("astray at the first sample that is not the file's") | passes |

Add one more in the same file: `aReadFromTheStartThatCutsTheIndexDropsTheWitness` (set `index.witness`, `atStart()`,
feed the lead and the samples again with one other hash below the end: `index.witness == null` after it).
In `SampleIndexFixes5Test.kt` delete the three `@Ignore`d tests (`:93`, `:138`, `:148`): they are the first three
rows above, now run through the rotation; on the two-cursor call they cannot pass (Limits).

### Step 3. `Checkpoints` and `PcmDecoder`: the rotation

File `SampleIndex.kt`, `Checkpoints` (`:986-1034`).

- `:986-988`, current:
  ```kotlin
  internal class Checkpoints(private val main: SampleCursor, private val openProbe: () -> SampleCursor) {
      private var index: SampleIndex? = null
      private var probe: SampleCursor? = null
  ```
  new:
  ```kotlin
  internal class Checkpoints(main: SampleCursor, private val openProbe: () -> SampleCursor) {
      /** The cursor of the extractor the decoder reads: after a [resume] that found a place it may be the one that was the probe. */
      var main: SampleCursor = main
          private set
      private var index: SampleIndex? = null
      private var probe: SampleCursor? = null
      private var witness: SampleCursor? = null  // the one left at the end of the index (see SampleIndex.witness)
  ```
- `:1019-1033` `resume`, current:
  ```kotlin
          val at = try {
              ix.resume(p, main, frame, rate, from)
          } catch (e: Exception) {
              SampleIndex.LOST  // the decoder's own extractor failed on the way to the place
          }
          if (at >= 0) fedFromStart = -1
          return at
  ```
  new:
  ```kotlin
          // The decoder's extractor read in order to the end of the index: it stays there, and what is appended after
          // this resume is compared with what it reads. The probe is put on the place and is the decoder's from now on.
          val stays = ix.witness == null && ix.readToEnd
          val at = try {
              ix.resume(p, if (stays) p else main, frame, rate, from)
          } catch (e: Exception) {
              SampleIndex.LOST  // the extractor that was to be put on the place failed on the way
          }
          if (stays && at >= 0) {
              val dropped = witness  // one the index dropped: the next probe (three extractors at most)
              ix.witness = main
              witness = main
              main = p
              probe = dropped
          }
          if (at >= 0) fedFromStart = -1
          return at
  ```
  `probing` (`:993`) stays `probe != null`; it is only read before the first resume (`SampleIndexTest.kt:426`, `:447`).
  Update the class doc at `:984`.

File `android/app/src/main/kotlin/com/dailightstudio/echomic/PcmDecoder.kt`.

- `:78` `private val extractor = MediaExtractor()` becomes `private var extractor` (the one the codec is fed from).
- `:101-117`, current: `private val cursor = cursorOf(extractor)`, `private val checkpoints = Checkpoints(cursor) { openProbe() }`,
  `private var probe: MediaExtractor? = null`, and `private fun cursorOf(ex: MediaExtractor) = object : SampleCursor { ... }`.
  New: a `private inner class ExCursor(val ex: MediaExtractor) : SampleCursor` with the same four bodies;
  `private val extractors = arrayListOf(extractor)` (every one opened, for `close()`);
  `private val checkpoints = Checkpoints(ExCursor(extractor)) { openProbe() }`; no `cursor` and no `probe` field.
  Update the comment at `:103-105`.
- `:128-129` in `openProbe()`, current `probe = ex` / `return cursorOf(ex)`: new `extractors += ex` / `return ExCursor(ex)`.
- `:215` in `resumeAt`, current `val at = checkpoints.resume(frame, sampleRate, from)`: add after it
  `extractor = (checkpoints.main as ExCursor).ex`.
- `:252-254` in `close()`, current:
  ```kotlin
          try { extractor.release() } catch (e: Exception) { }
          try { probe?.release() } catch (e: Exception) { }
          probe = null
  ```
  new: release every extractor in `extractors`, each in its own try, then clear the list.
- Other reads of `extractor` (`:142-149`, `:200`, `:317-326`) need no change.

Tests, in `SampleIndexTest.kt` (they fail before: `Checkpoints.main` does not exist, and the behaviour does not):

- `:434-459` `aDecoderThatWasAskedKeepsTheIndexAndOpensTheSecondExtractorWhenItResumes` must change: it reads `c` to
  the end of the file, so the first resume now leaves `c` there. Open a new `Cursor` in the lambda instead of
  `c.probe`. Assert after the first resume: `opened == 1`, `cp.main !== c`, `c.at == count`, and
  `assertOnTheFrameItSays(cp.main as Cursor, got, ...)`. After the second: `opened == 2`, on the frame it says. After
  a third: `opened == 2`.
- New `aResumeThatFindsNoPlaceLeavesTheDecodersExtractorTheDecoders`: NOT_KNOWN, then `cp.main === c` and `c.at`
  unchanged.
- New `anExtractorPutOnALongCopyIsAstrayAtTheFirstSampleThatIsNotTheFiles`: the scenario of
  `aCopyThatRunsOnPastTheEndOfTheIndexIsFoundOutAtItsFirstOtherSample` through `cp.fed` / `cp.resume`: `!cp.astray`
  for the 500 samples the copy shares, `cp.astray` at the next.

`PcmDecoder` itself has no JVM test: verify by compiling and on a device (a decode-seek file: seek, play on past the
furthest point read, seek again). This part is not verified by this plan.

### Step 4. Property test: the witness mode

File `android/app/src/test/kotlin/com/dailightstudio/echomic/SampleIndexPropertyTest.kt`. The measured harness is
`.scratch/arch-sf6/PT_w.kt` (`diff --strip-trailing-cr PT.kt PT_w.kt`; `PT.kt` is the committed file). Port it with a
`witness: Boolean = false` parameter on `runShape` (`:348`) and `runSession` (`:584`) instead of the `-Dwitness`
property, and without the `STRACE` / `sess*` counters.

- `runShape` `:366-367` (`val main` / `val probe`): `var`, plus `var spare: Fake? = null`, `var wit: Fake? = null`.
- Before `:399`: if `wit != null && index.witness == null`, `spare = wit; wit = null`; fail the shape if
  `wit != null && wit.at != s.lead + index.size`.
- `:404-405`, current `index.resume(probe, main, frame, rate, from)`: with
  `val stays = witness && index.witness == null && index.readToEnd` call
  `index.resume(probe, if (stays) probe else main, frame, rate, from)`; keep `mainWas` / `probeWas` for the call
  counts (`:410-411`) and the probe log (`:470`); on `stays && got >= 0`: `probes--`, `index.witness = main`,
  `wit = main`, `main = probe`, `probe = spare ?: Fake(s.file, s.map, s.garbage, 0)`, `spare = null`.
- `runSession` `:601-602` and `:609`: the same rotation.
- New tests, the committed ones stay as they are (they are the path without a witness):
  - `searchWithAWitnessAgainstABruteForceOracle`: as `:703-730` with `witness = true`; soundness failures must be
    empty for every seed (no KNOWN_UNSOUND), the same ceilings.
  - `theKnownUnsoundShapesAreSoundWithAWitness`: `KNOWN_UNSOUND` and `PINNED` with `witness = true`, no failure.
  - `searchWithAWitnessAndCopiesLongerThanTheCopyReach`: as `:739-752`, 0 unsound (no KNOWN_UNSOUND_LONG).
  - `aSessionWithAWitnessDoesNotGoAstrayAtTheSameCopyAgain`: as `:567-577`, the same three assertions.
  - `sessionWrongPlaceSeedsWithAWitness`: `runSession(listOf(20000, 29168), witness = true).silentWrong <= 15`.

Fail before: without step 2 they do not compile. With the harness rotation switched off the runs are the committed
mode's (measured at HEAD): `theKnownUnsoundShapesAreSoundWithAWitness` fails on the 6 shapes, the long-copy test on
884, 1008, 1017, 1052 and 1194. Without step 1 the session test fails with "[seed 8363: 3, seed 12164: 3]".
Expected at the default sizes (measured): oracle and pinned pass, P5 exempt 1 of 17, no provisional class; long
copies 1500 shapes 0 unsound (committed mode: 884, 1008, 1017, 1052, 1194); session astray 53 in 52 of 1809 shapes,
most 2; wrong place 18 resumes in 3 shapes; most calls 869, probes 32.

### Step 5. Validation

- `cd android && ./gradlew :app:testDebugUnitTest` green.
- Sweeps, built from the repo files with the scratch scripts (JDK path is in them):
  `cd .scratch/arch-sf6 && ./build.sh o_fin <SampleIndex.kt> <SampleIndexPropertyTest.kt> <SampleIndexFixes6Test.kt> <SampleIndexFixes5Test.kt> <SampleIndexTest.kt> One.kt`,
  then
  - `./run.sh o_fin -DseedFrom=1 -Dseeds=30000 -DsimSeeds=30000 -DlistAll=1 > a_fin.txt` and
    `./run.sh o_fin -DseedFrom=30001 -Dseeds=60000 -DsimFrom=30001 -DsimSeeds=60000 -DlistAll=1 > b_fin.txt`
    (both modes run, about twice the 6 minutes of one mode);
  - `./one.sh o_fin -DlongSeeds=15000 -DlistAll=1 SampleIndexPropertyTest searchWithCopiesLongerThanTheCopyReach searchWithAWitnessAndCopiesLongerThanTheCopyReach`;
  - `./one.sh o_fin SampleIndexFixes6Test` with the four test names of step 2.
- Accept when:
  - without a witness: unsound exactly KNOWN_UNSOUND (26098 / 39198 39949 50371 52736 57677), long copies exactly the
    29 of KNOWN_UNSOUND_LONG, P5 unexplained 3 / 14, session wrong place 760 in 94 / 820 in 99, astray 482 / 511;
  - with a witness: unsound none, long copies 0 of 15000, P5 unexplained 0 / 9, session wrong place 335 in 37 /
    368 in 37, astray 594 in 587 / 608 in 596 with most 2 in one shape, most calls 869, probes 32;
  - repros: 0 of 2000 and 0 of 500 NOT_KNOWN, 0 wrong.
  At 60000 the committed ceilings for 1500 seeds fail in both modes as they do at HEAD (P5 unexplained, exempt
  class); compare the numbers, not the colour.
- Mutants the new tests should kill (not run by this plan): the witness compare always equal (the long-copy test,
  long sweep above 0); no `witness = null` at the checked cut (`aReadFromTheStartThatCutsTheIndexDropsTheWitness`);
  rotation also on NOT_KNOWN (`aResumeThatFindsNoPlaceLeavesTheDecodersExtractorTheDecoders`); no `xOnce` (step 1 test).
- Append a "Fixes 6 results" section with the measured table to this file.

## Open decision for the owner (not in the steps)

F2 (an extractor seek before the length is known) leaves no witness. Closing it would mean leaving the first
extractor in place at the first plain seek and seeking a second one, which opens a second extractor for every loaded
file that is seeked at all (`MrTransport.kt:374` asks every source to keep checkpoints). Not measured, not planned.

## Fixes 6 results

Measured on 29c3195 (steps 1-4), built from the repo files. Outputs: `.scratch/arch-sf6/{a,b,l1,l2,f6}_fin.txt`,
mutants `mc_m*.txt` / `mp_m*.txt`. "a" is seeds 1-30000, "b" is seeds 30001-60000.

| measure | expected | without a witness | with a witness |
|---|---|---|---|
| unsound, 60000 (a / b) | none: KNOWN_UNSOUND; witness: 0 | 26098 / 39198 39949 50371 52736 57677 | 0 / 0 |
| unsound, 15000 long copies | 29; witness: 0 | 29 (16 + 13) | 0 |
| P5 unexplained (a / b) | 3 / 14; witness: 0 / 9 | 3 / 14 | 0 / 9 |
| session wrong place, not astray (a) | 760 in 94; witness: 335 in 37 | 760 in 94 | 335 in 37 |
| session wrong place, not astray (b) | 820 in 99; witness: 368 in 37 | 820 in 99 | 368 in 37 |
| session astray (a) | 482; witness: 594 in 587, most 2 | 482 in 474, most 2 | 594 in 587, most 2 |
| session astray (b) | 511; witness: 608 in 596, most 2 | 511 in 497, most 2 | 608 in 596, most 2 |
| most calls / probes in a resume (a, b) | witness: 869 / 32 | 1018, 1020 / 32 | 869, 869 / 32 |
| repros: sweep, stepBack NOT_KNOWN | 0 of 2000, 0 of 500, 0 wrong | not run here | pass |

The only failing tests of the two 60000 runs are the two oracle sweeps in each: without a witness on the KNOWN_UNSOUND
seeds; with a witness on the ceilings set for 1500 seeds (a: exempt class 27 against 3, b: P5 unexplained 9). Both are
what the plan expected.

Default sizes (`:app:testDebugUnitTest`, rerun): 198 tests, 0 failures, 0 skipped. With a witness: P5 exempt 1 of 17,
long copies 0 of 1500, session astray 53 in 52 of 1809 (most 2), wrong place 18 in 3, most calls 869, probes 32.

Mutants (each built from a copy of `SampleIndex.kt`; the repo file was not edited):

| mutant | killed by |
|---|---|
| the witness compare always equal (end-of-file check kept) | `aCopyThatRunsOnPastTheEnd...`, `anExtractorPutOnALongCopy...`; long copies with a witness 10 unsound of 1500; `theKnownUnsoundShapesAreSoundWithAWitness` |
| no `witness = null` at the checked cut | `aReadFromTheStartThatCutsTheIndexDropsTheWitness` |
| rotation also on NOT_KNOWN | `aResumeThatFindsNoPlaceLeavesTheDecodersExtractorTheDecoders` |
| no `xOnce` | `aCopyThatEndsInASilence...` (2 astrays), `aSessionWithAWitness...` (8363: 3, 12164: 3) |

Not verified, needs a device: `PcmDecoder` with the rotation (a decode-seek file: seek, play on past the furthest
point read, seek again; then close and reload), the memory and file-descriptor cost of the third extractor, the cost
of reading each appended sample on two extractors, and how often F2 happens on real files.
