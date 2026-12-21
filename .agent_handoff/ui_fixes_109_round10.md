# UI fixes 1.0.9 — round 10 (review of f4b00f2)

## Decision: plan rule with the saved card (replaces round 9 clause b)
Round 9's "unpinned at P0 counts as whole" hides the live stage on mainstream phones (iPhone 13 390x844 at
1.15x: stage 442 dp off screen; 220/1200 live windows regressed vs f0bfec3; some leave 4-16 dp of settings).
New rule, P0 = plan without the card:
 1. Stay pinned at P0 if stage + card + deck fit the viewport — the card may borrow the settings' 120 dp floor
    (kMinScrollArea) while it is up (settings area may shrink to 0 while the card shows).
 2. Else walk down the ladder from P0 and take the first plan that PINS (with the same floor-borrowing).
 3. Only if none pins: most compact plan, unpinned (today's fallback).
Unpinned is never preferred over pinned. Reviewer's computation: 480/544 windows stay pinned at P0 with nothing
moved. Covers the pre-existing 1.0x case too (iPhone SE 375x667 missed by 2 dp).
Lines: home_screen.dart:1952-1958 (walk), :2077 (cardWhole) at f4b00f2.

## Snackbar covers Stop at large text (pre-existing, fix)
home_screen.dart:938, :970: free-cap take and failed take show a snackbar that at 2.0x hides Stop for 5-8 s and
at 3.1x covers the screen (Flutter "Floating SnackBar presented off screen" assert). The saved card already says
it: drop the snackbar on these two paths (keep semantics announcement if the card doesn't announce itself).

## Tests
- Sweep widths 320-430 x scales 1.0-3.1 x heights 480-960, live and idle, card shown/dismissed, BOTH card kinds
  (plain and mr_free_cap): when pinned, stage visible; pinned whenever some plan pins; card whole with Close
  hit-testable whenever pinned; buttons never move; path independence.
- test/ui_fixes_109_round9_test.dart:563 `expect(cut, greaterThan(0))` — remove (it fails the day the cut is
  fixed); expectCard (384-390) must bound the cut instead of passing any amount at 1.0x.

## Logo (cosmetic)
ui_kit.dart:127: drop the name when its box is under ~2 glyphs (not only < 34 dp).

## Out of scope (cosmetic, split-screen only): card cut 5-78 dp in 480-540 dp tall windows at 1.0x.
