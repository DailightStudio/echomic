# Waveform fixes round 3 (re-review of 840050e, 12-21)

1. [Med] lib/file_echo.dart ~417-430, ~476-478, render(maxSeconds:) ~258: cap decision (fileEchoTooLong), _covered fraction, end label, upsell use metadata duration while native render cuts on decoded frames (FileEchoRender.kt:160, Swift capFrames ~1434). Once peaks durationMs known, use it as the single length for cap/fraction/label/upsell. In this sheet show the whole decoded file (span relative to max(dur, peaksMs)), not cropped. Tests for meta 58/decoded 66 and meta 62/decoded 58 (free user).
2. [Low-Med] Swift ~2018 `complete` requires frames+50ms >= file.length; VBR length overestimate -> never cached, re-decoded every launch. Clean EOF (got==0) is complete; incomplete only on thrown read error short of length.
3. [Low] Peaks.kt ~248 / Swift ~1813 negative TTL on sleep-excluding clock -> 2h lock still negative. TTL on elapsedRealtime (Android) / CLOCK_MONOTONIC_RAW or ContinuousClock-equivalent including sleep (iOS); keep sleep-excluding clock for budget only.
4. [Low] lib/waveform.dart ~66 forFile memory-caches partial results. Native reply includes `complete`; Dart skips memory when false (both platforms send it; Android always true).
5. [Low] lib/waveform.dart ~105 kMaxSpan=20 clamp -> wrong mapping beyond 20; out of bounds -> no waveform (slider fallback).
