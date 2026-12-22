# Waveform fixes 1.0.9 — round 10 (review of 8e34832; verdict: not yet). Lines at 8e34832.

1. Silence is never evidence of place (SampleIndex.kt:223-232 locate(), 191-199 step-aside). Digital silence has the
   same bytes everywhere, so an alike probe run matches any silence that was read (a 0.21 s silent intro is
   enough) and the search returns AMBIGUOUS -> 45 probes -> NOT_KNOWN -> ~200 s drop (or seekTo(0) backward).
   Fix at the root: an alike run (samples with the same hash) is never located. From a probe landing in an alike
   run, advance the probe (bounded, e.g. to the window end) to the first sample that differs and locate the run
   that starts there; if the window holds only silence, move to the earlier window as in round 9. Also make sure
   alike runs are not accepted as checkpoints when verifying a resume.
   Tests (fail at 8e34832): round 9 case (783 s, claimed 14% short, index to 261 s, 52 s silence after,
   resume(264 s)) with 0 / 8 / 40 silent samples at the file start -> found, drop ~5 s; silence both inside the read
   part and right past its end; transport seek 60 -> 264 with a silent intro.
2. Item 5 tests: assert through PcmDecoder that no index exists unless keepCheckpoints() is called (e.g. expose a
   test-visible `hasCheckpoints` on the decoder's Checkpoints, set only by keep()), so creating it in init fails.
