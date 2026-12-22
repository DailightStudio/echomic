# Waveform: redesign of the checkpoint search (SampleIndex.resume). Lines at 178108f.

Do not patch the old search again. Replace `SampleIndex.search/locate` with the design below. Its contract is
written as tests (step 2 and step 3). If a test in this plan fails, the algorithm is wrong. Do not weaken the
test, and do not exclude the case unless the test says why in writing.

## 1. Decision

The new search is a **monotone bracket search over the seek time `t`, driven by anchors**. An anchor is a fact
that a probe learned: "a seek to `t` lands on index sample `p`", or "on some sample in `[lo, hi]`". Anchors are
kept for as long as the index lives. Silence and other repeated content are never read through. Each probe
reads a fixed 8 or 9 samples, and a counter puts a hard limit on the cursor calls of each resume.

### What the extractor really does (AOSP `frameworks/av`, main branch, fetched 2026-12-22)

Sources:
- `https://android.googlesource.com/platform/frameworks/av/+/refs/heads/main/media/module/extractors/mp3/MP3Extractor.cpp`
- `.../mp3/XINGSeeker.cpp`
- `.../mp3/VBRISeeker.cpp`
- `.../aac/AACExtractor.cpp`

- **F1, deterministic.** In `MP3Source::read` (around lines 494-521), a seek works out `mCurrentPos` from
  `seekTimeUs` alone. That is done by `XINGSeeker::getOffsetForTime` or `VBRISeeker::getOffsetForTime`, or else
  by the CBR formula `mFirstFramePos + seekTimeUs*bitrate/8e6`. The seek also resets `mBasisTimeUs` and
  `mSamplesRead`, so no state from an earlier seek is carried. The landing is therefore a pure function of
  `(file, t)`. The decoder's extractor and the probe land on the same sample for the same `t`. The `LOST` path
  stays only as a backstop.
- **F2, monotone in practice, but not checked by AOSP.**
  - The CBR mapping is linear.
  - VBRI adds up segment sizes cumulatively (VBRISeeker.cpp 164-183), so it is a non-decreasing step function.
  - XING interpolates its TOC (XINGSeeker.cpp 48-80). This is monotone only if the TOC is non-decreasing, and
    nothing validates that.
  - The design therefore assumes monotonicity and detects when it is broken. A violation gives `NOT_KNOWN`.
- **F3, coarse reachability.** With VBRI, seeks can only land on segment boundaries (`*timeUs = nowUs`). It may
  be that no seek lands inside the drop window. In that case the answer must be `NOT_KNOWN` or the best anchor
  inside the drop bound. It must never be a sample that was not verified.
- **F4, false sync.** After the seek, the 4-byte header test at `mCurrentPos` accepts a matching header with no
  `Resync` validation (about line 546). The first sample after a landing can therefore be a garbage frame, and
  the reader resyncs after it. This garbage is deterministic, so the main cursor reproduces it. The design
  allows a skip of 1.
- **ADTS AAC** (AACExtractor.cpp 170-178 and 280-304) builds an offset vector for every frame when the file is
  opened, and seeks by `seekTimeUs / mFrameDurationUs`. Seek and sequential labels agree exactly, so the first
  probe (`t = times[g]`) lands at once.
- **MPEG4/M4A** was not fetched or verified. Its seek goes through the sample table, so I expect it to behave
  like ADTS. The design does not rely on that.

### Alternatives

- **(a) Store `sampleTime` with each entry and seek straight to it.** As literally proposed, this is rejected.
  `times[]` already stores the sequential `sampleTime` (`fed()`, SampleIndex.kt:85-118, with `offsetUs = 0` on a
  read from 0). For MP3, seeking to that time goes through the byte map, which is the bug itself (F1). What *is*
  repeatable is the `t` → sample relation learned by a probe (F1). The design keeps exactly that as **persistent
  anchors**, which is (a) in its correct form. For ADTS and MP4 it reduces to (a), because the first probe at
  `times[g]` is already exact.
- **(b) Monotone bisection with a silence run-length table.** The bisection is adopted. The run-length table is
  rejected because it is not needed. Silence is never walked through. A landing in silence is "weak": a set of
  candidate positions found by one scan of the index, which only moves the bracket when the anchors around it
  decide the direction. That also removes `MAX_ALIKE` and the 12 s limit (review item 5).
