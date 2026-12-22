# Waveform fixes 1.0.9 — round 8 (review of 85242e3/922e4fe/4c18f97; verdict: ship). Tidy SampleIndex.
Lines at 4c18f97.

1. Target 2-4 s past the index end restarts from 0 (SampleIndex.kt:84-85,100; PcmDecoder.kt:172-175;
   MrTransport.kt:420-422). First probe aims at target-2 s past the index end; j<0 read as "try earlier"; 8 tries
   -> LOST -> seekTo(0). Fix: aim = min(target - WINDOW_US/2, times[size - RUN]). LOST on a FORWARD seek must go
   forward from the current position, never from 0.
2. Ambiguous run (repeat/silence) restarts from 0 (SampleIndex.kt:116,125,100). Keep "ambiguous" distinct from
   "unread"; on ambiguous, step the probe by fractions of a second inside the window.
3. Target beyond the index: resume from the last indexed run when the index end is past `counted`
   (SampleIndex.kt:84; MrTransport.kt:418-426) — "nearest checkpoint <= target".
4. Byte-identical duplicate of an indexed run accepted (SampleIndex.kt:91-97,121-129): after a resume, a hash
   mismatch against the index for the following samples, or EOF well short of the known decoded length, marks a
   wrong landing -> redo from the nearest safe point (0 if none).
5. Index built by every decoder (PcmDecoder.kt:80,273): enable it only for the MR transport's decoder (not peaks,
   not file echo).
6. endsAtSeek vs an end counted by an in-flight block after the seek (MrTransport.kt:438; AudioEnginePlugin.swift:651;
   mr_player.h:530-534): guard the end count against a newer seek (seek generation), keep the audio thread
   realtime-safe (atomics only).
Tests: one JVM test per item that fails at 4c18f97 (use the reviewer's scenarios: 10-min file 0.5 s off, seeks
540/60/546; silence at 297.5 s seek 300; read to 543, seek 60, seek 550; A+A duplicate; peaks decoder has no index).
