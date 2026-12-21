# UI fixes 1.0.9 — round 11 (review of c0b319a; reviewer verdict: ship). Two small follow-ups.

## 1. Free-cap card: remove the Premium link's own row (Medium)
home_screen.dart:3361-3370. The link takes a 48-56 dp row; the card then unpins 81/464 live windows (shortfall
only 4-50 dp; e.g. 360x720 at 1.0x, iPhone 13 at 1.15x, 360x780 at 1.3x with the speaker cap note), live stage
591-1566 dp off screen. Reviewer estimate: removing the row saves 81/81 live and 34/34 idle.
Fix: put the Premium action on the card's existing action row (next to Close/share/list) or make the reason line
itself the tappable link — keep a >=48 dp hit target and a clear semantics label. Keep the card's look
consistent with the plain card.

## 2. Reason not shown when the card arrives cut (Medium-Low)
home_screen.dart:277-280, :3355-3359. Round 10 dropped the snackbar assuming the card is on screen; where the
chrome is unpinned the card's top (the reason line) is cut: 58/714 live windows for free-cap (480-510 dp tall),
15/714 for plain/error at 480 dp >=1.3x. Fix: when the card arrives and its reason line is not fully in the page
viewport, bring it into view (scroll the page so the card top is visible) — unless that would cut the Stop disc;
then show the old notice (text capped at 1.3x, must not overlap Stop).

## Tests
Sweep from round 10 incl. speaker route with the cap note: free-cap pinned count == plain where the plain fits;
reason line visible (or notice shown) in every window; earlier invariants hold. Tighten
test/ui_fixes_109_round10_test.dart:444 (free-cap cut bound 150 dp) to the new behaviour.
