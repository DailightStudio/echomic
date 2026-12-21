# EchoMic 1.0.9 UI mockup refresh plan

The source is `.agent_handoff/mockups_109/`. Where the two rounds differ, the second round (em91 to em97) wins over astra-01 to 06.
The current state is in `.agent_handoff/ui_shots_109/after_*.png`.
This change is presentation only. Do not touch business logic, entitlement, ads, or native code. Keep every existing `Key(...)` and every Semantics label and value. The AdMob banner slot (`home_screen.dart:1538-1540`, Divider + 24 dp gap + `AdBanner`) stays exactly as it is.

## Decisions carried in (do not revisit)

- The "노래 끝내고 광고 보기" button (em92 right) is NOT added. The trial is still re-offered when the session ends (`_sessionEnded`, `home_screen.dart:422`).
- Behaviour from the design review stays as it is: the MR 60 s cap countdown, the grandfathered trial take, reset undo, 48 dp sliders, the chip check slot (`Key('chipCheckSlot')`), the pitch idle hint, and the trial re-offer.

## Judgment calls (substitutes and skips)

| Mockup element | Call | Why |
|---|---|---|
| Microphone hero photo (em94, em93) | **Raster asset** `hero_mic` (see "Raster assets"), with a gradient fallback | Owner request: real asset, no substitute |
| 3D gold crown (em92) | **Raster asset** `premium_crown`, with a gradient fallback | Owner request |
| MR waveform with playhead (em91, em97) | Thin seek `Slider` (track 4 dp, 48 dp touch) plus a time row `00:45 … 03:44` under it | The app has no peak data |
| File-echo waveform with the first minute highlighted (em96) | A 56 dp bar: full track in `kTrackOff`, the first `min(60 s, dur)` (free) or `min(600 s, dur)` (premium) filled with the neon gradient, and the times `00:00 / 01:00 / 03:24` under it | No peak data |
| Segmented level meter (em91, em94) | Restyle `_LevelMeter` as segments driven by the existing `level` notifier | The data exists; only the look changes |
| Latency numbers | Use the real `LatencyMemory` value. The pill shows the existing `label()` text (`지연 약 28ms · 빠름`), coloured by grade | `latency_test.dart` and `home_layout_test.dart:212-299` pin the string |
| Bluetooth/earphone advice inside the live card (em94 right) | Stays as a caption directly UNDER the live card (`Key('speakerEarphoneTip')`) | `home_layout_test.dart:145,232` require `liveStage` height < 160 |
| "15초 남음" in the MR card footer (em91 left) | Skipped. The footer shows only `kMrFreeCapNote`. The countdown stays under the record button | It would need the take clock wired into the card |
| Premium perk "오디오 파일에 최대 10분까지 에코 적용" | Skipped. The perk strings stay as they are; only the icons and the card change | `FileEcho.supported` is async, and `premium_sheet_test.dart:430-450` enforces "only perks that ship today" |
| "녹음 저장됨 01:00" | Keep `녹음 저장됨 · 1:00` | Pinned by `home_layout_test.dart:363,474,515` and `mr_test.dart:1054` |
| em97 right panels (per-device latency table, screen-reader sample, 48 dp touch-area demo) | Skipped | These are design annotations, not screens |
| Recordings screen top button (blurred behind the em96 sheet) | Skipped; the FAB stays | Only seen blurred |
| MR cover tiles, app logo, premium waveform | Drawn in code (gradient square + icon, `ShaderMask` over `Icons.graphic_eq_rounded`, bars) | Code can draw these |
| Home "파일에 에코 넣기" quick action (em94) | Opens `RecordingsScreen(autoAddEcho: true)`, which runs its existing `_addEcho()` once it knows file echo is supported | Reuses the existing flow and result handling (reload, reveal, share snackbar) with no new render logic |

## Raster assets (designer bot produces these)

Path root: `assets/images/mockup_109/`. Flutter resolution variants go in `2.0x/` and `3.0x/` subfolders that use the same file name.

| Name | Used in | Size (dp) | Format | Variants | Notes |
|---|---|---|---|---|---|
| `hero_mic.webp` | Idle home hero, right side (em94 left, em93). Widget `_StageHeader` | 200 × 170 | WebP with alpha | 1x 200×170, 2x 400×340, 3x 600×510 px | Mic head angled down-left, magenta/violet smoke and bokeh. Left and bottom edges fade to fully transparent so it sits on `kStageBg #0F0D16` with no seam. No text |
| `premium_crown.webp` | Premium sheet hero (em92 left, centred at 128 dp wide) and the compact variant (em92 right, top-right at 88 dp wide). Widget `PremiumSheet` | 128 × 112 (drawn at 128 or 88 wide) | WebP with alpha | 1x 128×112, 2x 256×224, 3x 384×336 px | Glossy gold crown with a violet rim light. Transparent background. No shadow baked outside the canvas |

Files:
```
assets/images/mockup_109/hero_mic.webp
assets/images/mockup_109/2.0x/hero_mic.webp
assets/images/mockup_109/3.0x/hero_mic.webp
assets/images/mockup_109/premium_crown.webp
assets/images/mockup_109/2.0x/premium_crown.webp
assets/images/mockup_109/3.0x/premium_crown.webp
```
`assets/photos/header_mic.jpg` stays declared and on disk. Deleting it is not part of this plan.

## Tokens (sampled from the PNGs with PIL; approximate)

