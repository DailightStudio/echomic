# Caption hold: root cause and redesign plan

Analysis at HEAD b31b55a. All `file:line` anchors are `lib/home_screen.dart` at b31b55a unless another file is
named; each was re-read while writing this. Nothing in the repo was changed by the analysis.

## Outcome

Remove the hold instead of repairing it. The buttons move because the caption variant the deck draws depends on
take state (`reserve: rowShown || row.held`, line 3050). Every flag added in rounds 15-21 exists to choose a moment
for that move, and no moment satisfies both invariants. If the caption variant is chosen from the window and text
scale only, the buttons cannot move on any take, tap or notice event, and there is nothing to hold or release.
The cut notice is then drawn above the page where it fits with the captions as they are, and inside the
captions' own box where it does not (recommendation "A2" below). The lost-take notice that never shows (round 21
F1) is a separate snackbar-queue defect and gets a one-line fix.

Two things need the owner's decision before the coder starts (section 4).

## 1. Current state

- The cut notice row is taken from the top of the page (`_RenderCutNoticeSlot.performLayout` 2648-2664). The page
  is anchored at its bottom, so the row needs room: where the deck with its captions does not fit under the row,
  the deck picks a shorter caption variant (`_RenderCaptionFit.performLayout` 3152-3173, the `_maxHeight -
  _reserve` test at 3163-3164). Shorter captions move Start/Stop and Record down by `_CutRow.given` (3170-3171).
- To stop that move happening under a finger, the reserve is latched: `_CutRow.set value` sets `_held` when the
  row is first shown (2510-2514) and the reserve stays while `row.held` (3050), until `release()` (2508).
- `release()` is called from the card's close button (1986-1990) and from `_releaseStaleHold` (1065-1082), which
  is called from five "non-tap moments": a take end not by tap (343), a session end not by us (413), resume
  (446), back from the list (996-998), the lost-take snackbar closing (1170).
- `_releaseStaleHold` refuses while any of six tap proxies is set (1071-1076) and records a debt
  (`_releaseOwed`, 1077). The debt is settled by `_settleOwedRelease` (1041-1044) from four places: the tap
  settle timer (1016), the stop-end bound timer (1034), the last pointer leaving the deck (1054), a non-tap
  record event (348), and by a fifth path through `_noticeWait` / `_noticeWaitTimer` (1147-1169).

## 2. Problems and risks: why it keeps leaking

**RC1. The hold has no owner.** `_held` is one bit set by layout (2512). What explains it on screen is inferred
from other state: a card (`_saved != null`, 1066), the lost-take bar (`_lostBar`, 1130), a bar that replaced it
(`_noticeWait`, 1153), or nothing. Each round found a transition where the inferred owner and the screen
disagree.

**RC2. "Was it a tap" is inferred from six proxies on three clocks.** `_busy`, `_userStopPending`,
`_sessionStopPending`, `_tapSettling`, `_deckPointers`, `_noticeWait` (1071-1076); 600 ms (`_kTapSettle`, 1006),
4 s (`_kStopEndBound`, 1026), and "until the event comes". A caller arriving between two clocks is a new path.

**RC3. The lost-take explainer lives in a queue the screen does not own.** `hideCurrentSnackBar` acts only on
the queue head and returns early if the head is already being dismissed
(`C:/dev/flutter/packages/flutter/lib/src/material/scaffold.dart:441-459`). A snackbar with an action is
persistent by default (`snack_bar.dart:303`, `persist = persist ?? action != null`) and its timer returns
without hiding (`scaffold.dart:619-625`), so the `duration` at 494 and 521 is dead. Three snackbars bypass
`_showNotice` (962-963, 1268-1273, 1434-1440). Result: F1 (lost-take notice queued behind the lapse notice,
never shown, yet it owns the hold) and F2 (hold waits 6-8 s for a notice that explains something else).

