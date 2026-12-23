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
