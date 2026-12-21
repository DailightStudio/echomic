# Waveform / length fixes 1.0.9 — round 5 (review of 044a667)

## Decision: one source of truth for "how long is this audio"
The seek-and-bisect end search (MrTransport.audioEndMs, AudioChunk.endFrame) measures the demuxer's seek
mapping, not decoded audio. AOSP's MP3 extractor maps time linearly onto bytes from the claimed duration,
so on Android the spec's own Xing fixture (52 s claimed / 26.1 s real) still gives 52091 ms (finding 1).
Replace it on BOTH platforms with: the length is the number of frames actually decoded.
- Load replies with the container length as a provisional duration (no probe; load returns right after
  open again, per the class doc at MrTransport.kt:38).
- The authoritative length is the decoded frame count, from whichever finishes first:
  (a) the peaks pass (it already decodes the whole file sequentially and counts frames; its reply carries
      `complete`) — Dart passes it to the transport/card, or
  (b) the transport reaching natural EOS — it reports the real end and the card/seek clamp update.
- Seek clamp, playhead end, the card duration and the import sidecar (MrImportPlugin.kt:553-576 and the iOS
  import probe) all use this one value, never their own. Delete the bisection code and its tests;
  keep tests for the behaviour (provisional -> corrected).
Applies to understated containers too (finding 2): nothing stops at the container length any more —
remove the iOS peaks break at AudioEnginePlugin.swift:2129 and the MR clamps to `fileEnd` (:583, :590,
:1772); Android MrTransport durationMs/beginSeek clamp (MrTransportTest.kt:139-143 pins the old behaviour — change it).
FileEchoLength (lib/file_echo.dart) must then agree with the render for 58/66 s (cap notice shown).

## 4. Probe read error refuses the file — goes away with the probe. Revert the FakeSource change in
MrTransportTest.kt:69-75 (stall/error only after seekTo(0)) so the stalled/error decoder tests cover load again.

## 5. Render progress overshoots then freezes (FileEchoRender.kt:202-204, Swift :1510-1512)
claimed 10 s / real 600 s / cap 600: 0.96 at 9.7 s then nothing until 588 s. Fix: progress keeps moving —
when decoded passes the claim, rescale against min(cap, a growing estimate) so it stays monotone, keeps
advancing, never reaches 1.0 before the end, and ends at 1.0.

## 6. needSeconds uses the metadata length (FileEchoRender.kt:162, Swift :1452)
Ask hasSpace for the cap (max output), not the claim.

## Tests
JVM tests with a fake that models the linear time->byte seek mapping (so finding 1 is reproduced: red before).
integration_test/ios_native_test.dart: xing fixture length 26122 ±100 after peaks/EOS; 58/66 fixture
peaks report 66 s; 62/58 unchanged. Android has no device test here — do not use emulators.
