# Notices that are never seen (review of d098808 + 7141c64)

Lines are at 7141c64. d098808 has no defect. Findings below were reproduced with probe widget tests unless marked "source".
The findings of the eed7974 review are added as part 2 when that review lands; both parts go in ONE batch.

Root cause shared by all: notices go straight to the one root ScaffoldMessenger from many call sites, each with its own
policy for persistence, for the queue and for what covers it. The policy belongs in one place.

## Part 1: what to change
1. [Medium, new in 7141c64] home_screen.dart:1191 with 439. `_toggle` shows the lapse notice before `_afterUserStop` opens the
   score sheet; its 6 s run out under the sheet (visible 0 s when the sheet closes at 10 s) and the re-offer was already consumed by
   `takeTrialReoffer()`. Show it when `_afterUserStop` completes, as the re-offer does. Keep `persist: false`.
2. [Medium, old] home_screen.dart:965. The lost-take notice (5 s) runs out under the score sheet in the same way, and nothing
   else reports the lost take. Hold it until the sheet closes.
3. [Medium, old] home_screen.dart:824, 1065, 1219, mr_card.dart:53, 57, 69. A bar with an action persists by default, and several
   `showSnackBar` calls queue behind it. Undo bar up + Record fails to start: the failure was seen 0 of 60 s. Two mic-permission
   bars, then a lost take: the notice was seen 0 of 60 s.
   - Reset undo, mic permission, music permission: `persist: false`, 8 s. Share (recordings_screen.dart:261): `persist: false`, keep 8 s.
   - The two permission bars replace the current bar instead of queueing.
   - Lost take and record-start failure (incl. disk full): `clearSnackBars()` first, not `hideCurrentSnackBar()`.
     Accepted cost: a queued lapse notice can be dropped by them.
4. [Low, old] home_screen.dart:801. `_dropResetUndo` calls `close()` although its bar may not be the head of the queue: assertion in
   debug; in release (source) it hides the wrong bar and a stale undo appears later and overwrites the new value.
   `clearSnackBars()` before showing the undo bar, except that it must not silence a lost-take or record-failure notice that is
   still unread: show the undo bar after it in that case and make dropping it safe wherever it sits in the queue.
5. [Low, old] home_screen.dart:442 (466 has the same guard, source). On the recordings page the action of the lapse notice closes the bar and
   opens nothing, because `showPremiumSheet` returns when Home is not the current route (premium_sheet.dart:44).
   The action must open the sheet there, or the notice must wait until Home is in front.

One helper should own persistence, duration and queue policy, so a call site cannot forget them (project rule: no copies of a policy).

## Decided, do not change
- Screen readers: keep `persist: false`. Persisting bars brought back the blocked queue (lost take seen 0 of 60 s against 6 s).
- [Low, new] The timer runs in the background: seen 1 s, away 60 s, then a 300 ms fade on return. Judged acceptable by the reviewer: it had been on screen.
- `_userStopPending`: no path found (source, both platforms) where the take end is never sent while the listener is attached.

## Not verified
- A full-screen ad after Stop may cover the lapse notice as the sheet does. Needs a device with a live ad. If the wait in 1 and 2 can
  also cover the ad through an existing "ad closed" signal, do it; do not invent one.

## Tests
Each item gets a test that fails on 7141c64. Assert time visible and uncovered, not only presence in the tree.

# Part 2: the cut notice over the captions (review of eed7974)

Code: `_CutNoticeSlot`/`_RenderCutNoticeSlot` (`_check`), `_CutRow`, `_CutPlace`, `_CaptionFit`/`_RenderCaptionFit`, `_CutNotice`,
`_onCutNotice` in lib/home_screen.dart. No sequence moved a button; that property must stay (640-step random walks, six windows).

1. [Medium, new] A press aimed at a button lands on the notice that just appeared. The caption box starts 0-2 dp under the Stop disc and
   the tune pad. Free-limit cut, then the same press 50 ms later: opens PremiumSheet at 360x350@1.3 (1 dp under the disc),
   360x340@1.0 (2 dp), 360x360@1.0 (8 dp). After an error cut the same press scrolls Stop off screen with the session live.
   The row has the same defect at both commits: 0-4 dp above the Stop disc at 360x371, 375, 333 @1.0 and 383, 414 @1.3.
   Decided: the notice, in the row and over the captions alike, swallows a pointer that goes DOWN within 600 ms of the
   notice appearing, changing its text, or changing its place. Judge by the down, not the up. Screen-reader activation is not a pointer
   and is never blocked. One place for the rule, inside `_CutNotice` or its slot.