- Background: `#0F0D16` (the current `kStageBg #0E0B14`; keep it).
- Panel: `#211E2A`. Panel border: white 6%.
- Deck: `#191621` (the current `surfaceContainer #17121F`; keep it).
- Chips: normal fill `#262231`; selected fill `#442868` with border `kNeonA`.
- Slider track: inactive `#40394D`, active `#AB6AFF`.
- Neon gradient: `#A357F8` to `#E454C5` (close to the current `kNeonA`/`kNeonB`; keep those).
- Gold: buy gradient `#FFDA88` to `#FFBF59`; gold tint fill `#31261F`; gold text stays `kPremium #FFC857`.
- Latency pills: fast fill `#163633` with text `kTune`; normal is outlined in `#5A4F7A` with lavender text; slow fill `#392822` with text `kPremium`.
- Watch-ad card: `#322A44`.
- MR cover gradient: `#D879B9` to `#582B94`.
- Radii: panel 24, button 16, sheet top 28, pill stadium.

## Mapping table

| Mockup element | Current widget / file:line | Change | Step |
|---|---|---|---|
| Colours, radii, panel style | `lib/ui_colors.dart:1-11`, theme `lib/main.dart:24-65` | Add tokens; theme the card, snackbar, bottom sheet, buttons, chips and slider | 1 |
| Gold "프리미엄" pill / text mark | `PremiumPill` `lib/premium_widgets.dart:7-29` (gold fill) | Gold outline (or tint fill) with gold text and crown | 1 |
| Style chips: neutral fill, gold-tinted premium chips | `PremiumChip` `premium_widgets.dart:34-95` | Gold tint fill + gold border + gold text when `premium`; keep `chipCheckSlot` | 1 |
| Slider rows: label, track, value on one line | `_SliderTile` `home_screen.dart:1548-1610` (two lines) | One `Row` at 48 dp height: label (88 dp), Slider (Expanded), value (right). Keep the Semantics wrapper | 1 |
| Locked 에코 음색 row | `LockedSlider` `premium_widgets.dart:100-153` | One row: label, dimmed slider, gold `PremiumPill` on the right. Semantics unchanged | 1 |
| Raster slots with fallback | none | `MockupImage` widget + pubspec directory entry | 2 |
| App bar: logo + left title, gold pill, playlist icon | `AppBar` `home_screen.dart:1170-1182`; `PremiumAction` `premium_sheet.dart:395-470` | Logo + "에코마이크" left-aligned; `PremiumAction` becomes an outlined gold pill; list icon becomes `Icons.queue_music_rounded` | 3 |
| Hero: "● 마이크 대기 중 / 노래할 준비 됐나요? / subtitle + mic photo" | `_StageHeader` `home_screen.dart:2126-2216` (grey photo, centred status, meter) | Left text column + `hero_mic` on the right; the "다시 불러 볼까요?" variant after a session | 3 |
| Quick actions "MR 넣기 / 파일에 에코 넣기" | `_MrCard._empty` `mr_card.dart:128-147` (inside an "MR" card) | Two-button row; no card while empty | 3 |
| "에코 스타일" section, flat, "직접 조절" caption | Effects `Card` `home_screen.dart:1242-1350` ("효과" at 1249) | Remove the Card wrapper; title "에코 스타일"; trailing "직접 조절" when no preset is active | 4 |
| "고급 설정" row with chevron | Advanced `Card` + `ExpansionTile` `home_screen.dart:1353-1496` | Flat (Divider above, no Card); keep the ExpansionTile and its children | 4 |
| Toast style + "실행 취소" | SnackBars `home_screen.dart:410-418, 718-734`; theme | Floating, rounded, panel colour (theme, step 1); undo label `되돌리기` becomes `실행 취소` | 4 |
| Live card: eyebrow, device row + latency pill, segmented meter | `_LiveStage` `home_screen.dart:2219-2278`, `_MicLivePill` 2324-2422, `_LevelMeter` 2075 | Panel card; eyebrow row; device icon + name; grade-coloured pill | 5 |
| Pinned 볼륨/에코 with % values, inside the deck | `_PinnedMix` `home_screen.dart:2524-2602`; `_ControlDeck` 1613-1730 | Deck takes `_PinnedMix` as a header above a divider; values added | 5 |
| Record button: check icon, `0:45 / 1:00` + `15초 남음` under it, ring progress | `_RecordButton._body` `home_screen.dart:1796-1869`; captions in the deck 1695-1702 | As described | 5 |
| Running stop button: dark fill, lavender ring | `_StartButton` `home_screen.dart:1872-1946` | Change the border colour | 5 |
| "녹음 저장됨" card with share icon, X, premium link | `_SavedCard` `home_screen.dart:2443-2521` | Panel; header row; body text; gold link on the MR cap | 5 |
| MR player card: cover tile, "MR 반주" eyebrow, title, round pause, seek + times, MR 볼륨, cap footer | `_MrCard` build `mr_card.dart:79-111`, `_player` 149-225 | Restyle | 6 |
| MR sheet: close X, grouped sources, cover tiles, ⋮ → 삭제, undo toast | `_MrSheet` `mr_card.dart:229-393` | Restyle; add a ⋮ `PopupMenuButton` that calls the existing `_confirmDelete` | 6 |
| Premium sheet: crown, "에코마이크 프리미엄", perk card with icons, gold buy, watch card, restore last | `PremiumSheet` `premium_sheet.dart:186-350`, `_Perk` 371, `_MicWave` 472 | Restyle and reorder (buy → watch + note → restore) | 7 |
| Pitch score: gradient ring, "92점", trophy line, bars, rows, gradient 확인 | `PitchScoreSheet` `home_screen.dart:2604-2686` | Restyle | 7 |
| File echo sheet: file card + range bar, "에코 스타일", copy, gradient and gold buttons | `FileEchoSheet` `file_echo.dart:342-461` | Restyle | 7 |

