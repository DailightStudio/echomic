# Waveform search fixes 13: never move without a witness

From the review of b960320 (fixes 12). Lines are at b960320. Evidence (harness, instrumentation patch, outputs):
E:\Temp\claude\30aac1167b6d9ca8\c5850498-b4cf-462d-ab31-8bc61621c077\rev12-evidence (`Rev12SweepTest.kt`, `instrumentation.patch`, `out\`).
All of it ran on the JVM with fakes; PcmDecoder itself and a device were never run.

Correction to fixes 12: its "last known way to hear the wrong part" is false, and "wrong place, undetected 334/368 -> 72/72" is mostly
events where the audio is identical. Events where differing samples go in undetected went 3 -> 17 (first half, short play), 3 -> 4 reading to
the target. All of them happen without a witness.

## Invariant (the fix)
While a file is indexed, before the decoder's extractor is moved by a plain seek, an extractor that has read in order from 0 to the index
end is kept as the witness. This holds for every target (0 included), known length or not, and after a takeover. The only
exceptions are: nothing indexed yet, and a second extractor that cannot be opened. Put the rule where the plain seek is done, so a
caller cannot forget it; `!endKnown && claimedMs > 0` at one call site is what let D1 through.

## Defects
- D1 [High, old] MrTransport.kt:441-448, SampleIndex.kt:377-378, 1337-1352. A target within 4 s of the start returns NOT_KNOWN, `doSeek` calls
  `seekTo(0)` on the in-order extractor, no witness stays. A later seek onto an unread identical copy appends unchecked.
  Case: 78.4 s MP3 shape, 26.1-33.9 s repeated at 52.2-60.1 s, container claiming 45-55 %, length stored; play 31.6 s, seek 0, play 1.3 s,
  seek to 29-31 s: 8-10 s of audio from 26.1 s later. Seeds 1768, 2915, 7407 (restart flow), 1645, 3105 (takeover then restart), 171.
- D2 [High, new in b960320] SampleIndex.kt:1321-1331, 312-333. The takeover uses the witness up; a return to the start then leaves none.
  Seed 502 through MrTransport: 16.1 s of audio from 30.4 s later. 3 wrong of 2977 shapes with the commit, 2 without.
  After a takeover the old extractor is already the probe, so holding again costs no open.
- D3 [Medium, tests] SampleIndexFixes12Test.kt:136-137, 198, 212. The fake's release() is idempotent and close() releases the rest, so a leak
  passes. Count release() calls, and assert after every operation that no open extractor is unreferenced and at most 3 are open.
- D4 [Low, new] seed 8372 at -Dseeds=30000: "no place" although a checkpoint at the limit was reachable; right audio, long wait
  (121.6 s decoded). Isolate the cause and fix it, or report the cause with the reason it stays.
- D5 [Low] SampleIndex.kt:1292. `holdWitness` reuses a probe without checking that it has a sample. Reachable once the invariant holds
  (3 unreadable errors in 600 fuzz seeds in the reviewer's experiment). Check it; open a new one if broken.
- Mutants that survived and gave a leak or wrong audio: `takeNoRelease`, `holdNoReadToEnd` (seed 302). Tests must kill both. For the other 16
  in the patch: kill, or say in one line each why it is equivalent.
- `takeWitness` trusts `w.timeUs()` as a start-based position (SampleIndex.kt:320-321); add a test for it.

The reviewer's one-line experiment (hold before the `seekTo(0)` at MrTransport.kt:446) made every case above right or detected, 0 wrong in three
1500-seed sweeps. The full suite was not run with it.

## Accept
- Each case above is a test: wrong before, right or detected after.
- Count events where differing samples are fed, or played, with no witness: 0 over seeds 1-30000 and 30001-60000 in the session sim
  (short play and reading to the target) and over the reviewer's MrTransport flows (early, known, late, restart, takeover then restart).
  Every remaining event is listed with its path, not only counted. Separate them from events with identical audio.
- No new waiting: report cursor calls per seek before and after, and how many extra extractor opens a known-length track now makes.
- At most 3 extractors, each released once (the reviewer's lifecycle fuzz, 400 seeds or more). Full :app:testDebugUnitTest green.
- Commit the sweeps as tests with a normal-size default, so the next round does not have to rebuild them.

## Results

**Status: committed by main after a rerun of the JVM tests (274, 0 failures). The cap path below is judged in the review of this commit; proposal is option (b), `MAX_SAMPLES` 2^18 to 2^20 (arrays grow with the file, so only long files pay, 12 MB at the new cap).**

1. Stop rule: one undetected wrong-part path remains that cannot be closed without new waiting or more memory (past the index cap).
2. While finishing, a PreToolUse hook began refusing code writes by main and sub agents ("B bot is alive; hand code changes to
   @Jay_Coder_bot"). Nothing was written to code after the refusal. The changes below were written before it.

### The path that stays: past the index cap (old, unchanged here)
`fed()` returns at `size >= cap` (2^18 samples: 1 h 54 of MP3 1152 at 44.1 kHz, 1 h 41 of AAC 1024) before the witness compare, so
nothing past the cap is compared. A scratch run with real `Checkpoints`, default cap, fake extractors: `[cap-2000, cap)` present a
second time later in the file, a seek to `cap-1000`: 1500 samples (all until the run stopped) of the wrong part, `astray` never set,
both with a witness (read to cap-10) and without (read to cap+100).
Needs: a file over the cap, a wrong container length, and a byte-identical stretch ending exactly at the cap. MrTransport's short-end
check would fire only when the file then ends early, after the wrong audio was heard.
Past the cap the invariant also has a third exception: a decoder that read past the cap is no longer at the index end, so a plain seek
leaves no witness unless one was already held.
Options: (a) accept and document; (b) raise `MAX_SAMPLES` (12 B a sample; 200 MB imports can hold millions of samples, 100 MB of heap
at the extreme); (c) no placed decoder past the cap (decode from 0, new waiting); (d) lockstep compare with the witness past the cap
(covers only the with-witness case).

### Every path that moves the decoder's extractor or drops a witness
| # | Path | What keeps the invariant |
|---|------|--------------------------|
| 1 | `doSeek` accurate (every target, 0 included, length known or not) -> `PcmDecoder.seekTo` -> `Checkpoints.seekTo` | `holdWitness` before the move |
| 2 | `doSeek` fromStart (pump redo on astray / short end) -> `seekTo(0)` | same |
| 3 | `doSeek` byDecoding, NOT_KNOWN behind or `at > want` -> `seekTo(0)` | same |
| 4 | `PcmDecoder.resumeAt` LOST -> `seekTo(0)` | same. When the decoder's stayed, only the probe moved: index put back `atEnd`, so the hold applies. Otherwise a witness exists (or index full) |
| 5 | `resume` takeover: witness becomes `main` | it is in order at the end; old `main` released or kept as probe; the next plain seek holds again (no open) |
| 6 | `resume` placement | stays: probe is moved, old `main` becomes witness. Otherwise only with a witness (or full index), else NOT_KNOWN and nothing moved |
| 7 | `feedInput` advance | in-order read; `fed()` advances the witness with each append |
| 8a | `fed()` checked mismatch drops the witness | index cut, `main` at the end: next seek holds |
| 8b | `fed()` compare fails | astray, redo; resume refused until read in order to the end |
| 8c | `witness.advance` throws | placed: astray. In order: `main` is still readToEnd |
| 8d | `takeWitness`, `timeUs` throws | placed: astray (new). In order: nothing to do. Released in the same resume |
| 8e | Witness replaced at a placement | by the decoder's own, which is in order at the end |
| 9 | Listed exception: no second extractor, or it has no sample | plain seek with no witness; resume then refused until read in order to the end (extra decoding, under faults only) |
| 10 | Nothing indexed | nothing to hold |
| 11 | `close()` | releases all |
| 12 | Peaks / FileEchoRender | keep no index |
| 13 | Past the cap | NOT closed, see above |

`keepWitness` is gone from `PcmSource`, `PcmDecoder` and `doSeek`.

### Before / after (JVM fakes, files under the cap)
"No witness" = differing samples fed with no witness. Calls = cursor calls per seek operation. Opens = extractors opened beyond the
first, per shape (reopens counted). After: 0 undetected, 0 no-witness, max 3 open, 0 lifecycle violations in every group.

| Group (shapes, seeds) | Undetected | No witness | Identical audio | Calls/seek (max) | Opens/shape |
|---|---|---|---|---|---|
| Session short (45029, 1-60000) | 0 -> 0 | 35 -> 0 | 1448 -> 1390 | 182.5 (1020) -> 165.8 (911) | 2.84 -> 3.37 |
| Session to target (45029) | 0 -> 0 | 22 -> 0 | 1041 -> 1002 | 179.6 (1020) -> 172.5 (911) | 2.59 -> 2.99 |
| Early flow (1489) | 0 -> 0 | 0 -> 0 | 6 -> 6 | 128.1 (1016) -> 126.2 (901) | 2.10 -> 2.44 |
| Late flow (1489) | 1 (seed 171) -> 0 | 1 -> 0 | 6 -> 5 | 148.5 (1016) -> 143.9 (899) | 1.76 -> 2.21 |
| Known flow (1489) | 1 (171) -> 0 | 1 -> 0 | 6 -> 5 | 148.5 (1016) -> 143.9 (899) | 1.76 -> 2.21 |
| Restart flow (7443) | 3 (1768, 2915, 7407) -> 0 | 6 -> 0 | 28 -> 14 | 140.7 (1019) -> 112.4 (903) | 1.17 -> 2.25 |
| Takeover then restart (3969) | 4 (502, 707, 1645, 3105) -> 0 | 7 -> 0 | 46 -> 36 | 167.8 (1018) -> 132.4 (905) | 1.25 -> 2.61 |

No new waiting on any seek in the sims. A known-length accurate track now opens 1 extra extractor (at its first plain seek after
something is indexed), none after; it was 0.

Tests: `:app:testDebugUnitTest` 274 tests, 0 failures, 0 errors, 0 skipped (246 + 20 in `SampleIndexFixes13Test` + 8 in
`SampleIndexSweepTest`, harness in `MrFlowHarness`). Lifecycle fuzz also seeds 1-3000 (2976 shapes): max 3 open, 0 violations.

### D4 (seed 8372): cause found, stays
The second resume is a cold search that runs out of cursor calls (32 probes, 862 of 1024, not found; 48 probes, 997, not found; found
with 128 probes and 4096 calls, using up to 3450). The first resume was a takeover, which reads nothing and leaves no anchors. A fix
means more waiting on every miss, or a new search at takeover. Audio is right; 121.6 s is decoded.

D5: `spare()` checks the probe has a sample, else releases it and opens another.

### Mutants
38 run against Fixes13 + Fixes12, 35 killed (`takeNoRelease` and `holdNoReadToEnd` among them). Survivors, equivalent:
- `takeNoUsed`: `usedT`/`usedP` are read only while `checked` is false, and everything that clears `checked` sets them.
- `holdAgain`: with `main` readToEnd and a witness, both stand on the same sample having read in order; swapping changes nothing.
- `takeNoFedFromStart`: `fedFromStart` is read only while there is no index; a takeover implies one.

The reviewer's `tr*` mutants have no call site left. The `holdNoLost` line was dead and is removed.

### Not verified
`PcmDecoder` itself (JVM cannot build it), no device run, real `MediaExtractor` open cost. PcmDecoder mutants cannot be tested.