2. [Medium, new] Scrolled in a window that uses the captions (harness heights 335-370@1.0, 341-413@1.3 and up; scroll of about 48 dp or more),
   neither the notice nor the reason line is on screen, so a user may sing on believing it records. At eed7974^ the row was visible there.
   Decided: when the caption box is not wholly in the viewport, use the row wherever `_room` holds, even if `rowFits` is false; back
   to the captions when the box is wholly visible again. No button on screen may move by it. If the row would then cover a
   button that is on screen, say so with numbers and stop instead of choosing something else.
3. [Low, new] Placement is one frame late on resize: a stale row covers the top 24 dp of Stop for a frame at 334->335@1.0, 30 dp at
   383->384@1.3. Decide row or captions in layout, where `rowFits` is known; only "is the line cut" may need the post-frame read.
4. [Low, new] Two mutants survive the whole suite: painting the covered captions (they show through the notice), and a notice not fitted
   to the caption box. Assert the notice rect inside the caption box, and that covered captions are not painted.
5. [Low, partly old] Text over the captions is scaled to 0.78 at 360@1.0, 0.55-0.61 at 360@1.3, 0.46-0.51 at 320@1.3 (line 9.6-10.7 dp).
   Decided: over the captions use a short wording when the full one would be drawn under 0.85 of its size (the card line and the
   screen-reader label keep the full reason). Short wordings: Korean, same meaning, no new claims. Report the scale before and after at
   280, 320 and 360 wide for 1.0, 1.3 and 2.0; if some window still ends under 0.7, report it.
6. [Low, old] The ad slot. Its height is known only after ad init, consent and the size pick, so on every launch the buttons jump once
   when it arrives (50 dp in the harness; larger on tall screens). After that the slot already stays, also on no-fill.
   Decided: remember the last slot height per (width, tall) in prefs and reserve it from the first frame while ads are
   enabled; forget it when consent says ads cannot be requested or no size is returned. A first launch may still jump.
   No reserved slot for premium users. Do not touch the ad unit, request or retry logic.

Tests that let 1 and 2 through and must be strengthened: round12 "a take cut while the page is scrolled" (add 360x350@1.0 and 360x400@1.3),
round14 "scrolled, the row comes and goes" (`rowShown()` counts an off-screen notice), T6 in ui_caption_hold_test.dart (presses one
point only: add the points of item 1). Also add a return from the recordings list to ui_caption_hold_test.dart.

Left as it is: no notice at all in windows of 331 dp or less @1.0 and 340 or less @1.3 (limit of the spec, older).

# Steps
- Step 1: part 2, items 1-5 (one commit).
- Step 2: part 1 (one commit). Also check that no snack bar covers Stop at 360x350@2.0; at eed7974 the lapse notice spanned y 99-302.
- Step 3: part 2, item 6 (one commit).

# Results and changes to the steps (12-23)
Step 1 done in 8ad2d6a (1465 tests): part 2 items 1, 3, 4, 5. Text over the captions at 360 wide: 0.78 -> 1.00 @1.0, 0.55 -> 0.90 @1.3.
Still under 0.7: 280 wide at 1.3 and 2.0 (0.69); accepted. Widths use the test font.

Item 2 as decided above is dropped: the row would cover the Stop disc by up to 10 dp @1.0 and 16 dp @1.3.
**Item 2, new decision:** say it in `_MicLivePill`, the fixed row that is on screen for the whole session and moves nothing. While a session runs,
nothing records and the last take was cut, its second text (now '녹음 버튼을 누를 때만 저장됩니다') is the short reason
of the cut (`_SavedTake._why`). '마이크 사용 중' and its icon stay (App Review 2.5.14); height and row stay. It lasts as long as
the cut notice does (card closed or a new take started). No scroll listening: show it whether or not the notice is on
screen; this also covers the small windows that have no notice at all. The pill's semantics label stays as it is, so the reason is not
announced twice. Do it in step 2 as a commit of its own. Tests: scrolled at 360x350@1.0 and 360x400@1.3, and at 360x325@1.0, the reason is
visible on screen after a cut; gone after closing the card and after a new take; the pill's rect never changes.
Strengthen round12 and round14 to accept the pill as the place where a scrolled user reads the reason, and to
stop counting an off-screen notice as shown.