## Steps

Run `flutter analyze` and `flutter test` after every step; both must pass. Commit each step on its own.

### Step 1: Tokens, theme, shared primitives

Files:
- `lib/ui_colors.dart`
- `lib/main.dart`
- new `lib/ui_kit.dart`
- `lib/premium_widgets.dart`
- `lib/home_screen.dart` (`_SliderTile` only)

Changes:
1. `lib/ui_colors.dart:1-11`: add these tokens.
   - `kPanel #211E2A`, `kPanelBorder` (white 6%), `kChipFill #262231`, `kChipSelected #442868`, `kTrackOff #40394D`
   - `kPremiumTint #31261F`, `kPremiumGradient = [#FFDA88, #FFBF59]`, `kNeonGradient = [kNeonA, kNeonB]`
   - `kFastFill #163633`, `kSlowFill #392822`, `kNeutralLine #5A4F7A`, `kWatchFill #322A44`, `kCoverGradient = [#D879B9, #582B94]`
   - `kRadiusPanel = 24`, `kRadiusButton = 16`, `kRadiusSheet = 28`

   Keep every existing constant and its value.
2. `lib/main.dart:24-65` `_theme()`:
   - `cardTheme`: radius `kRadiusPanel`, colour `kPanel`, `side: BorderSide(color: kPanelBorder)`.
   - `snackBarTheme`: `behavior: SnackBarBehavior.floating`, `backgroundColor: cs.surfaceContainerHighest`, rounded 16, `actionTextColor: Color(0xFFCDB4FF)`.
   - `bottomSheetTheme`: `backgroundColor: Color(0xFF1B1824)`, top radius `kRadiusSheet`, `showDragHandle: true`.
   - `filledButtonTheme` / `outlinedButtonTheme`: `minimumSize: Size.fromHeight(52)`, radius `kRadiusButton`.
   - `chipTheme`: `backgroundColor: kChipFill`, `selectedColor: kChipSelected`, side `kNeonA` when selected, else none.
   - `sliderTheme`: add `inactiveTrackColor: kTrackOff` and `thumbColor: Color(0xFFE6D6FF)`.
   - Set `appBarTheme.centerTitle: false`.
3. New `lib/ui_kit.dart` with small stateless widgets:
   - `Panel({child, padding = EdgeInsets.all(16), margin})`: a `Container` using `kPanel`, `kPanelBorder` and `kRadiusPanel`.
   - `GradientButton({required String label, IconData? icon, VoidCallback? onPressed, List<Color> colors = kNeonGradient, Color foreground = Colors.white, Key? key})`: a `FilledButton` with a transparent background inside a gradient `Ink`, so `find.byType(FilledButton)` and `widgetWithText(FilledButton, …)` still match. Disabled state at 40% opacity.
   - `AppLogo()`: a `ShaderMask` with `kNeonGradient` over `Icons.graphic_eq_rounded` (26 dp) + "에코마이크" text (titleLarge, w700). Wrapped in `ExcludeSemantics` for the icon only.
   - `SheetCloseButton()`: a 40 dp circular `IconButton` (`Icons.close_rounded`, tooltip `닫기`, `surfaceContainerHighest` fill) that pops.
4. `lib/premium_widgets.dart`:
   - `PremiumPill` (7-29): transparent fill, gold text, crown size 14, no fill box. Keep the class name and the text `프리미엄`.
   - `PremiumChip` (34-95): when `premium`, pass `backgroundColor: kPremiumTint`, `side: BorderSide(color: kPremium.withValues(alpha: 0.45))`, and label colour `kPremium` (any entitlement). Use the crown icon `Icons.workspace_premium_outlined`. Keep the `chipCheckSlot` avatar as it is.
   - `LockedSlider` (100-153): one `SizedBox(height: 48)` `Row` holding label (width 88), `Expanded(Opacity(0.4, Slider))`, and `PremiumPill`. Keep the outer `Semantics` exactly.
5. `lib/home_screen.dart:1548-1610` `_SliderTile`:
   - Replace the Column with `SizedBox(height: 48, child: Row(...))`: `SizedBox(width: 88, Text(label))`, `Expanded(Semantics(label, value, child: Slider(...)))`, and `SizedBox(width: 64, Text(valueLabel, textAlign: end, style: labelLarge w700, kNeonA-light #C9A8FF))`.
   - Keep `padding: EdgeInsets.symmetric(horizontal: 9)` on the Slider.
   - Allow the label to scale: wrap the label in `Flexible` with `maxLines: 2` for large text.

Tests: no finder changes are expected. If `design_review_109_test.dart:126` or the 48 dp checks fail, fix the layout, not the test.

Acceptance: `flutter test` is green. Golden-free visual check: chips, sliders and cards render in the new palette on the home screen.

### Step 2: Raster asset slots with fallback

Files:
- `pubspec.yaml:39-40`
- new `assets/images/mockup_109/.gitkeep`
- `lib/ui_kit.dart`

Changes:
1. `pubspec.yaml:39-40` currently reads:
   ```yaml
     assets:
       - assets/photos/header_mic.jpg
   ```
   Add `    - assets/images/mockup_109/`. Create the directory with `.gitkeep` so the build does not fail before the designer files land. Whether Flutter bundles `.gitkeep` is unverified; if it does, it is harmless.
