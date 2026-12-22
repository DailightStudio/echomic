# Waveform search fixes 4: plan (review of 9aec7fa)

Anchors are at HEAD 9aec7fa. `SI` = `android/app/src/main/kotlin/com/dailightstudio/echomic/SampleIndex.kt`,
`PT` = `android/app/src/test/kotlin/com/dailightstudio/echomic/SampleIndexPropertyTest.kt`,
`UT` = `android/app/src/test/kotlin/com/dailightstudio/echomic/SampleIndexTest.kt` (1101 lines; new tests go before
its last `private fun sampleBytes` at line 1100). Architect scratch with every prototype and sweep log:
`.scratch/arch-sf4/` (build with `build.sh <out> <srcs>`, run with `run.sh <out> -DseedFrom=.. -Dseeds=.. -DsimSeeds=..`).

## The finding, and the conflict

Probes alone can never decide whether the samples appended after a resume can be trusted. Suppose the extractor is
put on an unread copy of a stretch that runs to the end of the index. Every probe at a seek time above the copy's start
then reads the same thing in the copy world as in the true world, and the copy's start can lie any distance below the
checkpoint. Only a read from 0 (or a read of the original across the index end) proves the appended samples.

So "soundness 0 on 1-60000" and "R4 0/72 with ordinary seeks finding checkpoints as a39d6d9 did" cannot both be met
by any rule inside SampleIndex. Measured in scratch: property seeds 1-60000; session sim with 30000 seeds and the exact
place check from step 1; R4 = `.scratch/review-sf3/x4/R4.kt`; AtR = ReviewUnit3 `armingThenRewind`.

| variant (scratch file) | soundness fails 1-30000 / 30001-60000 | session wrong place, not astray (shapes) | R4 NOT_KNOWN /288 | AtR case 0 / case 1 | residue |
|---|---|---|---|---|---|
| HEAD (`SI.kt`) | 0 / 8 | 83 | 72 | found / 5 NOT_KNOWN | 4 WRONG |
| HEAD + steps 3-4 (`SI_fx.kt`) | 0 / 7 | 84 | not run | not run | not run |
| 7B strict, every unchecked append provisional (`SI_m2.kt -DnoCross`) | 0 / 4 (39198 39949 46709 52736) | 81 | 72 | 5 NOT_KNOWN / 5 NOT_KNOWN | 4 WRONG |
| 7A crossing, root-interpolated aim (`SI_m2.kt`) | 1 (26098) / 6 (39198 39949 46709 50371 52736 57677) | 91 | 0 | found / found | 4 WRONG |
| crossing, anchor aim, compare to budget, root not reused (`SI_m7.kt`) | 6 / 7 | 92 (and 3 astrays in one shape) | 0 | found / found | 4 NOT_KNOWN |

Logs: `.scratch/arch-sf4/{cur2_s,fx_a,fx_b,nc_a,nc_b,m2_a,m2_b,m7_a,m7_b}.txt`.

The failures left in the strict variant are not new. In each one, a first resume landed on a copy near the index end
and appended that copy's continuation. A later landing on the copy then agrees with those wrong samples, so it never
goes astray. The test's soundness oracle (PT:445) also counts that later landing as "in the index", only because
`size` grew. The session sim's wrong-place shapes barely move in any variant (81-92 of 30000). Most of them are
landings on unread copies that no probe can tell apart.

**Recommendation: 7A** (crossing confirmation, plus not reusing the root anchor, the one line from `SI_m7.kt`). It is
the only option that keeps ordinary seeks working. 7B fails R4 72/72 and every step back in AtR, including case 0,
which HEAD and a39d6d9 find. That is the "do not ship" regression of fixes-3 item 1.

**Owner decision D1:** accept 7A with a named residue of about 6 unsound shapes in 60000. They are pinned as
`KNOWN_UNSOUND` (step 5), against the requested 0, which no option reaches. If D1 is refused, the only other choice
is 7B, which gives up R4 and AtR. The combination 7A + root skip has not been swept; step 8 measures it.

Steps 1-6 do not depend on D1, and all of them were prototyped in scratch.

## Steps

### Step 1. Session sim: the exact right-place check, and assert it (test only)
PT:574, current:
```kotlin
                val rightPlace = got >= 0 && main.at == ((got - warm) / au).toInt() + s.lead
```
Replace it with the place the resume actually used:
`val rightPlace = got >= 0 && main.at == usedPOf(index) + s.lead`, where `usedPOf` reads the private field `usedP`
(SI:100) by reflection, like `provFromField` at PT:321-322. The old line counts the lead twice: `got` is already in
file frames.