**Step 3 also:** recordings_screen.dart:492, the empty recordings list overflows in short windows (seen in the test log). Make it scroll or
fit; a test at 360x350@2.0 with no overflow.

Step 2 done in 65c63d8 (mic row) and 0c41a01 (lib/notice.dart, `showNotice`); 1486 tests.

**Step 3, final scope** (one commit per item):
1. Part 2 item 6, the ad slot height.
2. recordings_screen.dart, the empty list overflow (above).
3. notice.dart: plain messages (MR messages, "share failed", permission bars, lapse, re-offer) replace whatever is on screen, an unread lost take or
   record-start failure included. A less important notice must never replace one of those two: it waits behind it, like the undo bar
   does. Put the rank in the helper, not at the call sites. This includes a lapse notice shown just before a late loss report: the lost take
   still comes first, but the lapse then waits behind it instead of being dropped.
4. The re-offer bar covers Stop by 69 px at 360x350@1.0. Shorten its wording so that it does not at 1.0 (same offer, same price
   facts, no new claims). Report old and new wording and the overlap at 1.0, 1.3, 2.0.
Accepted: other bars over Stop at 360x350@2.0 (up to 84 px); they close within 8 s and can be swiped away.

## Step 3, state on 12-23 16:50 and what is left (for B)

Items 1 and 2 are pushed (2236928, b7fb8f8). Item 3 is **uncommitted in the working tree** of this machine
(`C:\Users\Jay-server\Desktop\projects\echomic`): continue from it, do not start over. The agent that wrote it stopped only because code edits belong to B.
Uncommitted files of item 3: `lib/notice.dart` (rank in the helper, `kept`), `lib/home_screen.dart` (`patient:` and `_lostHeld` gone),
`test/ui_notice_fixes_test.dart` (10 new tests, and a mock for the audio player's event channel that fixes a flaky test),
`test/ui_caption_hold_test.dart` (T3, T4, X1), `test/ui_fixes_109_round20_test.dart` (line wrapping only). `lib/ads.dart` shows as modified
through line endings only: do not commit it. Do not touch `android/` (a review of it is running).
Last full run: 1496 passed, 7 failed; analyze clean.

**3a. The seven old tests** expect a lesser notice to push an unread lost bar off the screen, which item 3 forbids. Update the expectation, not the rule:
- `ui_fixes_109_round19_test.dart` L1, `ui_fixes_109_round20_test.dart` A1: the lost bar is still shown after the trial runs out (`findsOneWidget`).
- `ui_fixes_109_round20_test.dart` A5 and `lapseWait` in `ui_fixes_109_round21_test.dart`: the lost bar and no lapse, pump 5 s, then the lapse.
- `mrNoticeWait` in `ui_fixes_109_round21_test.dart`: the lost bar, pump until `tooLarge` appears, then carry on (covers B1 twice, B2 twice).

**3b. One gap in the uncommitted helper** (read from the diff, not run): `queue.waiting` is a single slot, so a lapse waiting behind a lost take is overwritten
by any later plain notice ("share failed") and is never said. A waiting `kept` notice must survive that: show it first, then the latest other waiting one.
Taking back either one (the returned callback) must still work. Add a test that fails on the present tree.
Decided: a re-offer replaced by a lost take stays dropped. It is an ad offer, and the Premium button is still there.

**3c. Commit item 3.** `Root cause:` each call site decided whether to wait, so most replaced an unread lost take. Regression test: `test/ui_notice_fixes_test.dart`.

**4. Re-offer wording**, `_sessionEnded` in `lib/home_screen.dart`, own commit. Now: `노래가 끝났어요. 광고를 보면 15분 동안 프리미엄을 써 볼 수 있어요`, action `광고 보고 15분`.
First candidate: `프리미엄을 15분 써 볼 수 있어요`, action `광고 보기`. The ad must stay named in the text or the action. The bar must not cover Stop at 360x350@1.0;
measure the overlap at 1.0, 1.3 and 2.0, old and new, and write the numbers here. If the candidate still covers Stop at 1.0, shorten it further and say what was used.

Done when: full `flutter test` passes, `flutter analyze` clean, both commits pushed to main. Then tag main with `리뷰 요청`; the review covers steps 1 to 3 together.


## Step 3 result (12-23, B)
Item 3 done in e98a869 (the seven old tests updated to the new rule; 3b: `keptBack` slot in the helper, a lapse behind a lost take survives a later message, two new tests, the first fails on the tree before the change). Item 4 in its own commit (below).
Re-offer wording: old `노래가 끝났어요. 광고를 보면 15분 동안 프리미엄을 써 볼 수 있어요` + action `광고 보고 15분`; new `프리미엄을 15분 써 볼 수 있어요` + action `광고 보기` (the ad stays named in the action).
Overlap of the bar over the Stop disc (42 dp radius), 360x350, px: old 74 / 136 / 251 at 1.0 / 1.3 / 2.0; new -28 / -4 / 144 (negative = clear). At 2.0 it still covers Stop by 144 px: accepted by the plan (closes within 8 s, can be swiped away). Test: `the re-offer bar over Stop at 360x350@*` in test/ui_notice_fixes_test.dart (fails at 1.0 with the old wording). The 69 px in the plan was measured another way; the old wording gives 74 px here.

## Step 4: review of steps 1-3 (12-23), verdict "fix". All of it is to be fixed

Tests at fca8359: 1508 passed, analyze clean. Findings, all reproduced by the reviewer with scratch widget tests, and what is decided:

1. **A waiting re-offer comes up inside the next session** (e98a869; `_sessionEnded`, `notice.dart` waiting). Close the Premium sheet mid-song, Record fails or a take is lost,
   Stop, Start again within the bar's time: the ad offer appears 2.4 to 4.4 s after Start, and at 360x350@2.0 a press on the middle of Stop opens Premium.
   Decided: `showNotice` takes an optional "still valid" check, run when the bar is really put up (at once or after waiting); invalid means not shown and the next waiting one follows.
   The re-offer is valid only while no session runs, and if it was never shown its once-per-trial flag is given back so the next session end offers it. A re-offer already on
   screen when Start is pressed is taken back too. Go through every other `showNotice` call and give the check to each whose action or text can be out of date after waiting (undo, permission, MR).
2. **A lost take or a lapse under any sheet but the score sheet is never seen** (older; `_whenSeen` knows only `_afterStop`). Premium sheet or MR sheet open: the bar runs out underneath.
   Decided: the rule goes in the helper. While a modal (sheet, dialog) lies over the page the bar belongs to, bars wait; they come up when the last modal closes, in the usual rank.
   Full pages with their own Scaffold (recordings) still show bars at once. A bar already up when a sheet opens and not yet closed: an urgent or kept one is shown again after the sheet
   unless it had been visible for its whole time; a plain one just ends. A messenger that belongs to the sheet itself is not held. If this makes `_whenSeen` or `_afterStop` partly redundant, remove what is redundant.
3. **The remembered ad slot is never released when the pick throws** (2236928; `ads.dart` `_load`: init, `canRequestAds`, the size call). Decided: catch, release the slot, allow a later pick to try
   again. Do not forget the remembered height for a passing error.
4. **An undo bar waiting behind a lost take is dropped by any later notice** (e98a869; lost take, reset settings, then a permission bar: the reset cannot be undone).
   Decided: a waiting undo is kept like a lapse. Waiting order: lapse, undo, then the latest plain one. A newer undo replaces an older one. Prefer one ordered list over a third slot.
5. **Bars cover the main button on ordinary phones at 2.0** (older): 360x640@2.0 re-offer 99 dp, permission 101 dp over Start, record failed 19 dp over Stop; 360x800 39 dp; 411x891 20 dp.
   Decided: `showNotice` caps the text scale of every bar, content and action, at `kPinnedTextScaleMax` as the lost-take bar does; the cap at that call site goes. Goal: no overlap with
   the main button at 360x640 and larger at any scale. Report what is left at 360x350.
6. **Take-back of a kept bar is undone by an urgent notice within 250 ms** (e98a869, not reachable from the app today): `up` still points at the leaving bar. Decided: taking back clears it at once.
7. **Test gaps** in `test/ui_notice_fixes_test.dart`: `:521` swallows exceptions (drop it); `:522` asserts the overlap at 1.0 only (also 1.3); `:413` does not assert the undo bar that follows; two
   mutants of `notice.dart` survive the helper tests (kept before waiting at line 46, and removing line 98). Add tests that kill both.
8. **Two from the unverified list, cheap to close.** (a) `StopInterstitial.maybeShow` returns right after `ad.show()`, so held notices run out under the ad: it completes when the ad is dismissed or fails to show,
   with no way to hang the stop flow if neither callback comes (the app being back in front after the ad counts as dismissed). Ad timing, frequency and requests do not change. (b) a throw between `_engine.stop()` and `over()` leaves `_afterStop` pending
   for ever: use `finally`.

Every fix has a test that fails on fca8359 (say which could not have one). Rules that stay: a lost take and a failed Record are never replaced by a lesser notice, nothing moves the buttons, `마이크 사용 중` always stays on screen.
Commits: (I) items 1, 2, 4, 5, 6, 7 in `notice.dart` and its callers, (II) items 3 and 8. Full `flutter test` and analyze before each push. Results go below.

### Results (07fa365 items 1, 2, 4-7; e68bed0 items 3, 8)

`flutter test`: 1547 passed after (I), 1555 after (II); analyze clean both times.

Overlap with the main button in px (positive = covered), before -> after:

| window@scale | re-offer | permission | record failed |
|---|---|---|---|
| 360x640@2.0 | 101 -> -47 | 101 -> -21 | 21 -> -47 |
| 360x640@3.0 | 498 -> -47 | 498 -> -21 | 141 -> -47 |
| 360x800@2.0 | 39 -> -109 | 39 -> -83 | -41 -> -109 |
| 360x800@3.0 | 596 -> -109 | 596 -> -83 | 79 -> -109 |
| 411x891@2.0 | 20 -> -88 | 20 -> -88 | -20 -> -88 |
| 411x891@3.0 | 460 -> -88 | 460 -> -88 | 100 -> -88 |

Left at 360x350: the permission bar covers 22 px of Start at 1.3, 2.0 and 3.0 (at 1.0 clear). Re-offer and record failed are clear at every scale (re-offer at 2.0 was 144). Lost take, lapse, undo and MR bars were not measured there.

Valid checks: re-offer, lapse (`!Premium.entitled`), mic permission (`!_running`), music permission and song list (only the latest ask), MR messages that say to wait (`MrController.stillTrue`).
None on: lost take, record failed, share failed, purchase messages, the recordings screen's echo-file bar (nothing to go out of date while they can wait), undo (`_dropResetUndo` already takes it back).
`_whenSeen`/`_afterStop` stay: the interstitial is not a route, so the helper cannot hold for it.

Tests that could not fail on fca8359: those that use the new API (dialog rank order, newer undo, untrue notice, next one follows, `unshown`, a sheet's own messenger, `stillTrue`), and by nature the two mutant killers and "a lapse whose own action opened the sheet" (guards). Every item has at least one test that did fail.

Open:
- Popup menus (`PopupMenuButton` in the MR card and recordings) are `PopupRoute`s, so they hold bars like a sheet: a plain bar on screen ends when one opens.
- Interstitial: not checked on a device (callback and lifecycle order, iOS in particular). On iOS, leaving the app and returning while the ad is still up ends the wait early. `Engagement.realSessionEnded` now runs after the ad, so it is not counted if the app is killed during the ad.
- A banner pick that threw is retried at the next window size change only, not on a timer.
- Older, unchanged: a throw after `_running = false` in the stop path sets the status to `시작 못 함`.
- Screen readers and the capped bar text were not checked on a device.

## Step 5: re-review of step 4 (12-23), verdict "ship", small defects left. All of it is to be fixed

Line numbers are those of e68bed0. Touch lib/ and test/ only (android/ belongs to another agent).

1. **Re-offer flag given back to an entitled user** (`home_screen.dart:499`). Lost take holds the re-offer, the user gets a trial meanwhile, the offer is dropped as untrue and the flag is set again: an unasked ad offer after a later ordinary session. Give the flag back only if `!Premium.entitled`.
2. **A plain bar jumps ahead of a waiting undo and cuts the lapse short** (`notice.dart` `add`). Lapse up, undo waiting, then a plain one comes: order was plain, undo, and the lapse only flashed. A plain notice waits when the one on screen is kept and something is waiting. Keep the documented order: lapse, undo, latest plain. With nothing waiting, today's behaviour stays.
3. **Four guards no test holds.** One test each, seen red with the guard removed:
   - `home_screen.dart:228-229` `valid: () => _mr.stillTrue(m)`, driven through `onMessage` on the home screen
   - `home_screen.dart:495` `!_running` in the re-offer's `valid`
   - `notice.dart:119` `!old.leaving`
   - `notice.dart:174` `up = null` in `remove`; if it is truly redundant with `leaving`, simplify to one of the two instead
4. **A stop that throws reads as a failed start** (`home_screen.dart` `_toggle` catch, for example `Analytics.echoStop` throwing after `_running = false`): status `시작 못 함`, a start-failed hint, a `start_failed` event, and the re-offer beside them. The stop branch must not log or show a failed start; the session is ended, so show the ordinary stopped state. If the engine did not stop (`_running` still true), `연결 오류` stays as it is.
5. **Bars lie over the ad banner** (360x640: bar y 514-582, banner 542-592, 30 of the action's 48 px over the ad). Lifting the bars would put them over Start, so DECIDED: no layout change. The banner takes no taps while a notice is up or leaving, and for 1 s after it is gone (`AbsorbPointer` or like it around the ad, fed by one listenable owned by `notice.dart`). The ad must not rebuild, reload or move when that flips. Test: tap at the action's place while up, right after closing, and after 1 s (then the ad gets it).
6. **Engine-started session** (`home_screen.dart:320`, `state` with `running: true`) does not take the re-offer back: it stayed 8.2 s in a live session. Do what a normal Start does, through one shared function.
7. **Re-offer outlives its ad**: when `RewardedUnlock.available` turns false, or the user becomes entitled, while the bar is up, take it back (the flag follows item 1).
8. **Silent MR import** (`mr.dart:402-406`): a message dropped by `stillTrue` while it waited under a sheet leaves a shared MR in the list with nothing said. The half that is still true ("MR을 목록에 담았어요") should be said.

Accepted, not to change: late notices when an ad never reports being dismissed (2 min limit).

Commit in small commits (each fix: `Root cause:` and a test), push. Write results here under `### Results of step 5`.

### Results of step 5

Commits, oldest first: 285eaae (item 1), 4e62a46 (2), f0b1970 (6), 97bb074 (7), 12d9a74 (4), 6c7b575 (5), 4b4319c (8 and 3a), 96c582f (3b and one more defect), 130a49d (3c, 3d).

`flutter analyze` clean; `flutter test` 1568 passed.

Every new test was seen red without its fix or guard. Item 3: all four guards are needed, none was removed. `up = null` covers a bar taken back before it was drawn
(queued behind a leaving one), which `leaving` cannot see.

Differences from the plan:
- One defect the plan does not list (96c582f): Start pressed while the last stop still waits for an interstitial that has not come up. With nothing holding it, the re-offer
  went up during that Start and stayed 8.2 s in the live session. The offer's `valid` now asks `!_busy` as well. The held variant of the same race is what holds `!_running`.
- Item 3a: the MR `valid` is gone (item 8). The bar reads `stillTrue` when it is built and shows the whole sentence or `kMrListed`.
- Item 6: the shared function is `_dropReoffer`, called at the Start press and on the engine's `running: true`.
- Item 7: an offer that was on screen when taken back is not given back (once per trial, as before); one never shown is, unless the user is entitled.
- Item 5: `noticeOnScreen` (notice.dart) says a bar is in the tree; the 1 s is timed by `AdBanner`, so it dies with the banner. The banner absorbs while the bar is up too.
  In the test (320x50 banner) the bar's own margin already refuses taps while it is up, so what was seen red without the fix is the time after the bar is gone.

Not verified:
- No device or emulator run. That `AbsorbPointer` keeps touches from the native ad view (Android, iOS) is shown only by the Flutter hit test.
- Screen readers over the absorbed banner.
- Unchanged: a throw in the stop path between `_engine.stop()` and the `setState` still leaves `_running` true and shows `연결 오류`.