2. `lib/ui_kit.dart`: add `MockupImage({required String name, required double width, required double height, required Widget fallback, BoxFit fit = BoxFit.contain, Alignment alignment = Alignment.center})`.
   - It returns `Image.asset('assets/images/mockup_109/$name', width, height, fit, alignment, excludeFromSemantics: true, errorBuilder: (_, __, ___) => SizedBox(width, height, child: fallback))`.
   - Add two ready fallbacks:
     - `heroFallback()`: a `RadialGradient` centred at (0.4, -0.2) with colours `[kNeonB @35%, kNeonA @25%, transparent]`, plus a centred `Icons.mic_rounded` at 96 dp in white @18%.
     - `crownFallback(double size)`: a circle with `LinearGradient(kPremiumGradient)` and a `kPremiumOn` `Icons.workspace_premium_rounded` at size × 0.55.

Tests: add `test/mockup_image_test.dart`. Pump `MockupImage(name: 'missing.webp', …, fallback: const SizedBox(key: Key('fb')))` and expect `Key('fb')` after `await tester.runAsync(() => Future.delayed(Duration(milliseconds: 50))); await tester.pump();`.

Acceptance: `flutter build apk --debug` (or `flutter analyze` + `flutter test` if no SDK target is available) succeeds with the directory holding only `.gitkeep`.

### Step 3: Home app bar, hero, quick actions

Files:
- `lib/home_screen.dart`
- `lib/premium_sheet.dart` (`PremiumAction` only)
- `lib/mr_card.dart` (`_empty` only)
- `lib/recordings_screen.dart` (one param)

Changes:
1. `home_screen.dart:1170-1182` AppBar:
   - Set `title: const AppLogo()` and `centerTitle: false`.
   - Keep `PremiumAction(enabled: true)` first.
   - List `IconButton` icon: `Icons.library_music` becomes `Icons.queue_music_rounded`. Keep the tooltips `'노래를 끝낸 뒤 열 수 있어요'` and `'녹음 목록'` and the null `onPressed` while running.
2. `premium_sheet.dart:415-420` `_button`, which currently is `IconButton(icon: Icon(Icons.workspace_premium_rounded), color: kPremium, tooltip: tooltip, onPressed: …)`:
   - Replace it with `Tooltip(message: tooltip, child: OutlinedButton.icon(icon: Icon(Icons.workspace_premium_outlined, size: 18), label: Text('프리미엄'), style: OutlinedButton.styleFrom(foregroundColor: kPremium, backgroundColor: kPremiumTint, side: BorderSide(color: kPremium @45%), shape: StadiumBorder(), minimumSize: Size(48, 36), padding: h12), onPressed: …))`.
   - `_TrialActionState.build` (450-469): same pill, label `'$minutes분'` (NOT '프리미엄': `premium_styles_test.dart:128`), tooltip unchanged `'프리미엄 · $minutes분 남음'`.
   - Add `SizedBox(width: 4)` before the list icon in the AppBar actions.
3. `home_screen.dart:2126-2216` `_StageHeader`:
   - Add a param `bool again` = (`_status == '정지됨' || _status == '멈춤'`), passed at 1203-1204.
   - Height 180. Layout is a `Stack`:
     - right-aligned `MockupImage(name: 'hero_mic.webp', width: 200, height: 170, fit: BoxFit.cover, fallback: heroFallback())`;
     - a left `Positioned(left: 20, right: 150, bottom: 16)` Column with:
       - eyebrow row: 6 dp dot `kNeonA` + `status == '대기 중' ? '마이크 대기 중' : status` (bodySmall, `#C9A8FF`);
       - title `again ? '다시 불러 볼까요?' : '노래할 준비 됐나요?'` (headlineSmall w800);
       - subtitle `'이어폰을 연결하고 시작하세요.'` + (`MrController.available` ? `'\n아래 MR 넣기로 반주를 고르세요.'` : '') (bodyMedium `onSurfaceVariant`).
   - Drop the grey photo and the meter from the idle hero. `_LevelMeter` is still used by `_LiveStage`.
   - Mark the title with `Semantics(header: true)`.
4. Quick actions. `mr_card.dart:128-147` `_empty` currently returns a Column with a hint, a `FilledButton.tonalIcon(key: Key('mrAdd'), icon: queue_music, label: 'MR 넣기')` and a note.
   - Give `_MrCard` (`mr_card.dart:7-10`) a new optional `final Widget? sideAction;`.
   - In build (79-111), when `_c.loaded == null && !_c.importing && !_c.loading`, return NO Card: `Padding(h16, Row([Expanded(FilledButton.tonalIcon(key: Key('mrAdd'), icon: Icon(Icons.music_note_rounded), label: Text('MR 넣기'), onPressed: _c.canChange ? _openSheet : null)), if (sideAction != null) ...[SizedBox(12), Expanded(sideAction!)]]))`, wrapped in `KeyedSubtree(key: Key('mrCard'))` so `mr_test.dart:763` still finds it. Keep `FilledButton.tonalIcon` (a `FilledButton` subtype) for `mr_test.dart:903`.
   - When `!_c.supported` (93), return `sideAction` padded, or `SizedBox.shrink()`. This must NOT carry `Key('mrCard')` (`mr_test.dart:755`).
   - Drop the hint text "반주(MR)를 틀고 같이 부르고…" and keep `'MR 파일은 이 폰 안에만 저장돼요'` under the row only inside the MR sheet (it is already there at `mr_card.dart:278`).
