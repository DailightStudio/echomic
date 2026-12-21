# UI fixes 1.0.9 — round 7 (review of 80bc8db)

Line numbers: lib/home_screen.dart at 80bc8db. All confirmed by scratch widget tests.

## A. Stop disc clipped in short windows while live (regression, fix)
Deck row reserves two caption lines at up to 1.3x in every state (~167dp at 1.3x),
taller than the viewport in short split-screen windows. Clipped off the 84dp disc while live at >=1.3x:
360x360 (bars 24/48) 24dp, 360x330 (24/24) 30dp, 411x300 (24/0) 15dp. dd36a1f: 0/0/5.
Lines 2254-2256, 2171-2179, 2267-2276.
Fix: when no plan pins (unpinned page), the deck must still fit — e.g. captions at 1.0 / one line,
or reserve caption height only when the viewport can hold it. Buttons must still not move between
idle and live within one window+scale (round 6 invariant). Add 360x360, 360x330, 411x300 to the
round 6 matrix with "Stop disc fully inside the page viewport" in every live state.

## B. Pinning threshold moved more than stated (tests only)
Live at >=1.3x now unpinned on 360x640, 360x700, 360x720, 393x700, 411x700, 280x653, and 360x800 live
with saved card at 1.3x. Stop and the pill stay visible there (ok). Add boundary windows
(360x700, 360x720, 393x700, 360x667, 393x640) to the matrix asserting Stop and pill fully visible
without scrolling. If A's fix lets these pin again, fine.

## C. Plan memo stale when the banner changes the viewport (fix)
Memo (line 1594) is (MediaQuery.sizeOf, scale, _running); banner slot appearing/resizing changes the
body height but not the memo, so the fallback (1892) reuses a plan that pinned in a viewport that no
longer exists. Ex: 360x720 at 2.0x, Start before the ad slot is sized, slot appears -> live unpinned at
plan 0 (2.00), contradicting `_FirstFit` doc "Never by option 0". Fresh start gives 1.00.
Fix: key the memo on the body's available height (or include the banner slot height), and the
fallback must never pick option 0. Result must be path-independent: same final state => same plan.
Test: sequences (Start then banner appears; resize 640->720 while live) equal a fresh start.

## D. Status-bar tap drive not cancelled on re-pin (fix)
Lines 459-461. animateTo(maxScrollExtent) keeps driving after the page re-pins (extent 0) when the
session ends within ~1s of the tap; Start displaced up to 510dp for ~1.3s on 375x667 iOS 1.0x live
with saved card. Fix: when the page becomes pinned or _running flips, stop the drive (jumpTo current
clamp / 0). Test it with the 60 ms running:false sequence.

## E. Stop off screen after status-bar tap in unpinned live — DECISION
Scrolling to the top while live hides Stop. Decision: while live (_running), the status-bar tap does
nothing on the unpinned page (Stop must stay reachable during a session); idle keeps round 6 behaviour.
Update the round 6 status-bar tests accordingly.

## F. ModalRoute.of in the tap callback subscribes HomeScreen (fix)
Line 456. Use a non-subscribing read (e.g. cache in didChangeDependencies, or
context.findAncestorStateOfType / ModalRoute.isCurrentOf without dependency) so dialogs don't rebuild HomeScreen.

## Out of scope (pre-existing, leave): 320dp 3.1x idle overflow, _TunePad badge at <=280dp,
_SliderTile at 240dp, banner-first-appearance 50dp shift (ads.dart).
