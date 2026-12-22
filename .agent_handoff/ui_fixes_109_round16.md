# UI fixes 1.0.9 — round 16 (review of bd6dc1f; verdict: not yet). Lines at bd6dc1f, lib/home_screen.dart.
Reviewer tests: .scratch/review-ui15/ (r15_attack_test.dart tests A, C, D; sweep_test.dart) — reuse them.

Rule to hold: Start/Stop and Record never move on a tap of themselves; and the captions are never held back while
nothing on screen explains it, past the next moment that is not a take-button tap.

1. Share / list-open release while the card stays (1762-1765, 910, 2275, 2803, 301): after Share (or list and back) the
   card and row stay, the hold is gone, and the next Record removes the card and moves the buttons -39/-12/-31/-12 dp.
   Release only when the card actually leaves by a path other than the take buttons (close; list-open only if it clears
   the card). Share and list-open with the card still on screen keep the hold.
2. Hold leaked with no card (281-288, 299-303): cut take -> Record -> blip error take (no card) -> captions hidden for good.
   When there is no card and no row but held is true, release at the next non-tap moment: a take that ends without a tap
   (error/route loss), return from the list, app resume. If the blip ends on a user Stop tap, keep the hold until such a
   moment. Test: captions back to the no-take layout after that moment, and no move on the Stop tap itself.
3. Document in the _CutRow doc (2253-2259) that a plain card replacing a cut card carries the hold until it is closed.
4. Widen the given <= 2*row sweep to widths 320-430 and assert strict < (the comment relies on it).
Add the reviewer's A, C, D sequences as tests; they must fail at bd6dc1f.