5. Home "파일에 에코 넣기":
   - In `_HomeScreenState` add `bool _fileEchoSupported = false;`. In `initState` (191-200) add `FileEcho.instance.supported.then((v) { if (mounted && v) setState(() => _fileEchoSupported = true); });`.
   - Change `_openRecordings()` (807) to `_openRecordings({bool addEcho = false})` and pass `autoAddEcho: addEcho` to `RecordingsScreen` (822-826).
   - At 1241: `_MrCard(controller: _mr, sideAction: _fileEchoSupported ? FilledButton.tonalIcon(key: const Key('homeFileEcho'), icon: const Icon(Icons.graphic_eq_rounded), label: const Text('파일에 에코 넣기'), onPressed: _running ? null : () => _openRecordings(addEcho: true)) : null)`.
   - `recordings_screen.dart:46-64`: add `this.autoAddEcho = false` / `final bool autoAddEcho;`. At 89-92, inside the `supported.then` after `setState(() => _echoSupported = true)`, add `if (widget.autoAddEcho && !widget.echoRunning) WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _addEcho(); });`.
6. While `!_running`, show the quick-action row above the effects. It is already in that position, because `_MrCard` sits at 1241 before the effects card.

Tests to update:
- `premium_sheet_test.dart:309-312`: `find.widgetWithIcon(IconButton, Icons.workspace_premium_rounded)` becomes `find.descendant(of: find.byTooltip('프리미엄'), matching: find.byType(OutlinedButton))`, read `.onPressed`.
- `premium_sheet_test.dart:315-318`: `Icons.library_music` becomes `Icons.queue_music_rounded`.
- `premium_sheet_test.dart:649`: replace `width <= 48` with `lessThanOrEqualTo(140)`, since the pill is the design.

Tests to add (`test/home_layout_test.dart`):
- idle shows `'노래할 준비 됐나요?'`;
- after start→stop shows `'다시 불러 볼까요?'`.

