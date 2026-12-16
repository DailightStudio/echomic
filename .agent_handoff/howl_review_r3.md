# Howl guard step 2 — review round 3 of bd2bd73 (deferred to next version)

Decision: steps 2-5 of plan_howl.md are deferred. 1.0.6 ships step 1 (metrics) only.
Work is kept on branch `howl-guard-wip`. Fix these before resuming.

1. [High] feedback_suppressor.h:565, :574-575 — howl that saturates while the voice is still audible
   is never confirmed. Share >= 0.8 is reached only after the 0.8 s growth window has passed.
   Karaoke 1000 Hz L+2 boost off: d61f041 contained it (event 2.616 s), bd2bd73 0 events, tail -6.1 dBFS.
   Sweep of 1210 bypass-howling configs: 165 contained by d61f041 still howl on bd2bd73 (127 with shifter on).
   Direction: latch "grew" per band while the tone persists.
2. [High] feedback_suppressor.h:520, :531-533 — the settle guard counts windows since the last all-zero
   window, not since the band's onset. With any non-zero floor (noise_gate never outputs exact zeros)
   the 1392 pure-tone matrix gives 412/1392 false events (-90..-60 dBFS floor). Power path is the cause.
   Direction: measure settle and `start` from the band's own onset.
3. [High] :531-533, :540-542 — natural growth fires with digital silence too: crescendo 12-20 dB/s,
   soft-attack repeated notes, "oo" 330->660 Hz jump, whistle melody, slow drift (cave), click/burst
   on a steady tone. Each produced an event and a -9 dB duck.
4. [Medium] tools/dsp_sim/howl_sim.cpp:173-184, :252-257, :193-196, :352-354, :305-306 — sim controls
   miss both cases: tones start at t=0 from zeros; detects() uses boost-off only with rooms >= 2 kHz;
   the 2500 Hz detect fires only after singing stops.
5. [Low] :311-313, :565 — one NaN/Inf sample leaves binShare_ non-finite until prepare(); share gate
   then always passes.

Reviewer scratch (fp.cpp, fn.cpp, howl_noise.cpp, ...) was in E:\Temp\howl_review.