After the play loop (PT:575-585), count `got >= 0 && !rightPlace && !astray` into `silentWrong`, and add each such
seed to a `silentShapes` set.

At PT:607-609, print `wrong place, not astray: $silentWrong resumes in ${silentShapes.size} shapes`, and assert
`silentShapes.size <= SESSION_SILENT_RATE * shapes`. Add the constant next to `SESSION_ASTRAY_RATE` at PT:672, sized
from the number this step measures at the default 2400 sims, with that number in its doc. The measured baseline at
30000 sims is HEAD 83 shapes and 995 resumes, with right-place astray 8 (`.scratch/arch-sf4/cur2_s.txt`).

Also add a test `sessionWrongPlaceSeeds` that runs the session sim on seeds 20000 and 29168 and prints their count.
Do not assert it here; step 7 sets the assertion.

Fix the stale doc at PT:262-264. Its current text, "(A probe that lands on what an anchor or an earlier probe read
is the same landing, ... P5 unexplained went from 14 to 3 of 30000 shapes. ...)", credits the `same` detection,
which was removed. Replace it with a sentence on what is left of the class (the borderline cases), without the
`same` claim.

Done when: PT compiles, and gradle `:app:testDebugUnitTest` shows the new print with the assert green at the
default seeds.

### Step 2. Time base: no drift on chained resumes (SI only, plus one test)
Root cause: SI:263 `offsetUs = times[p] - t` takes `times[p]`, which may itself be an appended time. Each hop adds
the extractor's µs truncation (always the same sign). Measured with `.scratch/arch-sf4/drift/Drift.kt` on HEAD: the
worst time is -14 µs after 30 hops, and 1471 samples are a PCM frame off.

Fix by snapping to the frame grid (prototype `SI_drift.kt`: 0 µs and 0 frames off after 30 hops):
- SI:88: add the fields `snapRate = 0`, `baseFrame = 0L` and `baseExt = 0L`.
- SI:130 (`atStart`) and SI:140 (`lost`): add `snapRate = 0` next to `offsetUs = 0`.
- SI:151, current `val t = timeUs + offsetUs`, becomes
  `val t = if (snapRate > 0) (baseFrame + frameOf(timeUs - baseExt, snapRate)) * 1_000_000L / snapRate else timeUs + offsetUs`.
- After SI:263, add `snapRate = rate; baseFrame = frameOf(times[p], rate); baseExt = t`.

Test in UT: a file of 40000 distinct hashes with a clean linear map. Feed 0..2000, then do 30 times: resume to
`size - 50` and feed 400. After each hop, assert that `frameOf(times[i], rate) == i * au` for every i < size,
reading `times` by reflection. This fails on HEAD (hop 26 or later).

### Step 3. A probe past what was read is past, even with an anchor in the index above it (seed 46709)
Root cause: at SI:640, `if (aT[i] > t && aHi[i] < size) return R_UNKNOWN` returns before `past(t)`. In 46709 the
probe at 31.94 s landed on the unread 2287 (a full run, nowhere in the index). It said nothing because an anchor above
it (35.08 s) was on a copy. The later seek at 32.74 s, on another copy, was then taken.

SI:636-644, current:
```kotlin
    private fun unmatched(t: Long, h: IntArray, n: Int): Int {
        var below = false
        for (i in 0 until aN) {
            if (aT[i] < t) below = true
            if (aT[i] > t && aHi[i] < size) return R_UNKNOWN
        }
        // With none before it, it may be on the samples the decoder fed before the index was there.
        return if (below || !inLead(h, n)) past(t) else R_UNKNOWN
    }
```
Change it so the loop only sets `above = true` for that condition. Then, if `above && n >= RUN && !inLead(h, n)` and
`scan(h, s, 0, -1)` finds `sCount == 0` for each `s` in `0..1` with `n >= s + RUN`, return `past(t)`. `past` already
turns the anchors above into past ones (SI:660-667). Otherwise keep the old returns. (Prototype: `SI_fx.kt`.)

Done when: seed 46709 passes (`-DseedFrom=46709 -Dseeds=46709`), and a UT case rebuilds the 46709 shape (PT's
`shapeOf(46709, Random(46709))`) and asserts no wrong place.