Test to add (`test/file_echo_test.dart`): `RecordingsScreen(autoAddEcho: true, echoPresets: …)` opens the file picker flow once (reuse that file's mocks for `supported`/`pickUri`).

Acceptance:
- The idle home matches em94 left: logo left, gold pill, hero text and art (or the fallback), and two buttons side by side.
- Tapping "파일에 에코 넣기" lands in the picker. Cancelling leaves the user on 녹음 목록.

### Step 4: Effects section, advanced row, toasts

Files: `lib/home_screen.dart`, `lib/mr_card.dart` (undo label only).

Changes:
1. `home_screen.dart:1242-1351`: replace `Card(margin: h16, child: Padding(fromLTRB(16,14,16,8), …))` with `Padding(fromLTRB(20, 8, 20, 0), …)`. The children stay the same.
   - Line 1249, `Text('효과', style: tt.titleMedium)`, becomes `Row([Text('에코 스타일', style: titleMedium w700), Spacer(), if (!_kPresets.any(_isPresetActive)) Text('직접 조절', style: bodySmall onSurfaceVariant)])`.
   - Wrap spacing: `spacing: 8, runSpacing: 8`.
2. `home_screen.dart:1353-1496`: replace the advanced `Card` with `Padding(h8, Column([Divider(indent: 12, endIndent: 12), ExpansionTile(…)]))`. Keep the `ExpansionTile` and everything inside it exactly, including `title: Text('고급 설정')`, which tests tap.
3. Undo labels. These are copy changes only; the handlers stay the same.
   - `home_screen.dart:722`: `label: '되돌리기'` becomes `label: '실행 취소'`.
   - `mr_card.dart:335`: `child: const Text('되돌리기')` becomes `TextButton.icon(key: Key('mrUndoDelete'), icon: Icon(Icons.undo_rounded, size: 18), label: Text('실행 취소'), onPressed: controller.undoDelete)`.
   - `mr_card.dart:329` text: `'${title} 지웠어요'` becomes `"'$title' 삭제했어요"`.
   - Restyle the MR undo bar container (`mr_card.dart:322-326`) as a rounded floating bar: margin 16, radius 16, `surfaceContainerHighest`.

Tests to update: `design_review_109_test.dart:208,231,236,264`, where `'되돌리기'` becomes `'실행 취소'`.

Acceptance: matches em93 left and right. A trial-end toast shows as a floating rounded bar. "직접 조절" appears after dragging 에코 길이 off a preset.

### Step 5: Live session (live card, deck, record countdown, saved card)

File: `lib/home_screen.dart`.

Changes:
1. `_LiveStage` (2219-2278): render as a `Panel` with margin `fromLTRB(16, 4, 16, 8)` and padding `fromLTRB(16, 12, 16, 12)`. Keep `Key('liveStage')` on the outer widget. Drop `_StageGlow` from it, or keep it clipped inside with radius 24.
   - Add params `AudioOutput output` and `int? latencyMs`, passed from the call at 1190-1196. Keep `latency` as the text.
   - Rows:
     a. `_MicLivePill` restyled as a plain row (no pill box), keeping `Key('micLivePill')` and its Semantics (2360-2370). It shows a lead `Text(recording ? '녹음 중' : '마이크 사용 중')` (12 sp w700; `kRec` with a 6 dp pulsing dot when recording, else `kTune` with `Icons.mic_none_rounded` 14) and `Text(recording ? '이 기기에만 저장됩니다' : '녹음 버튼을 누를 때만 저장됩니다')` in `onSurfaceVariant`.
     b. Device row: icon (`headphones_rounded` wired, `bluetooth_rounded` bluetooth, `speaker_rounded` speaker, `graphic_eq_rounded` other) + `Text(status)` (titleMedium w700). `status` stays `_status`, so `speaker_cap_home_test.dart:155-168` (`'노래하세요 · 스피커'`) keeps passing. Then a `Spacer` and the latency pill: `Container(key: …)` with **the inner `Text(latency!, key: Key('latencyChip'))` unchanged**. The fill or outline is chosen by `latencyMs` grade: <60 `kFastFill` with text `kTune`; <120 outline `kNeutralLine` with lavender text; otherwise `kSlowFill` with text `kPremium`. Use `Icons.timer_outlined` 14 before the text.
     c. `_LevelMeter` (2075) is restyled as a segmented bar: 40 rounded 3×10 dp segments; lit = `level × 40`; colours lerp `kNeonA` to `kNeonB`; unlit = `kTrackOff`. It still reads the `level` notifier.
   - To get `latencyMs` add to `lib/latency.dart:58-63` a public `int? ms(AudioOutput output, double? live, {bool aec = false})` that returns the value `label()` already computes, and have `label()` call it (no string change).
   - Height must stay < 160 (`home_layout_test.dart:145,232`). If it does not, reduce the vertical padding.
2. Route tip (1214-1233): keep the position and the key. Restyle to bodySmall left-aligned with `Icons.info_outline` 14, padding `fromLTRB(20, 0, 20, 8)`.
3. `_ControlDeck` (1613-1730): add a `Widget? header` param. When it is set, render `Column([header, Divider(height: 1, color: kPanelBorder), Row(...)])` inside the same rounded container (1677-1685).
   - At 1509-1519 stop rendering `_PinnedMix` separately and pass it as `header:` to `_ControlDeck` at 1520. `Key('pinnedMix')` stays on `_PinnedMix`.
4. `_PinnedMix` (2524-2602): make the container colour transparent (the deck provides it).
   - In `_mini` (2541-2564), add after the slider `SizedBox(width: 44, child: Text('${(value*100).round()}%', textAlign: end, style: labelLarge w700 #C9A8FF))`.
   - Keep the `SizedBox(height: 48)` (`design_review_109_test.dart:126`).
5. `_RecordButton._body` (1796-1869):
   - While recording, the circle content becomes `Icon(Icons.check_rounded, color: Colors.white, size: 30)` instead of the time column.
   - When `capped`, wrap the 60 dp circle in a 72 dp `Stack` with `CircularProgressIndicator(value: sec / kMrFreeRecordSeconds, strokeWidth: 3, color: kRec, backgroundColor: kRec @20%)`.
   - Semantics (1838-1847) stay unchanged.
6. Deck captions (1695-1702): while `recording`, the caption becomes `ExcludeSemantics(Row(mainAxisSize: min, [Text(_m(sec), style: w800 kRec 15sp), if (capped) ...[SizedBox(width: 4), Text('/ ${_m(kMrFreeRecordSeconds)}', style: w600 onSurface 15sp)]]))` and the sub becomes `capped ? '$left초 남음' : null` (`kRec`, 12 sp).
   - This needs `sec` and `capped` in the deck: wrap that column in `ValueListenableBuilder<int>(valueListenable: recSeconds, …)` and call `freeCapped()` there.
   - `mr_test.dart:1163,1179,1191,1206,1237` look for the exact text `'/ 1:00'`, so it MUST be its own `Text`. `home_layout_test.dart:342` looks for `'0:00'`, so the elapsed time is its own `Text`.
   - Make `_m` reachable (it is a static/private helper in `_RecordButtonState`; move it to a file-level `String _m(int s)` if needed).
7. `_StartButton` (1872-1946), running state: the border colour becomes `Color(0xFFB794FF)` (lavender) instead of pink, and the fill stays `surfaceContainerHighest`. Idle keeps the neon gradient.
8. `_SavedCard` (2443-2521): a `Panel` with margin `fromLTRB(16, 8, 16, 4)`. Keep `Key('savedCard')`. Lay it out as a Column:
   - header Row: `Icon(check_circle_outline_rounded, kTune)` + `Text(title)` (same string) + `Spacer` + `if (path != null) IconButton(icon: Icon(Icons.ios_share_rounded), tooltip: '공유', onPressed: onShare)` + `if (!running) IconButton(Icons.queue_music_rounded, tooltip: '녹음 목록')` + close `IconButton(tooltip: '닫기')`;
   - the body text (same switch);
   - `if (take.reason == kMrFreeCapReason && !Premium.entitled) TextButton.icon(key: Key('savedPremiumLink'), icon: Icon(Icons.workspace_premium_outlined, color: kPremium), label: Text('프리미엄으로 더 길게 녹음하기', style: TextStyle(color: kPremium, fontWeight: w700)), onPressed: onPremium)`. Add `final VoidCallback onPremium;`, passed at 1501-1508 as `() => requirePremium(context, 'mr_rec')`, the same call as `_mrFreeCapNotice` at 856.

Tests to update:
- `home_layout_test.dart:138`: `find.text('마이크 사용 중 · 녹음 버튼을 누를 때만 저장')` becomes `find.text('마이크 사용 중')` plus `find.text('녹음 버튼을 누를 때만 저장됩니다')`.
- `home_layout_test.dart:343`: `find.text('눌러서 저장')` becomes `find.byIcon(Icons.check_rounded)`.
- `home_layout_test.dart:347`: becomes `find.text('녹음 중')` plus `find.text('이 기기에만 저장됩니다')`.
- `home_layout_test.dart:365`: `find.widgetWithText(FilledButton, '공유')` becomes `find.byTooltip('공유')`.
- Check `home_layout_test.dart:636,644` and adjust `find.text('공유')` to `find.byTooltip('공유')` where needed.

Test to add (`mr_test.dart`, in the cap group near 1163): `'15초 남음'` is shown at 45 s, and `Key('savedPremiumLink')` is present after a `mr_free_cap` stop for a free user and absent for an entitled one.

Acceptance: running/recording screens match em91 and em94 right / em97. The banner is unchanged below the deck.

### Step 6: MR player card and MR sheet

File: `lib/mr_card.dart`.

Changes:
1. Build (79-111), loaded/importing/loading states: replace `Card` with `Panel` (margin `fromLTRB(16,0,16,12)`, keep `Key('mrCard')`). Remove `Text('MR', …)` (94).
2. `_player` (149-225):
   - Header Row:
     - 52 dp rounded-14 cover tile (`kCoverGradient`, `Icons.album_rounded` white 28, `ExcludeSemantics`);
     - Column(`Text('MR 반주', bodySmall #C9A8FF)`, `Text(title, key: Key('mrTitle'), titleMedium w700)`);
     - `IconButton.filled(key: Key('mrPlay'), style: bg #E6D6FF, fg #2A1E4A, 48 dp, …)` with the same icons and tooltips;
     - `IconButton(key: Key('mrClose'))` as it is now.
   - Keep `mrBroken` and `mrStartHint` texts as they are.
   - Seek: replace the `_SliderTile(label: '재생 위치', …)` (198-214) with `Semantics(label: '재생 위치', value: '${formatMmSs(pos)} / ${formatMmSs(dur)}', child: SizedBox(height: 48, child: Slider(...same args...)))` + `Row([Text(formatMmSs(pos), w700 #C9A8FF), Spacer(), Text(formatMmSs(dur), onSurfaceVariant)])`.
   - The `MR 볼륨` `_SliderTile` (215-223) stays and is restyled by step 1.
   - Move `mrFreeCapNote` to the bottom after a `Divider`: `Row([Icon(Icons.schedule_rounded, 18, kPremium), SizedBox(8), Text(kMrFreeCapNote, key: Key('mrFreeCapNote'), style: bodyMedium kPremium)])`. Same condition `!Premium.entitled`.
3. `_MrSheet` build (249-315):
   - Header Row: `Text('MR 넣기', headlineSmall w800)` + `SheetCloseButton()`.
   - Wrap the two source `ListTile`s (keys `mrPickFile` and `mrPickDevice`, at 265-276) in a `Panel(padding: zero)` with a `Divider(indent: 16, endIndent: 16)` between them. Use leading `Icons.folder_open_outlined` / `Icons.music_note_rounded` in `#C9A8FF` and trailing `Icons.chevron_right_rounded`.
   - Make the "최근 MR" title `titleMedium` w700.
4. `_row` (365-392):
   - `leading`: a 48 dp rounded-12 tile with a gradient from 4 presets indexed by `items.indexOf(it) % 4`: `kCoverGradient`, `[#6C8EE0, #4A5BA8]`, `[#F08A7A, #B5577A]`, `[#3FB5A8, #3A6A9E]`. It shows `Icons.music_note_rounded` white, or `Icons.check_rounded` when `isLoaded`.
   - `subtitle`: unchanged.
   - Add `trailing: isLoaded ? null : PopupMenuButton<int>(key: ValueKey('mrMore:${it.file}'), tooltip: '더 보기', icon: Icon(Icons.more_vert_rounded), itemBuilder: (_) => [PopupMenuItem(value: 0, child: Row([Icon(Icons.delete_outline_rounded, color: cs.error), SizedBox(12), Text('삭제', style: TextStyle(color: cs.error))]))], onSelected: (_) => _confirmDelete(context, it))`.
   - Keep `onLongPress`, `Dismissible` and its keys as they are.

Test to add (`mr_test.dart`, near 806-810): tap `ValueKey('mrMore:<file>')`, tap `'삭제'`, tap `Key('mrDeleteConfirm')`, and expect `Key('mrUndoBar')`.

Acceptance: matches em91 (MR card) and em95, except for the waveform substitute.

### Step 7: Premium sheet, pitch score sheet, file echo sheet

Files:
- `lib/premium_sheet.dart`
- `lib/home_screen.dart` (`PitchScoreSheet`)
- `lib/file_echo.dart` (`FileEchoSheet`)

Changes:
1. `PremiumSheet.build` (186-249):
   - Background: the sheet theme colour plus a top `RadialGradient` (`#5A2E4E` @60% to transparent) behind the first 220 dp.
   - Hero: replace `const _MicWave()` (200) with a `Stack(alignment: center)` of a gold waveform (reuse `_MicWave._wave` bars in `kPremium` @25-60%, no centre mic) and `MockupImage(name: 'premium_crown.webp', width: 128, height: 112, fallback: crownFallback(96))`. When `_headline != null` (a contextual open), use the compact layout of em92 right: a Row with the title column on the left and an 88 dp crown on the right.
   - Title at 204: `'프리미엄'` becomes `'에코마이크 프리미엄'` (headlineSmall w800). Keep `Key('premiumHeadline')` text and logic.
   - Perks (`for … _Perk`) go inside a `Panel`.
   - `_Perk` (371-393): add an `IconData icon` param and give each row `Key('premiumPerk')`. Map the icons by the existing strings: `'광고가 모두 사라져요'` → `Icons.block_rounded`; `'에코 스타일 3가지 추가'` → `Icons.waves_rounded`; `'에코 음색 조절'` → `Icons.tune_rounded`; the MR perk → `Icons.mic_external_on_outlined`. Icon colour `#C9A8FF`. Keep the perk strings unchanged.
   - Replace the close `IconButton` (236-245) with `SheetCloseButton`.
2. `_actions` (251-350):
   - The buy `FilledButton` (288-307) becomes `GradientButton(colors: kPremiumGradient, foreground: kPremiumOn, icon: Icons.workspace_premium_rounded, …)`, with the same label logic and loading child (extend `GradientButton` with an optional `child` override). It must remain the only `FilledButton` in the sheet (`premium_sheet_test.dart:117`).
   - Order: buy → watch block → restore. Move the `TextButton('구매 복원')` (309-312) after the `ListenableBuilder` (314-348) and underline it.
   - Watch button (324-331): keep an `OutlinedButton.icon`. Style: background `kWatchFill`, side `kNeonA` @50%, icon `Icons.movie_outlined`, label `'광고 보고 15분 체험하기'`. Keep `Key('trialNote')` and its texts.
   - Keep the error/pending texts and the retry button as they are.
3. `PitchScoreSheet` (2604-2686):
   - Add `SheetCloseButton` at the top right.
   - Title `'이번 노래 점수'` (titleLarge w800).
   - Ring: 200 dp `CustomPaint` arc, track `kTrackOff`, sweep `SweepGradient(kNeonA → kNeonB)` with value `score.total / 100`, 10 dp stroke, a 60° gap at the bottom. Centre: `Row(baseline, [Text('${score.total}', key: Key('pitchScoreTotal'), displayLarge w800), Text('점', titleMedium)])`. The text data must stay the bare number (`pitch_score_home_test.dart:116`).
   - New best: `Row([Icon(Icons.emoji_events_outlined, kPremium), Text('최고 기록이에요!', key: Key('pitchScoreNewBest'), kPremium w700)])`.
   - `'최고 점수 $best'` stays as it is (`pitch_score_home_test.dart:121,156`).
   - Bars: for 음정 and 안정감, a label/value Row (keep the texts `'음정'`, `'안정감'` and the bare `'${value}'` text, `pitch_score_home_test.dart:267-269`) + `LinearProgressIndicator(value: v/100, minHeight: 8, borderRadius: 4, color: kNeonA / kTune)`.
   - `Divider`, then the `음역` and `노래한 시간` rows as they are (string formats unchanged; tests use `'도 · C4'`).
   - `확인`: `GradientButton(label: '확인')`.
   - The confetti `Stack` stays.
4. `FileEchoSheet.build` (380-458):
   - Header: `Text('파일에 에코 넣기', headlineSmall w800)` + `SheetCloseButton`.
   - File card `Panel`:
     - Row(`Icons.audio_file_outlined` #C9A8FF, name w700, Spacer, `fileEchoClock(dur)`);
     - the range bar described in "Judgment calls" (only when `dur != null`), with the covered fraction `min(max*1000, dur)/dur`;
     - the times Row `00:00`, `fileEchoClock(min(max*1000,dur))` (w700 #C9A8FF), and `fileEchoClock(dur)`.
     - Keep `textContaining('3:00')` passing (`file_echo_test.dart:284`): the full duration is still shown via `fileEchoClock`.
   - `Text('에코 스타일', titleMedium w700)` above the chips.
   - Copy block: when not entitled, `Text('무료로 처음 1분에 에코를 넣을 수 있어요.', w700)` + `Text('프리미엄은 최대 10분까지 지원합니다.', muted)`. This replaces `'무료는 처음 1분까지 만들 수 있어요.'`; no test pins that string (`grep` before editing to confirm). The entitled `'처음 ${max ~/ 60}분까지 만들어요.'` stays.
   - Buttons: `'처음 1분만 만들기'` and `'만들기'` become `GradientButton` (still a `FilledButton`). `'프리미엄으로 전체 만들기'` stays an `OutlinedButton.icon` with `backgroundColor: kPremiumTint`, side `kPremium` @45%, and the `workspace_premium_outlined` icon.

Tests to update (`premium_sheet_test.dart`):
- `:126`: `find.text('프리미엄')` becomes `find.text('에코마이크 프리미엄')`.
- `:323, :546, :574`: `'광고 보고 15분 써 보기'` becomes `'광고 보고 15분 체험하기'`.
- `:437, :447`: `find.byIcon(Icons.check_circle_rounded)` becomes `find.byKey(const Key('premiumPerk'))`, with the same counts 3 and 4.

Acceptance: matches em92 left (crown or fallback, perk card, gold buy, watch, restore) and em96 (score ring, file echo sheet with the range bar). With the asset files absent, the fallbacks render and no exception is logged.

## Out of scope

Recordings list redesign, latency comparison panel, new perks, waveform extraction, removing `header_mic.jpg`, and any change in `lib/ads.dart`, `lib/premium.dart`, `lib/purchases.dart`, `lib/mr.dart`, `lib/audio_engine.dart`, `android/`, `ios/`.