- **(c) Drop the search for targets past the read part.** Rejected. It is the same search with
  `g = size - RUN`, so the code gets no simpler. Without it, a forward seek from far behind re-decodes the whole
  read part.

## 2. Contract of `SampleIndex.resume(probe, main, frame, rate, from)`

The signature and return codes stay as they are, so `PcmDecoder.resumeAt` (PcmDecoder.kt:211-226) and
`MrTransport.doSeek` (MrTransport.kt:398-451) do not change.

### Definitions

- `targetUs = frame*1e6/rate`.
- `g` is the largest index with `times[g] <= targetUs - WARM_US`, capped at `size - RUN`. Find it with a linear
  scan from the end. Do not assume `times` is sorted.
- A **strong** landing is one where the RUN hashes read at offset `s ∈ {0, 1}` are pairwise distinct and match
  exactly one position `p` in `[0, size-RUN]`.
- An **eligible** checkpoint `p` is a strong anchor with all three of:
  - `p <= g`;
  - `times[g] - times[p] <= DROP_MAX_US`;
  - when `from in 0..frame`, `times[p] >= from*1e6/rate`.

### Returns

1. **No search at all** (zero cursor calls) when any of these holds:
   - `size < RUN`;
   - `times[g] - WINDOW_US <= 0`;
   - `from in 0..frame && times[g] - WINDOW_US < fromUs`.

   This keeps the current rules of SampleIndex.kt:139 and :144.
2. **Found.** The return is `frameOf(times[p]) + warmFrames`. `main` sits on index sample `p`: `main` was seeked
   to that anchor's `t`, advanced `s` times, and its hash equals `hashes[p]`. The result satisfies:
   - it is `<= frame`;
   - it is `> 0`;
   - it is past `from` for a forward target;
   - for a target inside the read part, `targetUs - times[p] <= DROP_MAX_US + WARM_US + one sample`.
3. **`NOT_KNOWN`.** `main` gets no calls at all. Only `probe` was used.
4. **`LOST`.** This is the only case where `main` moved and is not on `p`. It is unchanged: the caller goes to 0.
   Nothing else ever leads to a read from 0 on a forward seek.

### Budget

- Each resume makes at most `CURSOR_BUDGET = 1024` calls to `seekTo`, `timeUs`, `hash` and `advance`, counted
  across `probe` and `main`. A counting wrapper inside `resume` enforces this.
- When the probe would go over `CURSOR_BUDGET - 8`, the search stops and uses the best eligible anchor so far.
- A probe costs at most `1 + 3*(RUN+1) = 28` calls, so `PROBES_MAX = 32` is about 900 calls.
- The CPU cost is one O(size) scan of the index per probe. At `MAX_SAMPLES` that is at most about 8M int
  compares.

### Evidence rules

- A strong landing is accepted as place. An unread byte-identical copy of read music is caught later by
  `astray`, as today.
- A weak landing (alike pair in the run, or more than one match) gives the candidate set
  `C = {m : the run matches at m, loB(t) <= m <= hiB(t)}`, plus the value `∞` whenever
  `hiB(t) >= size`, because the landing may then be unread. Here:
  - `loB(t)` is the maximum `lo` of the anchors at `t' <= t`;
  - `hiB(t)` is the minimum `hi` of the anchors at `t' >= t`.
  - So unread repeated content is never evidence: `∞` is always a candidate until a strong anchor above proves
    the landing was read.
  - Read repeated content is weak evidence: it can only move the bracket in a direction that every candidate
    agrees on.
- An unmatched landing (no match at `s=0` or `s=1`, or `timeUs < 0`) is recorded as `PAST` with `lo = size`. This
  only holds when some strong anchor lies at a `t' < t`. Otherwise the landing may be in the `lead` samples, so it
  is unknown.

### Conflicts (monotone violations)

- `PAST(t1)` with `t1 < t2` against `strong(t2, p2 < lo1)`: `t2` is re-recorded as `PAST`. It is an unread copy.
- A strong/strong conflict (`t1 < t2`, `p1 > p2`) ends the resume with `NOT_KNOWN`. Nothing moved, and the
  anchors are cleared.

## 3. The algorithm (SampleIndex.kt)