### Step 4. P5 closeness: seeds 8618 and 26022 (SI `search`/`gapMode`)
- **26022.** The weak anchors `1386..INF` (51.93-52.58 s) are neither A nor B for g=1429. `gap()` (SI:425-444) does
  not use them as points, so mode 1 bisects a gap that holds them, and `used()` pushes the probes down toward A.
  Fix: in `gap()`, after the unknowns loop (SI:430-435), also add every `aT[i]` with `tA < aT[i] < tB` and
  `aLo[i] <= g` as a point. Size `pts` as `LongArray(uN + aN + 2)` (SI:426).
- **8618.** The unknowns in the silence straddle g (some candidates at or before g, some after). `gapMode` (SI:531-545)
  sees only `uMax > g`, so it always returns 0, the gap on A, and never probes just above 54.37 s.
  Fix: record `wMin`:
  - add a field next to `wMax` (SI:117), reset it at SI:591, and set `wMin = sInMin` beside `wMax = sInMax` at SI:629;
  - add `uMin` next to `uMax` (SI:379), with its stores at SI:495, SI:513 and SI:517;
  - pass `uMin` to `gapMode` (SI:447, SI:465);
  - in `gapMode`, before `lo < 0 || uMax[lo] > g -> 0`, add
    `lo >= 0 && uMax[lo] > g && uMin[lo] in 0..g -> 2` (the largest gap).

  Prototype `SI_p5.kt`/`SI_fx.kt`: each seed passes, 8618 in 29 probes.

Done when: both seeds pass and the 60k sweep (step 8) shows no rise in P5 unexplained (HEAD: 2 in 1-30000, 9 in
30001-60000).

### Step 5. Pins and ceilings (test only)
- PT:669 `PINNED`: add 16774, 25431, 26098 (mutant-sensitive seeds from the review), 46709 (step 3), 8618 and
  26022 (step 4). Pin a seed only if it passes after steps 3-4 (26098 waits for step 8 under 7A). Seeds that still fail go into a new `KNOWN_UNSOUND` list. After steps 3-4 that is
  39198, 39949, 43400, 45950, 50371, 52736, 57677 (`fx_b.txt`). After 7A it is about 26098, 39198, 39949, 50371,
  52736, 57677; step 8 sets the final list. Give it the doc "copy appended at the index end, see D1".
  A test runs them and asserts each fails only with the known message. Remove a seed from that list once it passes.
- PT:658 `SESSION_PINNED`: add 8363 and 12164 (and 20000 and 29168, once step 7 settles them).
- PT:680 `PROVISIONAL_RATE = 0.08` does not catch a return to all-provisional (6.5%). Replace the rate with an
  absolute ceiling, `PROVISIONAL_CEILING` = the count measured at the default 1500 seeds after step 7 plus 2, and
  assert at PT:642 `prov <= PROVISIONAL_CEILING`. Then all-provisional (which multiplies the class) fails it.

### Step 6. Committed repros (test only; the asserts land with step 7)
Copy these into UT as tests. Each asserts what step 7 must deliver:
- `skipPastAfterRewind` from `.scratch/review-sf3/x4/R4.kt`: assert NOT_KNOWN == 0 of 288 (7A) or <= 72 (7B).
- `armingThenRewind`, both cases, from `.scratch/review-sf3/extra/ReviewUnit3.kt:71-89`. Case 1: read 0..2000, back to
  1500, skip to 2400, play to 25000. In both cases the seeks back to 24800, 24000, 22000, 15000 and 5000 are each
  found within 1 s (7A).
- `residue` from ReviewUnit3.kt:31-47: assert no "WRONG PLACE", meaning `got < 0 || pOf(got) == c.at`.
  HEAD fails all 4 cases.

These are the PROV_REACH mutant killers. R4 fails any distance gate that leaves the provisional mark on after a skip
past what was read. Run `.scratch/review-sf3/x4/mutres.txt`'s mutants (r16, r24, reach48, refreshAll), plus "no
cross" and "cross always confirms" for 7A. Each must fail at least one default test.

### Step 7. Provisional mechanism (blocked on D1)
Common to both options:
- Delete `provArmed` (SI:110, :250, :265) and `PROV_REACH` (SI:806-807).
- At SI:197, every append while `!checked` starts the provisional stretch:
  `if (!checked && provFrom == INF) { provFrom = size; rootT = usedT; rootP = usedP }`, with two new fields next
  to `usedP` (SI:100). Clear them where `provFrom = INF` is set (SI:167, :180, :183).
