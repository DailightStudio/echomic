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
