# UI fixes 1.0.9 — round 8 (review of cbfb2cc)

Lines: lib/home_screen.dart at cbfb2cc. All confirmed by scratch widget tests.

## 1. Stop disc cut by 1 dp at every caption step (fix)
Line 2421 (cause 2372): `_CaptionFit.maxHeight = viewport - _slot - _padding.bottom` ignores the deck
Container's 1 dp Border.all, so the real bottom inset is 13 not 12. 360x340 (bars 24/48) 1.3x live:
page 123, disc needs 124. Also 360x352, 360x383 at 1.3x; 334, 346 at 1.0x; page 96; fractional widths 0.57 dp.
Fix: take the inset from the decoration (padding + border), not a hand-copied constant.
Test: 1 dp height sweep around each caption step (both scales, one fractional width) asserting the whole disc is inside the page.

## 2. Session starts with Stop off screen after a finished status-bar scroll (fix)
Lines 494-495, 511. `_stopPageDrive` returns when `_pageDriveTop == null`, so the return to the buttons
on session start only happens mid-drive. `_toggle` awaits ~15 channel calls and the tap is allowed while _busy.
375x400 iOS 1.0x idle unpinned: Start (start call held), tap status bar, drive finishes (668/668), start
resolves -> Stop at y=915, page 100..341. Fix: when `_running` becomes true, always bring the page back to
the buttons (offset 0), mid-drive or not. Simplest consistent option: also ignore the status-bar tap while _busy.

## 3. Extent change mid-drive strands the idle page halfway (fix)
Lines 485-489, 494-503. Any extent change stops the drive in place, even when still unpinned and idle.
375x345 idle unpinned, banner sized 64 ms after the tap -> stops at 400.6/723; 375x400 idle with card,
card dismissed 64 ms after the tap -> 487/720. Fix: still unpinned and idle -> retarget to the new top;
jump to 0 only on re-pin or session start.

## 4. Remove PinnedPlan.scrollFrom (DECISION)
Reviewer measured 127 windows (1.4-2.0x): without scrollFrom the card/slider text keeps the system scale
when the saved card unpins the chrome, slider tracks don't change width, card fully visible, Close
hit-testable, Stop whole, path independence unchanged (220 random sequences). Remove it.
Reword the rule: the fallback never picks a plan that does not pin without the card in the current page
(update the `_FirstFit` doc). Update the 3 tests that assert the cap (round 7 `expectCapped` at 360x800 and
375x667, round 5 card test) to assert the scale stays at the system scale and nothing moves.
