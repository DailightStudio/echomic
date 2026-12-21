# UI fixes round 5 (re-review of a7743d0, 12-22)

1. [High] home_screen.dart:1548-1573/1823/1887 mic-in-use pill lives in the live card inside the unpinned reverse scroll -> off screen (SE/S23 live + saved take, split 360x420 recording). App Review 2.5.14. Move the pill (or a compact one-line copy) out of all scroll views: fixed row above the Expanded body or AppBar.bottom; its height counts against the viewport. Test pill rect inside visible area in every matrix cell where mic is live.
2. [Med] home_screen.dart:1823 unpinned falls back to plan 0 (uncapped scale) -> deck text 1.3->3.1, Stop button jumps 55-108px under the thumb when saved card appears. When unpinned use the most compact plan (or keep the last pinned plan). Test button position stable across pin change.
3. [Low-Med] home_screen.dart:1888 unpin resets homeScroll offset to 0 and pin doesn't restore. Preserve the settings offset across pin/unpin (map to homePage reversed axis and back). Test.
4. [Low] home_screen.dart:1548 homePage takes PrimaryScrollController -> iOS status-bar tap broken. homePage own controller / primary:false; homeScroll primary:true. Test.
5. [Low] ads.dart _load re-pick discards loaded banner even if new AdSize equals current. Early-return when size unchanged and ad alive. Test.
6. [Low] AndroidManifest portrait lock ignored on sw>=600 with targetSdk 36 (Android 16). Treat large-screen landscape as supported: add landscape large sizes (e.g. 1280x800, 900x700 foldable) to the matrix.
7. [Low] Matrix gaps: add recording state (REC timer), loaded MR (72dp free-cap ring), _hint/_routeTip/capNote visible, pill visibility, text-scale/button-position stability across pin changes.
