# UI fixes 1.0.9 — round 15 (review of b22ab11; verdict: not yet). Lines at b22ab11, lib/home_screen.dart.

1. The jump moved to Stop (2268-2272 releases the hold at session end; 2795-2797; comment 1769-1779 wrong): after a
   cut take, Record, then Stop, the Start/Stop centre moves 39 dp (360x350@1.0), 31 (320x400@1.3), 12, 12.
   Decision: the Start/Stop and Record buttons never move on a tap of themselves. Release the hold only when the
   cut card goes by something other than those buttons (card close/share/list, route change, app restart), and
   keep it across Stop and the next Start while the card stays. Fix the comment to list exactly where a move can
   happen (first cut card arrival; card close). Test: centres of Start/Stop and Record identical across every tap
   of those buttons in the reviewer's windows, for: cut -> Record -> Stop -> Start -> Stop; and captions back to the
   no-take layout after the card is closed.
2. Dead bound branch (2382-2383): remove it and state in the comment that the bound follows from the sizes
   (captions given up <= 39 dp at 1.0x, <= 31 dp at >=1.3x, row 24/30); add a test asserting given <= 2*row over the
   sweep so the claim is checked.
3. Add a test: a cut arriving while `inactive` (not paused) is held and announced once on resume.
New tests fail at b22ab11 where applicable (state which cannot and why).
