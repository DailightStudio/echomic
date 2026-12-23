# Waveform search fixes 14: past the index cap, and tests that can fail

The review of 7be2a43 (fixes 13) says ship: no undetected wrong part under the cap (14,000 user seeks, 4,740 fault seeks, 15 of 16 mutants killed). What is left, all to be fixed. Code: `SampleIndex.kt` (line numbers at 7be2a43).

## 1. Past the cap (older)
- `fed()` returns at `size >= cap` (264-268) before the witness compare, and `!ix.full` (1365) lets a place be taken with no witness. Reproduced at the default cap: file of 2^18 + 60,000 samples, a stretch that
  starts 200 or 1,000 samples before the cap (it may also run past the cap by 0, 300 or 3,000), an identical copy 8,000 to 40,000 samples later, claimed length about 3% long, a seek past the cap: 72 of 1,080 tries play another part, `astray` stays false.
- Every seek past the cap is placed at `cap-24` and decodes from there: a target of cap + 50,000 decodes about 21 min 47 s of audio first.

Decided:
- **a. Raise `MAX_SAMPLES` to 2^21.** Arrays grow with the file (12 bytes a sample), so only long files pay: 24 MiB steady and 32 MiB live at the last growth for a full index. At 26 ms a frame that is 15.2 h, and a 200 MB import at
  32 kbps is 14.6 h, so ordinary MP3 cannot fill it. The reviewer measured 2^20 (scan 0.55 to 0.7 ms, worst resume about 0.5 s, desktop JVM); measure 2^21 the same way. If growing the arrays runs out of memory, the index is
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
