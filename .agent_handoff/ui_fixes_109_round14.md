# UI fixes 1.0.9 — round 14 (review of eb281f7; verdict: not yet). Lines at eb281f7, lib/home_screen.dart.

1. `_CutRow.given` correction (2307-2308) has no test: replacing it with 0 passes all round 13 tests but the row
   flips every frame at 360x350@1.0 (offsets 87+), 360x360@1.0 (104+), 360x380@1.3 (90+). Add a pixel-by-pixel
   scroll test with given > 0 asserting the row is stable; it must fail with the mutation.
2. Stop/Record jump when the row comes or goes (2716-2721, 2314): up to 39 dp at 360x350@1.0; on the next Record
   tap the button just tapped moves. Decision: once the row has been shown in a session, keep the reserve until the
   session ends (Stop -> idle), not until the row hides. So Record never moves under the finger; the one move left
   is when the cut card arrives (the card itself arrives then). Test: Record disc centre identical before/after the
   tap that hides the row, in the reviewer's windows; document the remaining arrival move in the code comment at
   1744-1746.
3. Row shown while the line is whole near the boundary (2307-2310; 360x350@1.0 offsets 111-125): accept as the
   anti-flicker hysteresis, but bound it: the row may stay at most until the line is whole by >= the row height,
   then it goes. Fix the doc comment at 3784, and make the test at line 340 run scrolled too.
4. Announcement while the app is in the background (304, 974-978): if the take is cut while not resumed, defer the
   announcement until AppLifecycleState.resumed (once). Test with a fake lifecycle.
5. Android announce API: keep sendAnnouncement (works on SDK 36, deprecated not removed); add a code comment with
   the reason and the Flutter issue/doc link. No code change.
Each new test fails at eb281f7.