**RC4. I1 and I2 contradict at the edge of the tap window.** A refused release becomes a debt, and debts are
settled by timers that taps start. Round 19 L2 requires the debt be settled when the window ends
(`test/ui_fixes_109_round19_test.dart:365-391`). Round 21 X3 fails a move about 700 ms after a Start tap
(`.scratch/review-ui21/r21_attack_test.dart:460-486`). Both are the same event seen from the two invariants. No
window length and no state machine passes both; this is why each fix opened the next finding.

**RC5. Only release is guarded; acquisition is not (measured).** `_check()` (2597-2628) sets `_row.value = cut`
(2625) with no tap guard, and the reserve follows at once (3050). Probe run at b31b55a, 360x350 at 1.0x, session
running, no earlier hold: Record tap starts a take, Record tap stops it, the tap's own take end arrives as
`{reason: 'error', path, durationMs: 83000}` (a failed take that kept its file, so a card with a reason, 313-316).
Result: `captions before=both at 1.0x after=none card=1 moved at ~50 ms, dy=39.0`. I1 is violated today on a path
no round examined. Guarding acquisition the same way would need a second debt (an owed row), doubling RC4.

**Underlying cause.** Button position is a function of take state. Rounds 14-21 kept that and tried to schedule
the move. Removing the dependency removes RC1, RC2, RC4 and RC5 together.

## 3. Proposals

Band windows are the heights where the row fits only by shortening the captions (`given > 0`). Measured at
b31b55a, 360 dp wide: at 1.0x 335-370 (36 heights); at 1.3x 344-382 and 384-413 (69 heights). The app is
portrait-locked on phones, so these heights occur in split-screen and at large display sizes.

| Option | Buttons move? | Reason shown in band windows | Cost |
|---|---|---|---|
| **A2 (recommended).** Never reserve. Row above the page where it fits with the captions as drawn; otherwise the notice is drawn in the captions' box, at that box's size. | Never on a take, tap or notice event | Yes, in the deck | While a cut card's reason line is off screen, the button captions are replaced by the notice in band windows. Today they are already hidden in most of the band (335-358 at 1.0x, 344-370 at 1.3x); they would newly be hidden at 359-370 (1.0x) and 371-382, 384-413 (1.3x), where today they are only shortened. |
| A. Never reserve; no notice in band windows. | Never | No | Re-opens round 12 item 4 ("reason visible somewhere in every cut case" under 480 dp). Roughly a third of the pinned "450 cut takes" cases would go from `row` to `limit` (estimate, not run). |
| B. Always reserve the row's height. | Never | Yes | Rejected in round 13: captions lost in 42 windows 336-414 dp tall with no cut take at all. |
| C. Reserve the captions' space but blank it, keep the row above the page. | Never | Yes | The row needs the buttons' room, not the captions': Stop's top is cut, which rounds 7, 8 and 13 forbid. |
| D. Keep the layout; one explicit explainer owner and one settle point. | Still moves | Yes | Fixes F1 and F2. Cannot make I1 hold by construction: the RC4 edge and the RC5 acquisition remain, and the owner must then rule between L2 and X3. |

A2 is the layout change the task asked about, turned around: instead of reserving space for the row, the notice
uses the space the captions already have. It is also the round 12 reviewer's own first suggestion ("the deck
caption slot (_CaptionFit) or a one-line strip in the pinned area").

Why A2 holds the invariants by construction:

- I1: the caption variant is chosen by `_maxHeight` only, which is built from the window, the inset and the text
  scale (3049, 1591-1592). No take, tap, snackbar or timer is an input, on arrival or on departure.
- I2: captions are hidden only by the notice drawn over them, in the same build, from the same value. There is
  no latch that can outlive its explanation.
- The row no longer moves the card's line, so the `given` correction (2605) and the held hysteresis (2608-2621)
  have nothing to correct: placing the notice changes no size that the placement reads.

Expected placement at 360 dp wide under A2, derived from the measured band (to be confirmed by the step 1 sweep;
a mismatch is reported, not adjusted away):

