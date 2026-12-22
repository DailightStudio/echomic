# UI fixes 1.0.9 — round 12 (review of 4e50180 / 1e93ca7; verdict: do not ship). Lines at 4e50180, lib/home_screen.dart.

Root problem: the cut-reason notice is a floating SnackBar with a margin computed once from the deck buttons'
global position. It goes negative when the page is scrolled (1015-1024, assert padding.isNonNegative), covers both
live sliders for 6 s, covers the card's own link after Stop, follows onto the recordings screen, goes stale on
resize, its semantics node spans Stop, and it is dropped entirely under 480 dp (115/320 short cases say nothing).

Preferred fix: drop the SnackBar. Show the reason IN LAYOUT, inside the pinned chrome, while the card's reason
line is not fully visible — e.g. the deck caption slot (_CaptionFit) or a one-line strip in the pinned area that
already reserves height, so it can cover nothing, cannot follow navigation, re-lays out on resize, and exists in
every window size (ellipsize/fit at <=1.3x like the other captions). It disappears when the line comes into view,
on Stop->idle if the card's line is then visible, and when the card closes. Tapping it scrolls to the card or opens
the premium sheet (free-cap). If you keep an overlay instead, fix all of 1-5 below explicitly.

1. Page scrolled when a cut take arrives (360x640/720 @1.3/2.0/3.1; 360x480@1.0 scroll 400/651): no assert, the
   reason still visible.
2. Nothing over the volume/echo sliders, the speaker cap note, Stop, the pill, or the card's link/buttons.
3. Gone (or not shown) on route push, size change re-measures, Stop doesn't leave it over the card.
4. Windows 360-479 dp tall: reason visible somewhere in every cut case (incl. 320x465@1.3).
5. Semantics: one announcement, no node covering Stop.
6. Tests: scrolled-page case, coverage assertion vs sliders/card/Stop/pill, navigation and resize while shown,
   link geometry at 1.3x and 3.1x, a mutation of any gap constant must fail a test. Sweep message must match the
   committed sweep. Each new test fails at 4e50180.
