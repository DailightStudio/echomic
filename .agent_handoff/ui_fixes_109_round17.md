# UI fixes 1.0.9 — round 17 (review of 2c16874; verdict: not yet). Lines at 2c16874, lib/home_screen.dart.
Reviewer tests: .scratch/review-ui16/r16_attack_test.dart (groups X and Y) — reuse them.

1. byTap misses the session Stop tap (264 `_userStopPending || _busy`; _toggle ~1186-1331): native sends the take-end
   `record` event from the 50 ms poll after `stop` has replied, and `_busy` is already false by then. A blip take with no
   card ended by the session Stop tap releases the hold ~50 ms after the tap: buttons move -39/-12/-31 dp.
   Set a session-stop-pending flag in the Stop branch of _toggle when a take is recording; clear it on the next `record`
   event (or a timeout if native sends none); use it instead of _busy. Fix the comment. Tests must tap the real
   Start/Stop button and send the end event after the reply (variants afterReply, duringStop); they fail at 2c16874.
2. Session ending without a tap (state running:false not by the user: unplug, interruption, notification stop) does not
   release a stale hold: call _releaseStaleHold there (and when the lost-take snackbar closes). Adjust the round-16 test
   that asserts the hold survives such a stop. Fix the commit-message claim in the code comment ("route loss").
3. Resume while a Start is in progress (permission dialog dismissed, _busy true): don't release on that resume; defer to
   the next non-tap moment. Add a test.
