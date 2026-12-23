# Waveform search fixes 14: past the index cap, and tests that can fail

The review of 7be2a43 (fixes 13) says ship: no undetected wrong part under the cap (14,000 user seeks, 4,740 fault seeks, 15 of 16 mutants killed). What is left, all to be fixed. Code: `SampleIndex.kt` (line numbers at 7be2a43).

## 1. Past the cap (older)
- `fed()` returns at `size >= cap` (264-268) before the witness compare, and `!ix.full` (1365) lets a place be taken with no witness. Reproduced at the default cap: file of 2^18 + 60,000 samples, a stretch that
  starts 200 or 1,000 samples before the cap (it may also run past the cap by 0, 300 or 3,000), an identical copy 8,000 to 40,000 samples later, claimed length about 3% long, a seek past the cap: 72 of 1,080 tries play another part, `astray` stays false.
- Every seek past the cap is placed at `cap-24` and decodes from there: a target of cap + 50,000 decodes about 21 min 47 s of audio first.

Decided:
- **a. Raise `MAX_SAMPLES` to 2^21.** Arrays grow with the file (12 bytes a sample), so only long files pay: 24 MiB steady and 32 MiB live at the last growth for a full index. At 26 ms a frame (44.1 kHz) that is 15.2 h, and a 200 MiB import at
  32 kbps is 14.6 h, under it. At 48 kHz (24 ms) that file has about 2,184,533 frames, over 2^21 (the cap is 14.0 h), and 20 ms packets reach the cap at 11.7 h: ordinary files can fill it, and b applies there. The reviewer measured 2^20 (scan 0.55 to 0.7 ms, worst resume about 0.5 s, desktop JVM); measure 2^21 the same way. If growing the arrays runs out of memory, the index is
  treated as full where it stands, not a crash. If the growth or the scan cost turns out clearly worse than twice the 2^20 figures, stop at 2^20 and say so.
- **b. A full index gives no place** (option (c) of the fixes 13 handoff): once full, a seek by decoding goes from 0 or stays on the decoder's own extractor when that one read in order and lies before the target. Wrong audio is
  impossible there; the price is waiting, only in files over the cap. If a place can be proven safe when full (for instance the compare covers the whole way to the target), keep it only with a test that proves it.
- Tests with a small cap and with the reproduction above at the default old cap value passed in: red before, green after.

## 2. Sweeps that cannot fail on the comparison (new in 7be2a43)
`SampleIndexSweepTest.kt:24-37`, `MrFlowHarness.kt:215`: with the comparison disabled (`SampleIndex.kt:270`) all five flows still report 0. They prove a witness is held, not that a wrong part is found.
Add the shape class of the pinned seeds to the ranges and assert a non-zero count of detected cases per group. Disabling the comparison must turn the sweeps red (show it).

## 3. Two loosened tests (new in 7be2a43)
`SampleIndexFixes12Test.kt:387-400` `aShortIndexIsNotSlowerThanBefore`: "before" is now a source that always reads from 0, so nearly anything passes. Compare with a fixed number of calls measured on the present code.
`:342`: the negative control (wrong > 0 without the witness) was removed. Bring back a control that shows the six seeds discriminate.

## 4. An untested line (new in 7be2a43)
`SampleIndex.kt:1307` (`probe = witness` in `holdWitness`): removing it passes all tests. By reading, a re-read from 0 that differs from the index drops the witness (250), and the next hold would leave one extractor open until `close()`. Add the test, or remove the line if it cannot matter (prove which).

## Left for the device check, not for this step
Time to open the second extractor at the first seek of every indexed track (also those with a right length), its advance during playback, `.aac` and `.amr`, a negative first timestamp, a sample over 64 KB.

## Rules
One commit, `fix(waveform): search fixes 14, ...`, with `Root cause:` and the regression test file. The invariant of fixes 13 stays. All JVM tests pass. No more than 3 extractors.

## Results

All four done. 2^21 is kept. Regression tests: `SampleIndexFixes14Test.kt`.

### 1. Past the cap
- `MAX_SAMPLES` = 2^21. `grow()` catches `OutOfMemoryError` and sets `cap = size`.
- A full index gives no place (`place()`), `resume()` needs a witness or `readToEnd` also when full, and a placed decoder that reaches the cap is astray (redo from 0). The witness is still taken (`takeWitness`). No place was kept
  as "proven safe".
- Red before (only the `cap` and `grownTimes` parameters added): 5 of 6 tests. A full index gave a place (553518); the reproduction at cap 2^18 had 25 seeks playing another part (e.g. before 200, over 0, gap 8,200, past: 700
  samples wrong); a placed decoder was not astray; the OOM was thrown. The sixth test is item 4.
- The reproduction needs a claimed length of 97% (the seek lands about 8,000 samples further at the cap) and a decoder moved back before the seek.

Cost, desktop JVM, index of cap - 1 samples, 6 file kinds x 6 seek factors x 6 targets = 216 resumes, anchors reset before each:

| | 2^20 | 2^21 |
|---|---|---|
| scan, ms (median of 41), all-distinct / periodic | 0.49 / 0.49 | 1.01 / 0.97 |
| scan, ms, all one hash / mostly silence | 8.5 / 9.0 | 18.0 / 17.3 |
| scan, ms, gaps / three values | 4.6 / 3.6 | 1.0 / 7.4 |
| resume, ms, median / p95 / worst | 361 / 1,135 / 1,840 | 757 / 2,424 / 3,810 |
| largest growth of the times array, ms | 2.8 | 6.1 |
| feeding the whole file, ms | 20 | 45 |

