# Waveform fixes round 2 (re-review of f3bd92c, 12-21)

1. [Med] lib/waveform.dart:107 peaksSpan clamps ratio to 1.0 -> when decoded length > container estimate (VBR, Android durationUs), bars stretched, playhead drifts (200s est / 240s decoded: 20s drift at 100s). Handle span > 1: draw only first trackMs/peaksMs of peaks or map progress by peaksMs; seek stays consistent with what's drawn. Test span > 1.
2. [Med-Low] AudioEnginePlugin.swift ~1940/1972, PeaksPlugin.kt ~128 / PeaksCompute.run: 20s budget is wall clock; app suspended/frozen/clock jump -> timeout remembered for process life -> no waveform until restart. Use monotonic clock excluding suspension (iOS: mach_absolute_time / ProcessInfo.systemUptime; Android: SystemClock.uptimeMillis or thread CPU time) and expire negatives (few minutes) or only remember foreground timeouts. Test.
3. [Low] lib/file_echo.dart ~380/410/468: file echo ignores Peaks.durationMs; tint/free range uses metadata estimate -> lit range wrong for VBR. Keep durationMs and apply same span logic as #1.
4. [Low] AudioEnginePlugin.swift:1979 any mid-file read error now counts as success and truncated peaks get disk-cached. Accept partial only if length unknown or at/after EOF; never cache when frames < fileFrames (beyond small tolerance).
5. [Low] Swift ~1624 vDSP_maxmgv NaN handling undocumented; sanitize non-finite samples or verify with scalar when suspicious. Keep Android parity.
6. [Low, crash] Swift ~1674 inf sample -> top=inf -> NaN -> UInt8(NaN) traps. Treat non-finite as 0 / guard top.isFinite and every UInt8 conversion. Add integration test with float WAV containing inf/NaN (both platforms; Kotlin parity test).
7. [Low] ios_native_test cold assert < 3000; record measured (89 ms on sim per f3bd92c CI) and assert < 2000.
8. [Low] file_echo _RangeBar tint width negative when maxWidth < 16; clamp >= 0.