### State added to `SampleIndex`, kept across resumes

- Anchors, sorted by `t`, at most `ANCHORS = 64`:
  - `aT: LongArray`;
  - `aLo: IntArray`;
  - `aHi: IntArray`, where `Int.MAX_VALUE` means unbounded or `∞`;
  - `aSkip: ByteArray`, where a strong anchor has `lo == hi`.
- When the table is full, clear it.
- In `fed()`, at the truncation `size = next` (SampleIndex.kt:100), clear all anchors. They may point into
  entries that came from a copy.
- `atStart()` and `lost()` leave the anchors alone. Anchors are facts of the file.

### `resume`

1. Apply the no-search rules (contract 1).
2. **Cache hit.** If an eligible strong anchor already has `times[g] - times[p] <= GOOD_US`, go straight to
   step 6.
3. **Bracket.**
   - `A` is the anchor with the largest `t` whose `hi <= g`. If there is none, use the implicit origin
     `(t=0, x=0)`. It is never a checkpoint.
   - `B` is the anchor with the smallest `t` whose `lo > g`. If there is none, `B` is unbounded.
   - `U` is the list of unknown probe times in this resume, each with the hashes that were read.
4. **Loop** while `probes < PROBES_MAX` and the budget allows.

   **a. Choose `t`.** Use times-space coordinates: `x(p) = times[p]`, `x(PAST) = times[size-1]`, and
   `xAim = times[g] - GOOD_US/2`.
   - If the last probe was unknown, use the midpoint of the largest gap between consecutive points of
     `{tA} ∪ U ∪ {tB}`. When `B` is unbounded, use `tB = tA + 2*(max(U) - tA)`.
   - Else, if `B` is unbounded, extrapolate:
     - `t = tA + (xAim - xA) * slope`;
     - `slope` comes from the two latest point anchors, and defaults to 1.0;
     - if the previous probe also went below, gallop instead with `t = max(that, tA + 2*(tPrev - tA))`.
   - Else, use the secant between A and B, clamped to `[tA + w/8, tB - w/8]` where `w = tB - tA`. Every second
     decisive probe that did not halve `w` uses the plain midpoint, so the bracket at least halves every two
     probes.
   - Stop when `tB - tA <= 1`.

   **b. Observe.** Call `probe.seekTo(t)`, then read hashes until RUN+1 are read or `timeUs < 0`. Read the extra
   sample only when `s=0` gives no strong match.

   **c. Classify** by the evidence rules, then insert the anchor:
   - strong: `(t, p, p, s)`;
   - `PAST`: `(t, size, ∞)`;
   - weak with `min C > g`: `(t, min C, ∞ or max C)`, which becomes the upper bracket;
   - weak with `max C <= g` (and no `∞` in `C`): `(t, min C, max C)`, which becomes the lower bracket. It is not
     a checkpoint.
   - Otherwise add `t` to `U`.

   Apply the conflict rules.

   **d.** After a new strong anchor, re-classify every member of `U` with its stored hashes. The scan is
   O(|U| * size).

   **e.** Stop when the best eligible strong anchor has `times[g] - times[p] <= GOOD_US`.
5. If there is no eligible strong anchor, return `NOT_KNOWN`. `main` has not been touched.
6. **Move `main`.** Call `main.seekTo(aT)`, then advance `aSkip` times (only while `timeUs >= 0`, as at
   SampleIndex.kt:161-163).
   - If `t < 0` or `hash != hashes[p]`, return `LOST`.
   - Otherwise set `next = p`, `wait = 0`, `offsetUs = times[p] - t` and `checked = false`, as at :166-169, and
     return the frame.

### Constants

| Constant | Value | Note |
|---|---|---|
| `RUN` | 8 | unchanged |
| `WARM_US` | 300 ms | unchanged |
| `WINDOW_US` | 4 s | now used only by the no-search rules |
| `GOOD_US` | 1 s | |
| `DROP_MAX_US` | 12 s | the old 3 windows of 4 s |
| `PROBES_MAX` | 32 | |
| `CURSOR_BUDGET` | 1024 | |
| `ANCHORS` | 64 | |

## 4. Steps

### Step 1: replace the search (SampleIndex.kt only)

Anchors, all at 178108f, verified:

