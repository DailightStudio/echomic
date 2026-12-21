# UI fixes round 4 (re-review of b37f574, 12-21) — pinned chrome layout keeps breaking

Root problem: PinnedPlan predicts pinned chrome height from a table measured on a 360dp phone, so any case outside the table overflows. Three review rounds keep finding new sizes. Replace prediction with a layout that cannot overflow by construction.

Decisions:
- Lock Android to portrait (iOS Info.plist is already portrait-only). AndroidManifest MainActivity screenOrientation="portrait" (keep configChanges). This removes landscape cases (findings 2, 3 landscape).
- Home body: if the pinned chrome (live card + saved card + deck + pinned mix) plus kMinScrollArea does not fit the real available height, the pinned chrome stops being pinned and scrolls with the content (single scroll view), instead of overflowing. Decide from the real measured height of the chrome (e.g. a custom RenderObject/CustomMultiChildLayout or measure-then-decide via LayoutBuilder + IntrinsicHeight / a render-box size callback), not a table. Keep the text-scale cap (1.3) as the first step when it is enough; extrapolate nothing.
- Remove the PinnedPlan height table if no longer needed.

Findings:
1. [High] home_screen.dart:1676-1691 table ends at 2.0; scale 3.1 (iOS a11y) on 430x932 with saved card overflows 55px, scroll 75dp.
2. [Med-High] ads.dart:168 banner size chosen once; rotation leaves large slot -> 8dp scroll + 156px overflow. Fixed by portrait lock; still re-pick size if available height changes (split-screen resize).
3. [Med] home_screen.dart:1715/1728 no fallback when even 1.0 doesn't fit: split-screen 360x420 live overflows 25px. Fixed by the scroll fallback.
4. [Low] live + saved card leaves ~103dp on S23/iPhone SE. Covered by the fallback; add tests.
5. [Low] ads.dart:186 AdSize.banner fixed 320 wide in windows < 320dp -> no ad. Use banner only if width >= 320, else standard anchored adaptive.

Tests: matrix over sizes {360x640, 360x780 (24/48 bars), 375x667, 375x812, 411x914, 430x932 (59/34), split 360x420, 300x500} x scales {1.0, 1.3, 2.0, 3.1} x states {idle, live, live+saved, idle+saved} with ad slot present: no overflow anywhere, and either scroll area >= 120dp or chrome scrolls (record button still reachable by scrolling).
