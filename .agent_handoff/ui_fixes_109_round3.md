# UI fixes round 3 (re-review of 9f54828, 12-21)

1. [High] home_screen.dart:1622 _pinnedChrome short-screen check uses mq.padding inside SafeArea (always 0) and ignores AppBar + ad -> cap never applies on S23 (360x780) at 2.0x: RenderFlex overflow 48px, scroll area 0dp (parent: 265dp). Decide with LayoutBuilder on the real available body height (after AppBar, SafeArea, ad slot). Test with tester.view.padding set and the ad slot present, S23/iPhone mini/360x640 sizes at 1.3/2.0: no overflow and scroll area >= ~120dp.
2. [Med] ads.dart:174 root cause was plugin bug (google_mobile_ads 9.1.0 ignores isLarge natively; fixed 9.2.0 PR 1495). Bump to ^9.3.0 (in pub cache), go back to getLargeAnchoredAdaptiveBannerAdSize, drop deprecated call + ignore. Verify Android appbundle builds (native SDK bump) and iOS via CI; check emulator: ad fills slot with no dead band. Update ads_gate_test.
3. [Low-Med] waveform unplayed bars kTrackEdge vs neon 1.13-1.46:1 (file_echo.dart:589, mr_card.dart:233). Pick an unplayed colour >= 3:1 against played neon and >= 3:1 vs background (or dim unplayed / outline). Test the pair.
4. [Low] ui_kit.dart:253 track outline stroked over the active fill (6dp active vs 4dp rect) -> grey stripe inside fill. Stroke inactive segment only. Test via paint log.
5. [Low] ui_kit.dart:285 keepWords split('') breaks surrogate pairs; use characters/runes. Test emoji.
6. [Low] premium_sheet.dart:424 restore disabled looks identical to enabled; distinct disabled style still >= 4.5:1 (e.g. no underline).
7. [Low] premium_widgets.dart:72 labelPadding zero -> check icon touches label on selected chip; 4dp gap from check slot, take from trailing spacer (width unchanged).
8. [Low] home_screen.dart:1568 stacking on short screens shrinks scroll area to 77dp at 360x640; keep side-by-side when stacking would leave scroll area too small (tie into #1 layout decision).
