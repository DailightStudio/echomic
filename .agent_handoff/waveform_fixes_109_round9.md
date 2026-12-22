# Waveform fixes 1.0.9 — round 9 (review of f0df122; verdict: not yet). Lines at f0df122.
Item 6 (endTag_) was confirmed correct; leave mr_player.h alone.

1. Unread silence read as AMBIGUOUS (SampleIndex.kt:202-211 with 180-188): locate() returns AMBIGUOUS when the run
   has alike samples before looking in the index. Fix: always scan the index; no match -> UNREAD, a match that is
   not unique -> AMBIGUOUS. Test: 783 s file claimed 14% short, index ends 261 s, 52 s silence after; seek 60 then
   264 -> drop must be ~5 s, not 201 s. Add the reviewer's fuzz shape (silence right past the index end).
2. Silence covering the window restarts from 0 (SampleIndex.kt:131-133,183-184): when the steps run out, try a
   window ending before the silence (earlier checkpoints) and accept a longer drop rather than seekTo(0).
   Test: silence 296-299.5 s, read to 540, seek 300 -> no seekTo(0), drop bounded (state the bound).
3. LOST on a forward seek (PcmDecoder.kt:225-228, SampleIndex.kt:146): if a cheap retry of the search fits, do it;
   otherwise document in the code that only an extractor disagreeing with the probe reaches 0. No test needed if
   documented.
4. MrTransportTest.kt:413-455 copy tests: make the fake player advance position with played frames (no 2^25 ring
   enlargement), so "seek made again" is tested against real playback timing; fix the commit-message claim by
   stating in the test what is checked (A+A is found only at EOF).
5. Item 5 tests: test the real PcmDecoder (no index / no second extractor unless keepCheckpoints() was called),
   not a fake call counter. Must fail if PcmDecoder created the index unconditionally.
Each new test fails at f0df122 (for 4/5: fails when the round-8 fix is reverted).
