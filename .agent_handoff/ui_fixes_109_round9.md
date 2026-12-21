# UI fixes 1.0.9 — round 9 (review of f0bfec3)

Lines: lib/home_screen.dart at f0bfec3. Confirmed by scratch widget sweeps.

## Decision: one rule for the plan when the saved card is on screen
Let P0 = the plan chosen for the same state WITHOUT the card (already path-independent).
With the card, walk the ladder starting at P0 (never above it) and take the first plan where the card is whole:
 (a) the chrome pins with the card, or
 (b) unpinned, and the card fits whole in (page viewport - deck) at that plan, top visible, Close/share/list hit-testable at scroll 0.
If none, the most compact plan, unpinned (today's fallback).
This fixes both findings below with one rule; delete the separate fallback branch at 1950-1954 if it becomes redundant.

## 1. Regression: idle + saved card above 1.3x in short windows cuts the card top (fix)
Line 1950 (1952-1954; card 1679-1690). With scrollFrom removed, the fallback lays plan 0 out unpinned; in
idle the deck has no header so plan 0 always "pins without the card". 360x520, bars 24/48, 50 dp banner,
3.1x: Start, record, stop -> card y -211..231, page top 80, 291 dp cut, Close not hit-testable.
cbfb2cc drew it whole at 1.3x. Band: idle page ~302-400 dp at 360 wide; 2.0x cuts 5-65 dp.
Sweep: 97 windows newly cut (scale >=1.31, h <=720), 55 with Close not hit-testable.

## 2. Saved card shrinks pinned chrome while live (pre-existing; fix with the rule above)
375 wide, bars 20/0, 2.0x, live, save a take: h 690 and 750-760 re-pin at 1.0x (sliders 62..298 -> 47..141.5,
controls 48 dp lower); 770-860 at 1.3x; >=870 stays 2.0x — non-monotonic in height. 115 of 196 windows
pinned above 1.3x live shrink when the card appears. With the rule, the chrome keeps P0 whenever the card
fits whole at P0.

## 3. AppLogo overflow (pre-existing, lib/ui_kit.dart:108)
Row with no flexible child: 320 wide at 3.1x idle -> RenderFlex overflow 18 px. Wrap the label in Flexible
with ellipsis (keep its semantics label full).

## Optional polish
Retarget of the status-bar drive restarts a full 1000 ms curve (visible second kick); keep the remaining
duration instead if it is simple.

## Tests
Sweeps as the reviewer did: idle and live, card shown/dismissed, scales 1.0-3.1, heights 480-960 at 360/375/411
wide: card whole + Close hit-testable at scroll 0; when the card fits at P0 the chrome scale and slider
positions are unchanged by the card; buttons never move; path independence over random sequences.