| Lines | What is there | Action |
|---|---|---|
| 16-46 | class KDoc | rewrite it to state the contract of section 2, in short form |
| 120-171 | `resume` (current window loop at 140-154; main move at 156-170) | replace the body. Keep the main-move part (156-170) as step 6 |
| 173-174 | fields `found`, `foundSkip` | delete |
| 176-221 | `search()` | delete |
| 223-269 | `skipped` and `locate()`, including the alike walk at 237-243 | delete |
| 271-280 | `longestStretchOf()` | delete |
| 294-295 | `MAX_ALIKE` | delete |
| 301-302 | `WINDOWS` | delete |
| 304-305 | `STEP_US` | delete |
| 307-308 | `TRIES` | delete |
| 100 | `size = next` in `fed()` | add the anchor clear here |

- Add the private helpers `observe`, `classify`, `bracket` and `nextT`, the anchor arrays, and a private
  `CountingCursor(c, budget)` wrapper.
- Add the constants from section 3.
- `PcmDecoder.kt`, `MrTransport.kt` and `Checkpoints` (SampleIndex.kt:332-380) stay **unchanged**.
- All existing tests in `SampleIndexTest` and `MrTransportTest` must pass without edits. The only exception is
  the test deleted in step 2. If an existing test fails, compare it against the contract before touching it, and
  write the reason in the commit.

### Step 2: test harness, review tests, and the deleted vacuous test (SampleIndexTest.kt)

Make these changes to the fake `Cursor` (SampleIndexTest.kt:18-48):

- Add `var calls = 0`, incremented in `seekTo`, `timeUs`, `hash` and `advance`.
- Add the optional parameter `garbage: (Long) -> Boolean = { false }`. When it is true for the seek time, the
  first `hash()` after `seekTo` returns a value that no sample has, and the first `advance()` only clears the flag.
  This models F4.
- Add map helpers next to `linear` (:50):
  - `toc(knots)`: monotone piecewise linear;
  - `steps(k)`: VBRI-like segments;
  - `nonMonotone()`: for the conflict test.

Delete `noIndexIsMadeExceptWhereKeepCheckpointsAsksForIt` (SampleIndexTest.kt:255-282). This is review item 4: it
greps source text. The behaviour it claims is already asserted by
`aDecoderThatWasNotAskedKeepsNoIndexAndOpensNoSecondExtractor` (:402) and
`aDecoderThatWasAskedKeepsTheIndexAndOpensTheSecondExtractorWhenItResumes` (:423).

Add these named tests, one per review item:

1. `unreadSilenceThenACopyOfReadMusicIsNeverEvidenceOfPlace` (review item 1).
   - Shape: the read part is `0..R`. After it comes unread silence of 1, 40 and 2000 samples, then a
     byte-identical copy of `[R/4, R/4+300)`. Use a map at 86 %, 100 % and 200 % that puts the first probe
     inside the unread silence. The target is `R - 100` samples.
   - Assert: found; `main.at` is the sample the frame says (`assertOnTheFrameItSays`); `main.at < R`; never
     `NOT_KNOWN`.
2. `readSilenceDoesNotCreep` (review item 2).
   - Shape: silence of 1, 8, 200, 1000 and 5000 samples inside the read part, ending 0.5 s or 2 s before the
     target, with containers at 50 %, 86 %, 100 % and 200 %.
   - Assert: found within `GOOD_US + one sample`, and `probe.seeks <= 12`.
   - Separately, with a linear map and no silence: `probe.seeks <= 3`.
3. `aResumeNeverExceedsTheCursorBudget` (review item 3).
   - Shapes: the whole file silent; music islands of one sample every 2 samples; unread silence to the end of
     the file; maps `steps(4)` and `nonMonotone()`; garbage on every landing.
   - Assert: `c.calls + c.probe.calls <= SampleIndex.CURSOR_BUDGET` for each resume (counted from 0).
4. Item 4 is the deletion above. No new test.
5. `readSilenceOf12sOrLongerDoesNotStopTheSearch` (review item 5), with silence of 12 s, 30 s and 130 s
   (5000 samples) in the read part:
   - (i) The silence ends 1-3 s before the target, so there is music in the window. Assert: found within
     `GOOD_US + one sample`.
   - (ii) The silence covers the target, and music ends at most 10 s before the target. Assert: found, and the
     drop is at most `DROP_MAX_US + WARM_US + one sample`.
   - (iii) The silence covers the target, and music ends more than 12 s before the target. Assert: `NOT_KNOWN`,
     `c.seeks == 0` and `c.at` is unchanged.

