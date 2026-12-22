# Waveform search fixes 5 (review of fixes 4, b2a2d3f..66a850a: do not ship)

Reviewer scratch: `.scratch/review-sf4/` (`t/Rev4.kt`, `t/Rev4b.kt`, `SI_fix.kt`, mutants `SI_*.kt`; `./build.sh <out> <SI>.kt t/Rev4b.kt`, `CLASSES=com.dailightstudio.echomic.Rev4b ./run.sh <out>`).
Constraint from D1 (owner): no new wrong-audio shapes beyond KNOWN_UNSOUND (26098, 39198, 39949, 50371, 52736, 57677).

1. [High] `SampleIndex.kt:219, :319-323, :361, :869`. Every append after any resume is provisional; the single `cross` seek extrapolates with local `slope()` and on nonlinear (toc) maps lands hundreds of samples short, runs out of budget at :361 silently, and repeats every later resume. Targets >12 s past `provFrom` get NOT_KNOWN -> decode from 0. Repros: Rev4 "wobble, much appended" (HEAD NOT_KNOWN, b2a2d3f 8888); Rev4b.sweep 757/2000 NOT_KNOWN (b2a2d3f 0); Rev4b.stepBack 391/500 (b2a2d3f 0). Reviewer's fix direction (`SI_fix.kt`): provisional only while the main extractor has verified fewer than `COPY_REACH` samples since the root (`size - usedP < COPY_REACH` at :219). It rests on "copies are not long"; the PT generator never makes copies longer than 500 samples, so add generator coverage for longer copies (or justify the bound) and nonlinear toc maps in the property test's play-on.
2. [Medium-High] `:380` `rejectRoot` bars `[min(rootP, provFrom-COPY_REACH), provFrom-RUN]`, i.e. the whole verified stretch on a false reject, permanently (refresh never drops it in a clean file). Fix: `[max(rootP, provFrom-COPY_REACH), provFrom-RUN]`. Repro: Rev4b.sweep `-Dn=4000` seed 511 (also 572, 590, 712, 978).
3. [Low] Step 4 overfit: `gap(mode == 3)` dead (`gapMode` returns 0-2) -> delete; `uMin[lo] in 0..g` unexercised (SI_nomin passes all) -> either a test that needs it or remove it; `run == 3` also passes -> pin the threshold with a test or derive it.
4. [Low, plausible] `:379-388` `rejectRoot` learns the samples from `provFrom` came from a copy but sets only `next = -1`, not `astray`; no redo happens on the transport's forward path, and later appends can become provisional again from the same rejected root. Make the reject set astray (or equivalent) with a unit test.
5. [Low] `SampleIndexPropertyTest.kt:764` stale `PROVISIONAL` wording.

Acceptance: Rev4/Rev4b repros committed as tests (fail at 66a850a, pass after); the step 6/7 repros stay 0; 60k sweep soundness failures are exactly KNOWN_UNSOUND; report P5 unexplained and session wrong-place vs 66a850a; all surviving mutants above killed or removed; gradle green. One `fix(waveform): search fixes 5, ...` commit per item or grouped, each with `Root cause:`.


## Fixes 5 results

Item 1 is NOT shipped. Items 2 to 5 are. Scratch: `.scratch/sf5/` (`SI_item1_all.kt` is the full change set with item 1, `SI_fin.kt` the shipped `SampleIndex.kt`).

### Item 1: held back, on the D1 constraint

The reviewer's rule (provisional only while `size - usedP < COPY_REACH`) fixes the repros but takes what an extractor appends after it matched 600 samples of the index for the file's, an assumption nothing checks: copies are short. Asked of longer copies (generator `shapeOf(longCopy = true)`: one copy of 600 to 3000 samples, play on up to 4000; test `searchWithCopiesLongerThanTheCopyReach`, `-DlongSeeds=15000`):

| 15000 long-copy shapes | unsound shapes |
|---|---|
| 66a850a | 29 |
| items 2 to 4 only | the same 29 |
| item 1 (alone, or with 2 to 4) | 31: the 29 and two new, 12519 (toc map, copy 3033 -> 5167, 2111 long) and 12622 (steps map, copy 1100 -> 3770, 2563 long) |

Both are the item-1 rule taking a long copy's continuation for the original's. D1 says no new wrong-audio shapes, so item 1 is not applied; the numbers are reported instead of loosening anything. On the 6 shapes of KNOWN_UNSOUND and 60000 default shapes item 1 changes nothing (same 6, P5 unexplained 2 / 12 instead of 3 / 14, session wrong place 759 / 820 resumes in 93 / 99 shapes).
What item 1 fixes (before -> after, measured in scratch): Rev4 "wobble, much appended" seek 8900 NOT_KNOWN (18 probes) -> found (6); Rev4b.sweep NOT_KNOWN 757 / 2000 -> 0 (1495 / 4000 -> 0); Rev4b.stepBack 391 / 500 -> 0. Those three are in `SampleIndexFixes5Test` as `@Ignore`d tests (they fail at 66a850a and pass with `SI_item1_all.kt`). The bug stays: a resume far below the end followed by a long play-on is NOT_KNOWN on toc maps (the transport redoes from 0).
A sound fix needs something that checks the long copy (a crossing confirmation that does not extrapolate the local slope) and is left to the owner.

