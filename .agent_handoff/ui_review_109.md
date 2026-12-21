# EchoMic 1.0.9 — UI/UX review (ui-ux-pro-max + usability lens)

Build: `flutter build apk --debug` at HEAD 24105b0. Tested on play35b (emulator-5556), 1080x2400.
Screenshots are in `ui_shots_109/`, downscaled to 720 px.
The score sheet could not be reached because the emulator mic is silent. It and the other states the emulator could not show were reviewed from `lib/home_screen.dart`, `lib/premium_sheet.dart` and `lib/recording_share.dart`.

ui-ux-pro-max inputs:
- Product "Music streaming / entertainment" maps to style **Dark Mode (OLED), vibrant accents, minimal glow, high readability**. Avoid "cluttered layout" and "poor audio player UX".
- Type pairing: Righteous/Poppins, with Korean fallback **Noto Sans KR** ("Korean Modern").
- Rules applied from the UX DB: touch target ≥48dp; clear disabled states; success feedback; haptics on confirmation; skippable onboarding.
- Pro-rules checklist items applied: one icon family with filled/outline discipline; semantic tokens; icon contrast ≥3:1; reduced motion; largest font scale.
- The DB had **no match** for "paywall" or for the Flutter "bottom sheet / slider" stack. Advice on those two is general practice, not DB-backed.

---

## 1. Findings, ranked by impact on first-session retention (R) and premium conversion (C)

| # | Shot | Problem | Fix (widget / file) |
|---|------|---------|---------------------|
| 1 | `02_home_idle`, `08_running` | **The working area is a thin strip.** The deck, the 24dp gap and the banner take about a third of the screen. The 150dp stage photo shows "대기 중". While running, the red mic banner and the empty pitch panel push the effects down until only the chips are visible. The volume and 에코 음색 sliders, i.e. the things users tweak while singing, are off-screen. (R) | `_StageHeader`: shrink to 72–88dp while running and use the photo only when idle. Merge `_MicLiveBanner` into the stage header as a red "● 마이크 사용 중" pill instead of a full-width 64dp bar. Hide the pitch panel until the first voiced frame. Pin a compact "볼륨 + 에코" mini-row above `_ControlDeck` while running. |
| 2 | `03_home_locked_tone`, `08_running` | **Locked premium items look broken, not desirable.** Locked chips are normal chips with a small `lock_outline` and an odd gap. The locked 에코 음색 slider is grey "밝게", which reads as disabled or buggy, with no "프리미엄" label. The **same lock glyph** is used on the 오토튠 latch badge, so users learn "lock = paid" and then see it on a free control. (C) | New `PremiumChip` in `home_screen.dart`: a gold `workspace_premium` crown (16dp) plus a gold outline, no lock. The locked slider becomes `LockedSlider`: the track is visible at 40% with a trailing "프리미엄" pill and a tap-to-preview. Change the latch badge icon to `push_pin` / `push_pin_outlined` ("고정"). |
| 3 | `06_premium_sheet` | **The paywall is generic and has a dead end.** It never names or plays the style the user tapped; `feature` is used only for analytics. The perk list ends with "곧 추가돼요", a promise rather than value. On a store error, 구매하기 is disabled with no retry. The sheet refuses to open while the mic is on, which is exactly when the user is hearing the effect (snackbar "마이크를 끈 뒤에…"). (C) | `PremiumSheet`: add a header line driven by `feature`, e.g. "**빈티지** 스타일은 프리미엄이에요". Add a 5 s ▶ before/after sample (bundled asset) at the top. Move the "곧 추가돼요" row to a small footnote. In the error state, show a "다시 시도" TextButton that calls `Purchases.init()` again. Allow the sheet while running: pause the engine on open and resume on close, instead of refusing in `requirePremium`. |
| 4 | `07_trial_speaker_cap`, `08_running` | **The trial runs out against a speaker cap.** "45% (스피커 모드 최대 35%)" shows in purple even while idle. Premium styles are capped on the speaker, which is how most first sessions are heard, so the trial undersells them. The trial chip "14분 남음" crowds the centered title. (C) | Show the cap note only while running and in a neutral `onSurfaceVariant`, not in the accent color. On the first premium-style selection on speaker, show one inline tip "이어폰이면 효과가 더 진해요". Move the trial countdown into the `PremiumAction` as a pill badge (gold, "14분") and left-align the title, or drop it while the trial runs. |
| 5 | `08_running`, `01_firstrun_guide` | **Speaker/earphone advice is repeated four times.** The first-run dialog says it. The status line reads "스피커 모드 · 실행 중 · 지연 약 148ms", which is technical. The earphone tip row says it. A snackbar says it again. The first-run dialog is a text-heavy `AlertDialog` that points to YouTube/Melon for MR. (R) | Status line: "노래하세요 · 스피커" (keep the latency only under 고급 설정). Keep **one** channel: the inline tip row. Drop the `_showRouteHint` snackbar and the headset snackbar. Turn the first-run dialog into a skippable single coach mark on the start button ("눌러서 시작 → 노래 → 녹음"). Replace the YouTube/Melon text with the MR import entry (section 3). |
| 6 | `08_running` | **The pitch panel is empty with no prompt.** It shows "–" and a flat line, which looks broken. (R) | `PitchPanel` idle state: "노래해 보세요 🎤 음정이 여기에 보여요" with a breathing dot. Respect `MediaQuery.disableAnimations`. |
| 7 | `09_recording` | **Two identical stop squares** while recording: record-stop (60dp) and session-stop (84dp). Users stop the whole session by mistake and lose the take. (R) | `_RecordButton` while recording: red filled circle with an elapsed-time label "0:12", plus a stop ring. `_StartButton` while running: keep the square, but label it "끝내기". Add `HapticFeedback.mediumImpact` on record start/stop. |
| 8 | `10_rec_saved`, `11_recordings_list`, `12_rec_menu` | **The payoff, the saved song, is weak.** Saving only shows a snackbar with a small 공유 action, placed over the ad, and the snackbar follows the user across screens. In the list, share is buried in an overflow menu, there's no duration and no waveform, and the screen below one row is empty. Shared text is a bare `.wav`. (R, virality) | After saving: a bottom card "녹음 저장됨 · 0:42" with ▶ 듣기 / 공유 / 목록 (`home_screen.dart`, replacing the `SnackBar`). `recordings_screen.dart`: show duration in the subtitle, an inline `share` IconButton (48dp), and the newest item highlighted. Empty state: an illustration plus a "노래 시작하기" button. `recording_share.dart`: export m4a/AAC and name it "에코마이크_12월21일.m4a". |
| 9 | `04_advanced_eq`, `05_advanced_toggles` | **Advanced settings copy and density.** 하울링 억제 is ON by default, but its subtitle says "삐 소리가 나면 켜세요". Five full-width EQ sliders. The daily reminder toggle is mixed in with the audio DSP settings. (R, trust) | Subtitle: "스피커에서 삐 소리를 줄여 줘요 (권장)". Put the EQ behind an "EQ" sub-tile with presets (기본/선명/따뜻) and the sliders inside. Move 다음 날 알림 to an app-bar "설정" or the end of the list under an "앱" header. |
| 10 | (code) `PitchScoreSheet` | **The score sheet has no celebration.** It shows plain rows and a 확인 button, with no share and no "sing again". It is the natural peak moment, so a good place for both the share loop and the premium upsell. (R, C) | See section 4. |
| 11 | `02_home_idle` | The app-bar actions (premium, recordings) are icon-only with tooltips. The premium icon at 60% alpha reads as disabled. | Give the premium icon a gold tint at full opacity, or a "프리미엄" text pill on first sessions. Give the recordings icon a count badge. |

