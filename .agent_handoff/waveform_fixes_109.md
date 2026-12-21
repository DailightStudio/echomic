# Waveform fixes (negative review of f18fd39..3deffef + iOS sim timing, 12-21)

1. [Med] lib/mr.dart ~455 _load cancels+clears old peaks before await load; on `recording` refusal old song stays loaded without peaks. Clear only after ok, or refetch old on refusal. Test.
2. [Med] lib/waveform.dart ~59 PeaksClient memory keyed by uri; file echo never forgets -> iOS Inbox copy path reuse / edited SAF doc shows stale waveform. Do not memory-cache uri results (or forget in FileEchoSheet dispose). Test.
3. [Low] lib/file_echo.dart _RangeBar: tint FractionallySizedBox spans full width but painter is inside Padding(8) -> tint and lit bars disagree up to 8-9dp. Same geometry for both. Test.
4. [Low] Peaks.kt ~171 / AudioEnginePlugin.swift ~1740 PeaksCache.write stamps size/mtime after decode; drop+delete not atomic with write -> orphan .pk. Take stamp before decode, re-check at write; drop+delete under same lock. JVM test.
5. [Med] mr_card uses _c.durationMs (container estimate) for waveform mapping; Peaks.durationMs (decoded) unused -> VBR mp3 drift. Map waveform x by peaks duration vs player duration (scale bars), keep seek in player time.
6. [Low] timeout results never cached; single thread -> repeated 20s decodes. Cache a negative/timeout marker (by size+mtime) so it is not retried each load; let uri jobs not block MR jobs (or cap uri jobs).
7. [Low] AudioEnginePlugin.swift ~1912 read error with known length discards frames read; break when frames>0.
8. [Perf] iOS sim CI: 240 s 44.1k stereo WAV cold = 11491 ms (warm 25 ms, m4a 156 ms) in Debug sim. Check the per-sample loop in Swift PeaksCompute/PeakAccumulator (use vDSP / pointer loops, large read buffer); also Android same path. Add a timing print in the integration test and aim < 2 s on sim.