Add these contract tests:

- `aSecondResumeNearTheFirstUsesItsAnchors`: the second resume to the same target makes 0 probe seeks.
- `aFalseSyncLandingIsSkippedOnBothCursors`: uses `garbage`; found, and `main.at` is right.
- `aStrongConflictIsNotKnownAndMovesNothing`: uses `nonMonotone()`.
- `aForwardSeekNeverReturnsZero`: across all of the shapes above, `got != 0L` unless `LOST`.

### Step 3: property test against a brute-force oracle (new file `SampleIndexPropertyTest.kt`)

Run `seed in 1..1500` with a fixed `java.util.Random(seed)`. Report every failure with the seed and the shape.

**Generator:**
- `N` in 2000..12000 samples.
- `lead` in 0..3.
- The read part `R` in `RUN+1..N`.
- 0-4 silences of hash 7, with lengths drawn log-uniform over 1..5000 and clamped to `N`.
- 0-2 copies: a byte-identical segment of 8..500 samples taken from earlier in the file.
- The container is 50 %..200 %. The map is `linear`, a random monotone `toc` with 100 knots, or `steps(k)` with
  `k` in 20..200.
- Garbage on landing in 10 % of shapes.
- The target frame is uniform in `[0, N*au)`. `from` is -1 or uniform.

Use the same `SampleIndex` for 3 resumes per shape, so that persistent anchors are exercised.

**Oracle (brute force, ground truth from the fake):**
- Enumerate `t` over a grid of step `claimedUs/(4N)` on `[0, claimedUs*1.1]`. Record `L(t)`, the true sample
  index, and whether the landing has garbage.
- A sample `p` is **reachable-strong** when some grid `t` lands on `p`, the run at `p` has RUN pairwise distinct
  hashes, and the run is unique in `hashes[0, size-RUN]`.
- `best` is the reachable-strong eligible `p` (contract definitions) with the largest `times[p]`.

**Properties (all shapes):**
- P1, soundness. If found: `main.at - lead == p`, where `p` is the sample the returned frame says. The one
  exception is a shape with copies, where `main` may sit on an unread copy with the same RUN hashes. Count those
  cases, and assert that feeding on from there sets `astray` before the copy ends.
- P2. `NOT_KNOWN` means `main.calls` did not change.
- P3, bounds. If found:
  - the result is `<= frame` and `!= 0`;
  - the result is past `from` for a forward target;
  - for a target in the read part, the drop is at most `DROP_MAX_US + WARM_US + one sample`.
- P4, budget. Calls per resume are at most `CURSOR_BUDGET`.
- P5, completeness. This applies only to clean shapes: no copies, `linear` or `toc` map, no garbage. If
  `times[g] - times[best] <= WINDOW_US`, then found, and `times[g] - times[p] <= WINDOW_US`.

Keep the run under about 20 s on the JVM. Reduce the seed count before reducing `N`.

### Step 4: docs only

Update the comment in `MrTransport.kt:47-58` only if a sentence there contradicts the contract. The behaviour of
`doSeek` is unchanged. Do not touch the UI files; another coder may have uncommitted changes there.

## 5. What gets deleted

- **SampleIndex.kt:**
  - `search()` (176-221);
  - `locate()` and `skipped` (223-269);
  - `longestStretchOf()` (271-280);
  - the fields `found` and `foundSkip` (173-174);
  - the window loop in `resume` (140-154);
  - the constants `MAX_ALIKE`, `WINDOWS`, `STEP_US` and `TRIES`;
  - the round 10 KDoc paragraph about walking through silence (32-35).
- **SampleIndexTest.kt:** `noIndexIsMadeExceptWhereKeepCheckpointsAsksForIt` (255-282).
- **Nothing** in PcmDecoder.kt, MrTransport.kt or MrTransportTest.kt.

## 6. Unverified, and stated as such

- The MPEG4 extractor's seek was not read.
- No device run was made. F1 and F2 are read from AOSP main, not from each vendor's extractor, so the conflict
  rule and `LOST` remain the guards.
