# UI refresh follow-up fixes (review of 84cfa26..eac482c + emulator screenshots, 12-21)

## Review (confirmed)
1. [High] ui_kit.dart GradientButton: Opacity -> Ink(gradient) -> FilledButton; Ink paints on ancestor Material so disabled button stays full gold (premium buy while store loading/unavailable looks tappable). Use DecoratedBox inside the Opacity (or muted colours when onPressed==null).
2. [Med] same Ink: gradient does not scroll/clip with the sheet scroll view (premium sheet at text scale >=1.3 on 360x640). Fixed by #1.
3. [Med] home_screen.dart ~2228-2300 _StageHeader: text column Positioned(bottom only) in fixed 180 SizedBox Stack, clipped at scale 1.3/2.0 -> status errors (권한 필요/연결 오류) invisible. Anchor top + ellipsis/FittedBox or minHeight.
4. [Med] ui_kit.dart:92 AppLogo Row overflows AppBar at 360dp scale 1.3 (23px)/2.0 (64px). Flexible + ellipsis.
5. [Med] home_screen.dart:2389 _LiveStage device row: latency pill fixed, overflows 20/146 px; card grows. Flexible pill or wrap to own line.
6. [Med] home_screen.dart:2797 PitchScoreSheet score Row overflows at score 100 (43/173 px). FittedBox scaleDown.
7. [Med] _SliderTile (~1609-1650) and premium_widgets LockedSlider: fixed SizedBox(height 48) clips labels/values at scale >=1.3. ConstrainedBox(minHeight 48) or stack label above slider at large scale.
8. [Low] tests home_layout_test, pitch_home_test, premium_styles_test, speaker_cap_home_test lack UMP consent channel mock (flake). Move the mock from design_review_109_test into a shared test helper; use in all.
9. [Low] home_screen.dart ~1741-1825 _ControlDeck record slot switches widget type -> _RecordButton state recreated on toggle. Always use the ValueListenableBuilder or stable key.
10. [Low] contrast < 3:1: kTrackOff (1.49 panel / 1.77 stage), neutral latency pill outline 2.21, mrPlay disabled bg 1.72. Raise to >= 3:1.
11. [Cosmetic] mr_card.dart _kCoverPresets indexed by list position -> colours shift after delete. Index by stable hash of path/id.
12. [Cosmetic] _StageHeader title fixed '노래할 준비 됐나요?' even when status is an error. Choose title by status.

## Emulator screenshots (.scratch/ui109/, 1080x2400)
13. Home: empty ~150px band between control deck bottom and ad banner on every home state.
14. Locked 에코 음색 slider track/thumb nearly invisible (overlaps #10).
15. Style chips: label off-centre to the right (~20px) on unselected/premium chips because of the empty check slot. Keep no-reflow but centre the label (e.g. reserve slot symmetrically or AnimatedSize).
16. Advanced section rows use different inset (label x 63 vs 53; track 318-825 vs 307-835) from main effects rows. Align.
17. Premium sheet: drag-handle strip flat colour with hard edge vs gradient body; 구매 복원 grey low contrast and close to gesture bar (add bottom safe inset); small print breaks a word ("구매하/면") - avoid orphan (wording or softWrap tweak).
18. MR sheet: 최근 MR section darker bg + full-width divider looks like a seam; empty-state line touches gesture handle (missing bottom safe-area inset).
19. Live deck volume/echo row: "100%" runs into "에코" label; two sliders have different track lengths; right "35%" past right margin. Equal Expanded halves with spacing.
20. Saved card bottom edge ~12px from deck; add spacing.
21. Recordings ⋮ popup same colour as page, no border/shadow; give popupMenuTheme surfaceContainerHighest + border/elevation.