About 2.0 to 2.2 times, so linear and not clearly worse than twice. The worst resume is the file of one hash with the target past its end; it is 1.7 to 1.8 s at 2^20 already, above the reviewer's 0.5 s (other data). Memory,
computed and not measured: 24 MiB full, 32 MiB at the last growth.

### 2. Sweeps
`flows(..., repeated = true)` adds the class of the pinned seeds (`repeatedShape`, 12 seeds a group), and every flow group and both session groups assert `Found.caught > 0`. With the comparison disabled
(`w != null && !checked && size < 0`) 7 of the 8 sweep tests fail; the eighth, `lifecycleFuzz`, is not about the comparison. The class takes about 290 s (about 160 s before).

### 3. The two tests
- Control: a blind witness (the comparison and `takeWitness` both disabled, by a stand-in) plays another part on all six seeds. Blinding the comparison alone does not: `takeWitness` covers these six.
- Short index: fixed (frames, calls) per offset, measured on the present code: 0: (122,880, 223); warm - 1 and warm: (8,192, 39); 100,000: (94,208, 189). Red with `takeWitness` off under 1,000 samples.

### 4. `probe = witness`
It matters, so it stays. With `probe = null` only the new test fails ("extractor 0 is open and nothing refers to it"). Deleting the line fails many fixes 13 tests (double release).

### Mutants on the new code
Killed: astray never / always, a full index gives a place, the old `&& !ix.full` in `resume()`, `cap` not set on OOM, no witness taken when full, `>` for `>=`. Survivors: `&& size < cap` dropped from the growth
condition (same behaviour, but the arrays are copied on every sample past the cap), and `MAX_SAMPLES` set back to 2^18 (the constant is not pinned).

### Open
- A placed decoder that reaches the cap reads from 0 again in the middle of playback (files over about 15 h). Smallest alternative: give the decoder the witness at the cap; `PcmDecoder` would have to change its extractor
  after `advance`, which the JVM tests cannot reach.
- A first read that passes the cap without a seek leaves no witness, so every later seek by decoding goes from 0 or stays forward.
- Not verified: a device (times, memory, OOM on ART), `PcmDecoder` itself, and the items left for the device check.

## Review of 3a156bd (12-23): ship. Follow-up, small fixes only

Files: `SampleIndex.kt` and `SampleIndexFixes14Test.kt` (android/ only), one `fix:` commit with `Root cause:`.

1. `resume()` (`SampleIndex.kt:1381`): with a full index it opens the probe before `place()` answers `NOT_KNOWN` (open count 2 to 3 for nothing). Return `NOT_KNOWN` first when `ix.full`. Test with a witness present: open count unchanged.
2. Growth (`SampleIndex.kt:317-325`): `hashes` is replaced before `times` is allocated, so up to 4 MB stays held after a failed growth. Allocate both into locals, then assign both. Test: after either allocation fails, both arrays keep the old length.
3. One short memory shortage leaves the index full for the whole song (`cap = size` is never raised). Raise it back to the maximum when a read from 0 starts again (`atStart()`), so growth is tried once more per read from 0, never per sample. Check that `full` turning false again keeps every invariant of fixes 13 and 14 (a full index gives no place; a placed decoder never outlives that). If it does not hold cheaply, leave the behaviour, document it at the line, and say so.
4. Docs, decision 1a above: "ordinary MP3 cannot fill it" is false for 48 kHz: 200 MiB at 32 kbps has about 2,184,533 frames of 24 ms, over 2^21. Correct the sentence (20 ms packets reach the cap at 11.7 h).

Accepted, not to change:
- A placed decoder that crosses the cap in mid-playback goes silent while it reads from 0 (right position, once). An import is at most 200 MiB, so only files of about 14 h or more get there.
- Search time in hours-long files of identical frames (desktop JVM worst 0.7 s at 3 h, 2.3 s at 2^20). A time limit would fall back to decoding from 0, which takes longer. Phone time to be measured in the device check.

Results of the follow-up:

All four done. Tests: three new ones in `SampleIndexFixes14Test.kt`.

1. `Checkpoints.resume()` returns `NOT_KNOWN` when `ix.full`, after `takeWitness` (which still reads on past a full index).
2. `grow()` allocates both into locals, then assigns. A `grownHashes` hook (like `grownTimes`) lets the test fail either allocation.
3. Raised: `atStart()` puts `cap` back to the constructor's value. `atEnd()` called `atStart()`, so the common part is now `inOrder()`: reading on with the witness is not a read from 0 and does not try again. Why the invariants hold:
   - The only caller of `atStart()` is `Checkpoints.seekTo(0)`, after the decoder's extractor was moved to 0, so no decoder is on a place when `full` turns false. A placed one is astray at its first sample at the cap, as before.
   - A failed growth returns before the witness advances, so the witness stays on the sample after the index's last, and the next growth that works compares and advances in step.
   - The index content does not change while full, so anchors and copies stay as true as they were.
   - A real cap (`size == MAX_SAMPLES`) is not affected.
4. The sentence under 1a is corrected, and the `MAX_SAMPLES` comment names 48 kHz.

Red before (only the `grownHashes` parameter added): all three new tests (a probe was opened; `hashes` had grown; one try for two reads). With `atEnd()` calling `atStart()` again, the shortage test fails.

`./gradlew :app:testDebugUnitTest`: 283 tests, 0 failures. Not verified: a device (OOM on ART). The shortage is injected into `SampleIndex` only; `Checkpoints` does not pass the hooks on.