## 2. Design-system deltas (only where they fix a finding)

**Color tokens** (add to `lib/ui_colors.dart`, keep the existing neon):
- `kPremium` #FFC857 (gold) and `kPremiumOn` #2A1E00. Use them for crowns, premium pills and the trial badge (fixes #2, #4, #11). Gold on #17121F is about 11:1; the icon passes 3:1.
- `kHint` = `onSurfaceVariant` for constraint notes (fixes #4). Reserve the accent `kNeonA` for active state only.
- `kLive` = `kRec` #FF3B5C for the live pill, replacing the Material red #D32F2F banner.
- Use semantic names for the deck colors. Avoid hard-coded `Colors.white70` in `_ControlDeck` captions; use `onSurfaceVariant`.

**Type scale.** Pretendard or Noto Sans KR for Korean:
- display 44/52 bold: score number
- title 20/28 semibold: stage status. Was titleLarge, which wraps at 1.3x font scale.
- body 15/22
- caption 12/16 for deck labels; min contrast 4.5:1.

Test the deck at 1.3x font scale. The labels "누르는 동안" and "시작 후 가능" must not clip.

**Spacing.** Use a 4/8 grid. Card padding 16. Space between cards is 12, not 16–20, to win vertical room (#1). Keep the deck-to-banner gap, but at 16dp.

**Components**
- `PremiumChip`: a ChoiceChip variant with a crown avatar and a gold outline. Selected and owned state shows a normal chip with a small crown.
- `LockedSlider`: the real slider at 40% opacity under a gold "프리미엄 · 들어 보기" pill. Tapping it plays a preview and then opens the sheet.
- `LivePill`: a red dot plus "마이크 사용 중", 28dp, sitting inside the stage header.
- `CompactStage`: 150dp when idle, 80dp when running, using AnimatedSize (instant if reduced motion).
- `ResultCard`: a bottom card used for both "saved" and "score". Media row: ▶ / 공유 / 다시. All targets are 48dp.

## 3. MR import UX (mockup, same visual language)

**Entry (home).** A new card sits above the 효과 card: "🎵 MR 불러오기" with a sub-line "반주를 틀고 같이 노래해요". Once an MR is loaded, it becomes a **now-playing strip** in the same spot: cover thumbnail or note glyph, title in one line with ellipsis, ▶/⏸, and a thin progress bar in the `kNeonA→kNeonB` gradient. While running, the strip docks directly above `_ControlDeck` (40dp high), so the effects stay reachable.

**Import sheet** (`showModalBottomSheet`, 70% height, same `surfaceContainerHigh` + 28dp radius as PremiumSheet):
1. **Recent MR**, at the top: a horizontal list of up to 5 items. Each item is a square tile with a gradient tile, title and duration. Tap = load; long-press = remove. Hidden when empty.
2. **내 폰의 노래**: a MediaStore audio list with search. Each row shows title, artist and duration, plus a ▶ 10 s preview icon. Request the audio permission (READ_MEDIA_AUDIO on Android 13+) only when this tab is opened, with a one-line rationale before the system prompt. If denied, show "권한 없이 파일에서 고르기" with a button to item 3.
3. **파일에서 고르기**: an OutlinedButton that opens the SAF picker (`audio/*`). No permission is needed.
4. **Share-in**: an `ACTION_SEND audio/*` intent filter. "유튜브 뮤직/파일 앱 → 공유 → 에코마이크" opens the app with the MR loaded and a toast "MR을 불러왔어요 · 시작을 누르세요". The start button pulses once.
- Over the free length limit: show a dialog "무료는 앞 N분까지 · 프리미엄은 최대 10분" with two buttons, [앞부분만 쓰기] and [프리미엄 보기], which opens PremiumSheet with `feature='long_mr'`.

**MR volume.** Inside the effect card, put a first slider "반주 볼륨" (0–100%, default 60%) above 볼륨 (voice). Add a toggle "노래할 때 반주 살짝 줄이기" (ducking, default off). On the speaker, show `kHint` text "스피커에서는 반주를 낮추면 하울링이 줄어요".

**States to design:** loading (shimmer row); unsupported file ("이 파일은 열 수 없어요 · mp3/m4a/wav를 골라 주세요" with a retry); MR ends during the session (strip shows "다시 듣기"; the session keeps running).

**Accessibility:** every row is ≥56dp. Each ▶ has the semantics label "미리 듣기: {title}". Durations are read as "3분 12초".

## 4. Score sheet celebration (mockup)

Order of events when the sheet opens:
1. **Haptic `heavyImpact`**.
2. A glow ring (kNeonA→kNeonB sweep gradient) draws around the score over 600ms.
3. The score **counts up** 0→N in display 44 bold.
4. If it's a new best, a gold "🏆 최고 기록!" pill drops in and a light confetti burst in neon + gold plays for 1.2 s.
5. Reduced motion: skip the ring and confetti and show the final number at once.

Below that:
- **4 stat bars**: 음정 / 흔들림 / 음역 / 노래한 시간. Use short labeled bars instead of plain text rows. Give one human line based on the weakest stat, e.g. "흔들림이 적었어요 · 음정만 조금 더!".
- Buttons:
  - **Primary: "다시 부르기"**. Restarts the session with the same preset and MR.
  - **Secondary: "점수 공유"**. Shares a 1080x1350 card with the score, ring, preset name and app name. The card can include the recording if one was made.
  - Tertiary text button "닫기".
- **Upsell slot**, only for non-entitled users after the 2nd score: one row "프리미엄 스타일로 다시 불러 보기 · 빈티지" that opens PremiumSheet with that feature named. No interstitial ad on this sheet.

## 5. Usability check (cognitive load / errors / a11y)

- **Cause hypotheses:**
  - Missing cues: lock vs. latch, an empty pitch panel, and greyed premium items that look disabled.
  - Overload: four route messages and technical status text.
  - Error-prone controls: two identical stop buttons.
  - Weak success feedback: a snackbar-only save and no score celebration.
- **Accessibility minimum:**
  - The latch badge's visible size is 24dp in a 32dp hit area, below 48dp. Fix: wrap it in a 48dp `InkResponse`.
  - Slider value labels need `Semantics(value:)`.
  - The grey locked "밝게" text on #17121F is below 4.5:1.
  - Check the deck captions at 1.3x/2.0x font.
  - Focus is visible with the M3 defaults (OK).
- **Validation plan:**
  - **First-session funnel:** install → first start → first 30 s of singing → first recording → second session (D1). Target: +10% first-recording rate after fixes #1, #5, #7, #8.
  - **Premium funnel:** locked-item tap → sheet view → trial or purchase. A/B test the `PremiumChip`/`LockedSlider` + named sheet against current. Primary metric: sheet→purchase. Guardrail: refund rate.
  - **Error metric:** share of sessions ended within 3 s of a record start, as a proxy for mis-tapped stop (#7).
  - **Hallway test (5 users, speaker only):** tasks "make it sound like a concert hall", "record and send to a friend", "try a premium style". Measure time and errors.