### Item 2

`rejectRoot` bars `[max(0, provFrom - COPY_REACH), provFrom - RUN]`, no longer down from the root. Not the reviewer's `max(rootP, ...)`: the original of a copy may start below the root, and that formula bars less than the reach of a copy. With item 1 not applied the reviewer's repro (Rev4b seeds that false-reject, 19 rejects in 4000) still applies and the formula fixes it: the resumes after those rejects that were NOT_KNOWN or wrong: 12 of 12 -> 0 of 12 (measured with item 1 off). Test `aFalseRejectBarsTheReachOfACopyAndNotTheWholeStretchFromTheRoot` (constructs a false reject on a two-slope map through the `provFrom = next + 1` path): fails at 66a850a (target 2200: NOT_KNOWN, the stretch is barred), passes after.

### Item 3

Deleted `gap(mode == 3)`, `wMin` and all `uMin`. The `run == 4 -> 2` branch of `gapMode` is deleted too: with `uMin` gone it is the one condition left, and no test needs it. Measured: a branch that never fires (`run == 99`) passes SampleIndexTest, the property test (54 tests) at 66a850a and at the fixed index; `run == 3`, `run == 2` and `run >= 3` variants pass the same; only `run == 1` fails (pinnedShapesFailNowhere, theGapProbesLookWhereTheCheckpointsMayBe) and `run >= 3` fails the oracle. The step 4 plan's "run == 4 is still required" does not hold for the branch's removal (it held for removing only the `run ==` condition). 60k with the branch removed on the fixed index = 66a850a numbers (below). Seeds 8618 and 26022 stay in PINNED and pass.

### Item 4

`rejectRoot` sets `astray = true` (and `next = -1`, `usedT/usedP = -1`): the pump redoes from 0. Test `aRejectedRootSetsAstrayAndAppendsNothingMore`: fails at 66a850a ("astray after the reject"), passes after.

### Item 5

`PROVISIONAL` now reads "after a resume (provisional: no crossing confirmation or read from 0 has been over it)"; the `PROVISIONAL_CEILING` comment lost "with the 32-sample reach". The ceiling stays 23 (21 of 23 asked, measured). New test `searchWithCopiesLongerThanTheCopyReach` with `KNOWN_UNSOUND_LONG` = the 29 shapes of 66a850a (the default 1500 seeds hit five of them); `-DlongSeeds=15000` is the full run, and catches item 1.

### 60k sweep (`.scratch/sf5/{a,b}_fin.txt`, halves 1-30000 / 30001-60000, `-DsimSeeds=30000 / -DsimFrom=30001 -DsimSeeds=60000`)

| | 66a850a | fixes 5 shipped (items 2-5) | item 1 + reviewer's `max(rootP)` (SI_fix) |
|---|---|---|---|
| unsound | 26098 / 39198 39949 50371 52736 57677 | the same, exactly KNOWN_UNSOUND | the same |
| P5 unexplained (a / b) | 3 / 14 | 3 / 14 | 2 / 12 |
| session wrong place (not astray), resumes in shapes (a) | 759 in 93 of 22461 | 760 in 94 of 22461 | 773 in 93 |
| (b) | 820 in 99 of 22575 | 820 in 99 of 22575 | 829 in 99 |
| most calls / probes | 1018 and 1020 / 32 | 1018 and 1020 / 32 | 1018 and 1020 / 32 |

(One shape more in session wrong place in half a: item 4's astray redo changes one session.) Default suite: session wrong place 64 resumes in 8 of 1809 shapes (ceiling allows 9), P5 provisional 21 of 23 asked.

### Mutants (on the shipped index; all killed)

| mutant | killed by |
|---|---|
| `rejectRoot` without `astray = true` | aRejectedRootSetsAstrayAndAppendsNothingMore |
| `rejectRoot` without `next = -1` | the same |
| bar from `min(rootP, provFrom - COPY_REACH)` (66a850a) | aFalseRejectBarsTheReachOfACopyAndNotTheWholeStretchFromTheRoot |
| `gapMode` `run == 1` | pinnedShapesFailNowhere, theGapProbesLookWhereTheCheckpointsMayBe |
| `gapMode` `run >= 3` | searchAgainstABruteForceOracle |
| the step 8 mutants (no cross, cross always confirms) | not rerun, the code they touch is unchanged |

Gradle: `./gradlew :app:testDebugUnitTest` green (full), `MrTransportTest` not touched.