- Rewrite the class doc at SI:64-76 to say this, with the conflict sentence above.

**7B (strict).** Nothing more.

**7A (crossing confirmation)**: port `cross` and `rejectRoot` verbatim from `.scratch/arch-sf4/SI_m2.kt` (the
measured variant).
- After `val meter = Meter()` (SI:231), add `crossUsed = 0`. Then, if `provFrom < size && provFrom <= g + RUN`, run
  `try { cross(CountingCursor(probe, meter), meter) } catch (e: Exception) { return NOT_KNOWN }`.
- The cross seek counts as probe 1 of `PROBES_MAX`: set `crossUsed = 1` at its `seekTo`, and start `search` with
  `var probes = crossUsed; crossUsed = 0` at SI:383. Without this the prototype reached 33 probes (`m_a.txt`: 194
  failures).
- `cross` does the following:
  - Take the lowest strong anchor with `aT < rootT`, `aLo + RUN <= provFrom` and `aLo < rootP`, or (0, 0) if there
    is none.
  - Aim at `max(xL, provFrom - ((CURSOR_BUDGET/2)/3 - RUN - 2))`. Get the seek time by interpolating between that
    anchor and (rootT, rootP).
  - Read RUN+1 hashes and take a strong landing c (s = 0 or 1).
  - Not strong: if the run is nowhere in the index and not `inLead`, call `rejectRoot`; otherwise it is
    inconclusive.
  - If `c > rootP + 1`, call `rejectRoot`.
  - Otherwise compare forward up to `min(size, provFrom + RUN)` within about half the budget. A mismatch or EOF at
    `i >= provFrom` calls `rejectRoot`; an earlier mismatch is inconclusive. A full match confirms (`provFrom = INF`).
- `rejectRoot()`: `copied(minOf(rootP, maxOf(0, provFrom - COPY_REACH)), provFrom - RUN)`, then `size = provFrom`,
  `aN = 0`, clamp `softSize`, `if (next > size) next = -1`, and clear prov/root.
- `best()` (SI:272-281): after `if (!aStrong[i] || aLo[i] > g) continue`, add
  `if (provFrom < size && rootT >= 0 && aT[i] == rootT) continue`. While unconfirmed, the root may be a copy. This
  turns residue's 4 WRONG places into NOT_KNOWN (measured in `SI_m7.kt`).

Known residue of 7A: the cross landing is itself on the same copy (26098: the aim follows the root's seek time into
the copy), or the copy runs on identically for more than RUN samples past the index end (57677, 39949). Do not widen
the comparison or change the aim in this step. `SI_m7.kt` tried both and measured worse (6 failures in 1-30000).

### Step 8. Validation (reviewer)
- 60k sweep in two halves via `.scratch/arch-sf4/run.sh` with PT copied in. Soundness failures must equal exactly
  the `KNOWN_UNSOUND` list of the chosen D1 option, and no others.
- R4 per the D1 option. Session asserts green. Most probes <= 32, most calls <= 1024.
- Mutants from step 6 killed. `cd android && ./gradlew :app:testDebugUnitTest` green with
  JDK `C:\UnityEditors\6000.3.25f1\Editor\Data\PlaybackEngines\AndroidPlayer\OpenJDK`.

## D1 decision (owner, 12-22 18:43 KST): option A, the crossing confirmation (7A). Pin the remaining wrong-audio seeds as KNOWN_UNSOUND.

## Step 8 results (test only, no source change)

Sweeps with the PT of HEAD 5f40b3d, `-DseedFrom=1 -Dseeds=30000 -DsimSeeds=30000` and `-DseedFrom=30001 -Dseeds=60000`.
Scratch: `.scratch/s8/` (variants `SI_*.kt`, logs `a_*.txt` = 1-30000, `b_*.txt` = 30001-60000, mutants `mut_*.txt`).

| check | target | measured |
|---|---|---|
| soundness failures 1-60000 | exactly KNOWN_UNSOUND (26098 39198 39949 50371 52736 57677) | exactly those 6 (26098 in 1-30000; the other 5 in 30001-60000) |
| R4 skipPastAfterRewind | 0 of 288 NOT_KNOWN | 0 of 288, 0 wrong place |
| armingThenRewind | found, both cases | NOT_KNOWN 0 and 0 |
| residue | no WRONG PLACE | green |
| most probes / most calls | <= 32 / <= 1024 | 32 / 1018 (30000 sims), 1020 (30001-60000), 1012 (default) |
| P5 unexplained, 1-30000 / 30001-60000 | no rise (2 / 9) | **3 / 14: met in the default run, not in the sweep** |
| session wrong place, not astray, default 2400 sims | <= 0.5% of shapes | 8 of 1809 shapes (65 resumes); the ceiling allows 9 |
| session wrong place, 30000 sims | HEAD before step 7: 83 shapes | 93 of 22461 shapes (759 resumes); 20000 and 29168 still wrong place (26 resumes) |
| session astray, 30000 sims | <= 3% | 474 shapes of 22461 (2.1%) |

