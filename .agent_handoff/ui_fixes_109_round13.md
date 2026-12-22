# UI fixes 1.0.9 — round 13 (review of 1094f8d; verdict: not yet). Lines at 1094f8d, lib/home_screen.dart.

1+3. The caption reserve is unconditional (2658-2662): captions are lost in 42 windows 336-414 dp tall idle and live
   even with no cut take; and where no caption is left to drop, the row still takes 24/30 dp and cuts Stop's top
   (windows 308-331 dp @1.0, 314-343 dp @1.3; 2286).
   Fix: reserve only while the row is shown (captions recompute with the reserve then; layout at 4e50180 is
   restored exactly when no row). Show the row only if, with the reserve, Stop stays whole; otherwise do not show
   it (a disclosed limit for windows that small). Test: idle/live captions identical to 4e50180 over the reviewer's
   sweep (w 360, h 300-900 step 6, 1.0/1.3/2.0/3.1) with no cut take; Stop whole at every dp 300-600 with the row.
2. Round 8 guard weakened: run the round 8 every-dp sweep also with the row shown, so `inset.bottom - 1` in the
   caption budget fails a test again. Restore the round 7 cases to their original heights (360/330/300) now that
   no reserve exists without a row.
4. Live regions flip with scroll and one frame late (2261, 3750, 3794). Fix: no liveRegion on either node; announce
   the reason exactly once per take with SemanticsService.announce when the cut card arrives. Test: one
   announcement per take, none on scroll crossings, none on route pop.
5. Assert the splits the commit claims (row vs card counts) exactly, and define "whole" as inside the visible page
   (excluding the band under the row).
Each new test fails at 1094f8d.
