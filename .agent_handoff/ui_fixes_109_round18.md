# UI fixes 1.0.9 — round 18 (review of 02849f5; verdict: not yet). Lines at 02849f5, lib/home_screen.dart.
Reviewer tests: .scratch/review-ui17/r17_attack_test.dart (A stop/start/control, B) — reuse them.

Structural change (three rounds in a row found a new caller releasing just after a take tap): put the tap guard inside
_releaseStaleHold itself, not at each caller. It must refuse (and leave the hold for the next non-tap moment) while _busy,
while _userStopPending or _sessionStopPending, and within a short settle window after any Start/Stop or Record tap
(cover the snackbar hide animation, ~300 ms, plus the poll delay; pick and justify a value). Callers stay as they are.

1. Lost-take snackbar close (1021-1025) released on hide caused by a Stop/Start tap (_onLapsed 463-466, re-offer 481-484):
   buttons -39 dp at 300 ms. Also release only for SnackBarClosedReason timeout/swipe/dismiss, not hide/remove.
2. 2 s timer armed before `await _engine.stop()` (1228-1236): a stop taking > 2 s lets the end event release under the
   finger. Drop the timer: keep _sessionStopPending until the next `record` event or the next session start.
3. Sweep: add a variant with the lost-take snackbar up (and a trial lapse) at each take tap; max move 0.
New tests (A stop, A start, B) fail at 02849f5.
