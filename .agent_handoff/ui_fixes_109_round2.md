# UI fixes round 2 (re-review of e216114, 12-21)

1. [High] ui_colors.dart:20 kTrackOff raised too far: fill vs track contrast collapsed (kNeonA 1.28, kNeonB 1.64, lavender 2.51; was 2.81/3.61/5.51). Hits level meter unlit segments (home_screen ~2247), score ring (~2957), pitch bar (~2839/2912), file_echo _RangeBar (~535), slider active track (main.dart:100). Pick a track colour giving >=3:1 vs background AND >=3:1 vs fill (or add a fill outline/edge). Test both pairs.
2. [Med] home_screen ~1599-1611 _pinnedChrome caps text at 1.3x on every screen; makes _PinnedMix stacked branch (~2743, scale(14) > 14*1.3) dead. Cap only when screen is short (e.g. height insufficient), and decide stacking from the unclamped scale.
3. [Med] home_screen ~2707-2770 item 19 shrank pinned sliders (360dp: 71dp @1.0 was 87; 47dp @1.3/2.0 was 78/59). Restore track length: less fixed label/value width, deck padding back to 16, stack when narrow. Test track width >= old values.
4. [Med] premium_sheet ~418 restore button: styleFrom(foregroundColor) ignored when disabled (store unavailable). Set disabledForegroundColor with >=4.5:1.
5. [Low-Med] premium_widgets ~79 chip trailing SizedBox(16) adds a chip row (411dp: 2->3 rows; 360dp@1.3: 3->4). Centre label without widening (e.g. symmetric padding using the existing slot, or overlay check).
6. [Low] premium_sheet ~405 word break: first sentence ("긴 반주 녹/음을") still breaks; Hangul breaks anywhere. Use word-level wrapping (e.g. insert U+2060 word-joiners inside words or wrap words in non-breaking spans) so lines break only at spaces.
7. [Low] mrPlay disabled: icon (onSurface 38%) vs new lighter bg 1.63. Set disabled icon colour >=3:1.
8. [Low] premium_widgets ~136 locked slider fill vs track 1.4:1. Fix with #1.
9. Item 13 band above ad: only 16 of ~57dp removed. Find the remaining source (measure layout in a widget test with ad slot) and remove.
10. Item 18 darker 최근 MR background not changed. Find which widget paints it and match sheet bg.
11. Shared consent mock: echo_session_test, mr_test, pitch_score_home_test, premium_sheet_test still have own copies -> use test/consent_mock.dart.
12. Tests: slider-tile test passes on parent (guards nothing) - make it test _SliderTile clipping (label/value bounds within tile). Add tests for 15 (row count at 411dp), 19 (track lengths), 13 (gap), 21 (popup theme).