Default suite run three times: the SampleIndex prints are identical in all three (the sims are seeded, so the 8 of 9 margin
does not flake; it is one shape, and any change that adds two shapes fails it). One of the three runs failed
`MrTransportTest.shutdownThatGivesUpWaitingUnloadsTheNativeSide` (a timing test, not SampleIndex).

### A/B of the P5 and session rises (30000-sim half / 30001-60000 half)

| variant | P5 unexplained | session wrong place, 30000 sims | soundness failures |
|---|---|---|---|
| HEAD (extrapolate when the aim is at or above the root, root skip) | 3 / 14 | 93 shapes, 759 resumes | the 6 |
| no root skip in `best()` | 3 / 13 | 91, 848 | the 6 |
| no extrapolation, plan's formula and `c > rootP + 1` always | 150 / 188 | 95, 738 | the 6 |
| neither | 150 / 188 | 92, 835 | the 6 |
| no extrapolation, aim clamped to the root | 0 / 9 | 91, 739 | the 6 |
| extrapolation, but no reject on "run nowhere in the index" when the aim is above the root | 0 / 9 | 93, 771 | the 6 and **6852** |

- P5: the rise is the extrapolation, not the root skip (the root skip adds 47568 only, and only together with the extrapolation).
  The 6 shapes are 9232, 13645, 35426, 38218, 44721 and 47568. In each, the root is far below the first provisional sample, the seek time
  extrapolated past the root lands just past the index end on a run that is nowhere in the index, and `cross` rejects the root
  and drops everything appended. In a clean file that is wrong (35426: no copy at all), but the same landing in 6852 (a copy
  at 1826 to 2452, root on the copy, landing on the unread 2415) is the right reject. The index cannot tell them apart.
  Not rejecting when the aim is above the root clears the P5 rise and makes 6852 a seventh unsound shape (wrong audio),
  which D1 does not allow. Clamping the aim to the root (no extrapolation) clears it too, but then `cross` cannot reach the first
  provisional sample when the root is far below it, and `whatWasPlayedOnAfterAForwardSeekIsFoundAgain` fails (the
  plan's formula, which extrapolates the same way unconditionally, is the 150 / 188 row).
  So the 6 NOT_KNOWN shapes are the price of the one unsound shape; kept. 6852 is pinned in `PINNED`, which kills that variant.
- Session: the rise from HEAD's 83 (84 with steps 3 and 4) is 7A itself (the plan measured 91 for `SI_m2`, 81 for 7B). The root
  skip and the extrapolation move it by 2 shapes each (the root skip cuts the resumes by 89). Nothing there is a regression
  of the step 7 code.
- `gapMode`'s `run == 4` (step 4) is still required: without it `pinnedShapesFailNowhere`, the sweep and two UT cases fail.

### Mutants (`mut_*.txt`, `./gradlew :app:testDebugUnitTest --tests '*SampleIndex*'`)

| mutant | killed by |
|---|---|
| no cross | knownUnsound..., searchAgainstABruteForceOracle, whatWasPlayedOn..., skipPastAfterRewind, armingThenRewind |
| cross always confirms | pinnedShapesFailNowhere, aSessionDoesNotGoAstray..., residue, samplesAppendedAfterACopy... |
| no `run == 4` in `gapMode` | pinnedShapesFailNowhere, searchAgainstABruteForceOracle, readSilenceOf12s..., aCopyThatWentAstray... |
| no root skip in `best()` | residue |
| plan's formula, no extrapolation | whatWasPlayedOn..., pinnedShapesFailNowhere, theGapProbesLook..., searchAgainstABruteForceOracle |
| no reject when the aim is above the root | passed every default test before 6852 was pinned; now `pinnedShapesFailNowhere` |

The step 6 mutants r16, r24, reach48 and refreshAll changed `PROV_REACH`, which step 7 deleted, so they have nothing to change.
