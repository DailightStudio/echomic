# UI fixes 1.0.9, round 21

Re-review of 74bf59e (round 20) said do not ship. Attack tests: `.scratch/review-ui20/r20_attack_test.dart` (B1, B2). Both must fail at 74bf59e and pass after the fix. Copy them into `test/ui_fixes_109_round21_test.dart` (fix the teardown "Timer still pending" in B2 by draining timers).

Invariant (unchanged): Start/Stop and Record never move on a tap of themselves (0 dp inside the tap window and at, or as a result of, the tap's own take end). Captions are never held with nothing on screen explaining it past the next non-tap moment.

## B1 (High). `_noticeWait` close settles a debt at a tap-owned moment
`lib/home_screen.dart:1129-1133` (`next.closed.then`), with `:1099` (`_recordingLost` hides the current snackbar) and `:343`.
A byTap take end (Record stop, late end ~2.5 s, blip) loses the take; `_recordingLost` hides the `_noticeWait` notice; its `closed` fires 250 ms later and settles the debt; buttons move 39 dp.
Fix at the root: a close caused by a tap-owned event (a byTap take end, or anything inside a tap window) must not settle. Either mark the hide as tap-owned in `_recordingLost`, or treat a byTap take end as a tap (open a settle window from it, like `_markTap`). Pick one rule and apply it to every settle path (`_noticeWait` close, lost-bar close, window end, take end, pointer-up), not only this one.

## B2 (Medium). The debt waits on a notice that never times out
`:1127-1133`, `:1056`, with `:487-496` and `:504-513`. The lapse and re-offer snackbars have an action, so `SnackBar.persist` defaults to true (flutter `snack_bar.dart:303`) and they never time out. While `_noticeWait` is set, `_releaseStaleHold` refuses everything (resume, back from list, premium change, window end). Captions stay held for minutes.
Fix: only wait on a replacing notice that will time out by itself. For a persistent one, settle at the first non-tap moment after the tap window (window end, or the next resume/route/premium event), not when the user swipes. Round 20's coder found that settling exactly at window end broke round-18 tests that watch 600-1000 ms; if that recurs, decide whether those tests encode the invariant or an incidental timing, document the choice in the test, and keep every sweep at max move 0.

## Acceptance
- B1, B2 fail at 74bf59e, pass after. A1-A5 (round 20) still pass.
- All sweeps rounds 16-20 max move 0.
- Full `flutter test` green twice; `flutter analyze` clean.
- Commit `fix(ui): round 20 review, <summary>` with `Root cause:` line.