- 1.0x: 300-331 no notice (as today); 332-334 row; 335-370 deck; 371 and up row, until the card's line is whole.
- 1.3x: 300-340 no notice; 341-382 deck; 383 row; 384-413 deck; 414 and up row. Heights 341-343 gain a notice
  they do not have today (prediction from the code: `names` captions are drawn there and `room` is false).
- Caption box heights measured: 27 dp (`names`), 39 dp (`both` at 1.0x), 70 dp (`both` at 1.3x). The row is 24 dp
  at 1.0x and 30 dp from 1.3x, so only the 27 dp box at 1.3x (341-352) needs the notice scaled down, to 0.9.
  This sizing is arithmetic from measured heights, not yet run.

**Snackbar queue (F1's user-facing half; independent of the layout).** Recommended: `persist: false` on the
lapse notice (492-499) and the re-offer notice (519-526). Their written `duration` (6 s, 8 s) then applies, the
queue drains, and a lost-take notice queued behind them shows within that time. Alternative: `clearSnackBars()`
before the lost-take notice, which shows it at once but silently drops a queued lapse notice
(`scaffold.dart:463-472`). With A2 neither choice can affect the buttons.

## 4. Decisions for the owner

1. **Accept A2's presentation**: in band windows the Start/Stop, Record and tune captions give their place to the
   cut notice while a cut card's reason line is off screen, including the heights listed in the table where
   captions are only shortened today. Accepting it also means the tests that pin the hold, the stale release
   timing, `given`, the hysteresis and the row/limit counts are rewritten or deleted (step 3), and I1 is restated
   as "the buttons move only when the window, the inset or the text scale changes". If not accepted, choose A (no
   notice in the band) or D (keep the layout and rule L2 versus X3).
2. **Lapse and re-offer notices time out** (`persist: false`), or the lost-take notice clears the queue.

## 4b. Decisions taken (owner, 12-23) and delivery

A2 and `persist: false` on the lapse and re-offer notices are both accepted. `lib/` and `test/` have not changed since b31b55a,
so every line number here still holds for the first delivery; later ones go by name.

Three deliveries, one commit each, pushed to main, each with the full `flutter test` green and `flutter analyze` clean:

- **Delivery A** = steps 1, 2 and 3. Run step 1's tests at HEAD first and report how they fail; do not push them red alone.
- **Delivery B** = step 4.
- **Delivery C** = step 5.

Also in delivery A, for the risk at the end of section 6: a tap that started on Start/Stop or Record, or that lands in the deck notice
in the same place within the moment it appears under the finger, must not open what the notice opens. Test: double tap at the lower
edge of Record while the first tap's take end brings the notice. If the layout already makes this impossible, show it with the
test and add no code.

## 5. Implementation steps (assuming A2 and `persist: false`)

Flutter is not on Git Bash's PATH here: run `/c/dev/flutter/bin/flutter test <file>` from the project root.
Steps 2 and 3 land together: the suite is red between them by design. Nothing is committed without the
orchestrator's say.

### Step 1. Failing tests first

New file `test/ui_caption_hold_test.dart`. Copy the harness from `test/ui_fixes_109_round21_test.dart` lines
1-320 (`window` 183, `settle` 194, `emit` 199, `saveTake` 217, `pumpHome` 237, `start` 248, `caught` 254,
`startStop` 268, `card` 270, `shown` 274, `captions` 279, `recordIcon` 288, `reference` 296, `buttons` 309,
`blipEnd` 312). Do not copy `holdAndRecording` (322): it builds a hold that will not exist.

- **T1, the tap's own take end brings a cut card (Record).** Fails today: moved at about 50 ms, dy 39.0.

  ```dart
  testWidgets('own take end brings a cut card: nothing moves', (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await start(tester);
    await tester.tap(recordIcon()); // start a take
    await settle(tester);
    await emit(tester, {'type': 'record', 'recording': true});
    await tester.pump(const Duration(seconds: 2));
    final at = buttons(tester);
    await tester.tap(recordIcon()); // stop it: the tap
    await tester.pump();
    await emit(tester, {
      'type': 'record', 'recording': false, 'reason': 'error',
      'path': '/tmp/b.wav', 'durationMs': 83000
    });
    for (var i = 1; i <= 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      expect(buttons(tester), at, reason: 'moved ${i * 50} ms after the end');
    }
    expect(find.byKey(card), findsOneWidget);
    await tester.pump(const Duration(seconds: 12));
    expect(caught(tester), isEmpty);
  });
  ```

- **T1b, the same through the session's Stop**: tap `startStop()` while the take records, `settle`, pump 50 ms,
  emit the same end event, sample every 50 ms for 600 ms. Expected to fail today for the same reason (not run).
- **T2, placement sweep.** For scale in [1.0, 1.3], width 360, each height 300-430: with no take, record
  `at0 = buttons(tester)` and `caps0 = captions(tester)`; `saveTake(reason: kMrFreeCapReason)`; `shown`; expect
  `buttons(tester) == at0`; expect the notice (`Key('savedCutNotice')`) per the table in section 3; where it is
  in the deck expect `captions(tester) == 'none'` and the notice's rect inside the `controlDeck` rect and below
  the Start/Stop disc; elsewhere expect `captions(tester) == caps0`; close the card; expect `at0` and `caps0`
  again; `caught(tester)` empty at the end. Fails today at every band height (the buttons move by `given`).
- **T3, T4.** Copy X2 and X3 from `.scratch/review-ui21/r21_attack_test.dart` 434-459 and 460-486 (that folder
  is git-ignored), replacing their `holdAndRecording` setup with its body. The round 21 review reports both
  failing at b31b55a; not re-run in this analysis.
- **T5, one sequence sweep** at 360x350 (1.0x) and 320x400 (1.3x): cut take, Record, Record, Start/Stop, Start,
  Record, Start/Stop, with each take end drawn in turn from `user`, `error` with a kept file (83000 ms) and a
  blip (300 ms), each arriving 50 ms after the tap; sample the buttons every 50 ms for 5 s after every tap; max
  move 0. The existing sweeps have no failed take that kept its file ending on a tap.

Before: T1, T2 fail (T1 measured; T2 follows from the measured `given`). After step 2: all pass.

### Step 2. Layout: no reserve, notice placed by fit

1. `_CutRow` (2493-2515). Current:

   ```dart
   class _CutRow extends ValueNotifier<bool> {
     _CutRow() : super(false);
     double given = 0;
     bool _held = false;
     bool get held => _held;
     void release() => _held = false;
     @override
     set value(bool newValue) {
       if (newValue) _held = true;
       super.value = newValue;
     }
   }
   ```

   Becomes a place, plus what the deck publishes in layout:

   ```dart
   enum _CutPlace { none, row, deck }

   class _CutRow extends ValueNotifier<_CutPlace> {
     _CutRow() : super(_CutPlace.none);
     /// The captions as drawn leave the row its height with Stop whole.
     bool rowFits = false;
     /// The height of the captions as drawn.
     double captionBox = 0;
   }
   ```

2. `_RenderCaptionFit` (3120-3188). Rename `reserve` to `rowHeight` in `_CaptionFit` (3078-3103) and the render
   object (3124, 3128-3133); it no longer takes part in the choice. Add a `covered` flag (setter calls
   `markNeedsPaint` and `markNeedsSemanticsUpdate`). `performLayout` 3152-3173 becomes: lay out children in
   order, stop at the first whose height is `<= _maxHeight + precisionErrorTolerance` (else the last), then
   `_row.captionBox = shown height`, `_row.rowFits = shown height <= _maxHeight - _rowHeight +
   precisionErrorTolerance`. When `covered`: `paint` (3180-3182), `hitTestChildren` (3176-3177),
   `visitChildrenForSemantics` (3185-3187) and `_CaptionFitElement.debugVisitOnstageChildren` (3110-3115) skip
   the shown child. Size is unchanged by `covered`.

3. `_RenderCutNoticeSlot` (2533-2695). `shown` (2565) becomes `bool get shown => _row.value == _CutPlace.row`.
   `_check()` 2597-2628 becomes:

   ```dart
   void _check() {
     final line = _lineIn(lastChild!);
     var place = _CutPlace.none;
     if (line != null) {
       final top = line.localToGlobal(Offset.zero, ancestor: this).dy;
       final cut = top < -precisionErrorTolerance ||
           top + line.size.height > size.height + precisionErrorTolerance;
       if (cut) {
         place = _room && _row.rowFits
             ? _CutPlace.row
             : _row.captionBox > 0 ? _CutPlace.deck : _CutPlace.none;
       }
     }
     if (place != _row.value) {
       _row.value = place;
       markNeedsLayout();
     }
   }
   ```

   `room` (1944-1945, 2444-2446, 2557-2562) stays as it is.

4. `_ControlDeck`: new field `final Widget? cutNotice;`, passed at 2031 as
   `cutNotice: why == null ? null : _CutNotice(why: why, premium: _saved!.premiumLink, onTap: _onCutNotice)`
   (`why` is in scope from 1936). The builder at 3046-3062, current:

   ```dart
   ValueListenableBuilder<bool>(
     valueListenable: row,
     builder: (context, rowShown, _) => _CaptionFit(
       maxHeight: viewport - _slot - inset.bottom,
       reserve: rowShown || row.held
           ? _CutNotice.rowHeight(context)
           : 0,
       row: row,
       children: [ /* four variants */ ],
     ),
   ),
   ```

   becomes a `ValueListenableBuilder<_CutPlace>` returning a `Stack(fit: StackFit.passthrough)` of the
   `_CaptionFit` (same `maxHeight`, `rowHeight: _CutNotice.rowHeight(context)`, `covered: notice != null`, same
   four children) and, when `notice != null`, a `Positioned.fill` holding the notice at the deck's width inside a
   `FittedBox(fit: BoxFit.scaleDown)`, where `notice = place == _CutPlace.deck ? cutNotice : null`. Using
   `cutNotice` (null as soon as `_saved?.why` is null) means the captions are back in the same build that drops
   the card, not a frame later.

5. Compile fixes for the removed `held` and `release()`: delete 443-446 (resume), 994-998 (back from the list),
   the line 1081 (`_cutRow.release();`) and the line 1989 (`_cutRow.release();`). The rest of the state
   machinery is left for step 4; after this step it only toggles `_releaseOwed`.

6. Rewrite the comments that describe the hold: 1994-2006, 2427-2446, 2479-2492, 3034-3045, 4120-4124.

After: every test of step 1 passes; every existing sweep (rounds 15-21) passes with max move 0. Other existing
tests fail as listed in step 3.

### Step 3. Reconcile the existing tests

Run the full suite and sort each failure. Anything that is not one of these four kinds is a regression: stop and
report it.

- (a) Asserts the hold exists (`isNot(reference(...))`, a `'held'` reason, the `holdAndRecording` precondition):
  round15 441, 444; round16 532, 559; round17 423, 439, 471, 510; round18 350; round19 341, 467; round20 334,
  381; round21 378, 462. Rewrite to expect `reference(...)`; keep every "buttons did not move" assertion.
- (b) Asserts when a stale hold is released (round19 L1-L3c 323-481, round20, round21 B1/B2 384-508): keep the
  button assertions, replace the release-time expectation with "captions equal the reference throughout".
- (c) Pins the row in band windows, `given` or the hysteresis: round13 "Stop is whole under the row" splits and
  the "450 cut takes under 480 dp" counts (639-686); round14 327-505 (including "scrolled, the row comes and
  goes" expecting `over > 0`); round15 "give up at most twice the row"; round16 596-625. Re-pin to row / deck /
  limit using T2's results; delete the `given` bound tests (the quantity no longer exists); keep the pixel-by-
  pixel scroll test as "the place does not change from frame to frame at a fixed offset".
- (d) Sweeps: no assertion changes.

After: `flutter test` green twice in a row; `flutter analyze` clean.

### Step 4. Delete the hold's state (no behaviour change)

- Fields 141-170: delete `_sessionStopPending`, `_tapSettling`, `_tapSettleTimer`, `_releaseOwed`,
  `_deckPointers`, `_stopEndTimer`, `_lostBar`, `_notice`, `_noticeSpan`, `_noticeWait`, `_noticeWaitTimer`.
  Keep `_busy` (134), `_mrCapStop` (138), `_userStopPending` (140; `_checkMrFreeCap` 1087-1088 needs it).
- Record handler: delete 290-292 (`byTap`), 324, 325, 341-343, 345-348; 336-340 becomes
  `if (saved != null) _saved = saved;`.
- State handler: delete 409-413.
- `_showNotice` 503-511 becomes
  `ScaffoldMessenger.of(context)..hideCurrentSnackBar()..showSnackBar(bar);`.
- `dispose`: delete 604-606.
- Delete 1001-1082 whole: `_kTapSettle`, `_markTap`, `_kStopEndBound`, `_boundStopEnd`, `_settleOwedRelease`,
  `_deckPointer`, `_releaseStaleHold`.
- `_recordingLost` 1107-1172: delete 1114-1121 and 1130-1171, and show the bar without keeping its controller.
  This is its form at b22ab11 (lines 955-971 there).
- `_toggleRecording` 1240-1280: delete 1243, 1249, 1253 and the `finally` at 1277-1279. `_userStopPending` is
  then cleared by the next record event (323) or the catch (1255), as it was at b22ab11.
- `_toggle`: delete 1374, 1380-1385, 1387, 1422-1423, 1507, 1527.
- Card `onDismiss` 1986-1990 becomes `() => setState(() => _saved = null)`.
- Deck: unwrap the `Listener` at 2007-2013; delete `onTakeLift` (2046, 2785, 2811-2813) and unwrap the two
  button `Listener`s at 3001-3003 and 3012-3014.

After: the suite is unchanged and green; `grep -n "_releaseOwed\|_tapSettl\|_noticeWait\|_lostBar\|
_sessionStopPending\|_deckPointer\|_markTap\|_boundStopEnd\|_releaseStaleHold\|onTakeLift" lib/home_screen.dart`
prints nothing.

### Step 5. Snackbar queue

Add `persist: false` to the `SnackBar` at 492-499 (`_onLapsed`) and at 519-526 (`_sessionEnded`).

Test first (same file as step 1): X1 from `.scratch/review-ui21/r21_attack_test.dart` 384-431, with its two
final expectations replaced by "the lapse text and `recordingLostMessage('error')` were each on screen at some
second of the 30, with no swipe" and the swipe at the end removed. Before: the lost-take text is never on
screen (round 21 F1; not re-run here). After: both are seen.

## 6. Verified and not verified

- Run at b31b55a from a temporary folder outside the repo (since deleted): the T1 probe (failed, 39.0 dp at
  about 50 ms) and the band sweep (the extents and box heights in section 3).
- Read, not run: the Flutter queue behaviour in RC3 (SDK source lines cited); X1-X3 failing (from the round 21
  review).
- Not run: the A2 placement table (derived), the 0.9 scale of the notice in the 27 dp box, T1b, T5, the "third
  of 450" estimate for option A.
- One risk for the reviewer to look at: the deck notice is tappable (`_onCutNotice`, 1210) and sits directly
  under the take buttons, so a low tap on Record can land on it. It is the same widget and handler as the row
  above the page.
