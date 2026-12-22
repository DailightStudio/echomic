# UI fixes 1.0.9 — round 19 (review of 1ea9e69; verdict: not yet). Lines at 1ea9e69, lib/home_screen.dart.
Reviewer tests: .scratch/review-ui18/r18_attack_test.dart (L1, L2, L3) — reuse them.

Design: a refused release must not be lost. Add a "release owed" flag set whenever _releaseStaleHold refuses (or any
non-tap moment arrives while guarded). Settle it when the guard clears: at the end of the settle window (timer), when
_busy / stop-pending clear, and at the next qualifying event — but only if no pointer is down on the deck. Clear the owed
flag when the hold is released or a card arrives.

1. L1 (1053-1057): drop the SnackBarClosedReason filter; a hide by the trial lapse / MR message / reset button must
   release (the central guard already refuses tap-caused hides).
2. L2 (993-1001, 976-983): lost-bar timeout or unplug inside the settle window is settled when the window ends.
3. L3 (1265, 306, 1302): _sessionStopPending without an end event: clear it a bounded time after the stop reply
   (pick a value, justify vs the 50 ms poll) and settle the owed release then. Fix the stale comment at
   test/ui_fixes_109_round17_test.dart:385.
4. The round-17 sweep flake (line 593, Stop2 tap hit an overlay route under load): find the leftover route and make the
   test wait for it deterministically.
L1, L2, L3 fail at 1ea9e69. All earlier sweeps keep max move 0 on take taps.
