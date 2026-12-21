# 1.0.9 design review findings (usability + accessibility skills, 12-21)
Screenshots: .agent_handoff/ui_shots_109/after_*.png. MR items verified in code only.

## High
1. MR 60 s free cap not shown in advance. home_screen.dart:728-756, mr_card.dart:133-144, home_screen.dart:1653-1664. Free user records over MR, recording stops at 60 s silently (MR keeps playing); 8 s snackbar easy to miss. File echo sheet already says "무료는 처음 1분까지" (file_echo.dart:425-434). Fix: while MR plays for a non-entitled user, record button shows countdown "0:45 / 1:00"; MR card shows one line "무료 녹음은 60초까지".
2. Snackbar "프리미엄" during singing leads to a dead end. home_screen.dart:751-754, premium_sheet.dart:307,316. With mic on, "광고 보고 15분" is disabled; if store unreachable, only retry works. Fix: in the sheet, offer "노래 끝내고 광고 보기" that ends the session then shows the ad; at minimum re-offer the trial when the session ends.
3. Trial end silently resets settings. home_screen.dart:385-394 (callers 327-331, 926-929, 1003-1016). Echo length/repeat/reverb go back to defaults. Fix: keep free slider values (only reset premium-only style/tone), show snackbar "체험이 끝나 기본 스타일로 돌아왔어요" with a [프리미엄] action.

## Medium
4. Score sheet label "흔들림 92" reads inverted (100 = stable). home_screen.dart:2498, pitch_score.dart:23. Rename to "안정감".
5. Pitch panel has no title. pitch_panel.dart:216-290 (default on home_screen.dart:175). Add title "음정" and idle hint "노래하면 음이 표시돼요".
6. First-run tip says play MR in YouTube/Melon. home_screen.dart:528. When MrController.available, say "아래 MR 넣기로 반주를 고르세요".
7. Slider touch height < 48dp. home_screen.dart:1466-1467 (36dp), main.dart:55 (overlayRadius 18), home_screen.dart:2419 (44dp). Make hit area >= 48dp, keep visual track.
8. MR delete is swipe-only, no confirm/undo. mr_card.dart:308-319. Add undo snackbar and long-press menu delete (TalkBack reachable).
9. "기본값으로 되돌리기" instant, no undo. home_screen.dart:646-656, 1365-1368. Add undo snackbar.

## Low
10. Selected style chip distinguished by color only (fill 1.34:1, border ~2.5:1). premium_widgets.dart:73-76, main.dart:58-64. Show checkmark or bold for selected.
11. Bottom button captions fixed 12sp in FittedBox(scaleDown), shrink back under large text. home_screen.dart:1524-1541. Allow 2-line wrap. (inferred) elapsed time 15sp in 60dp circle (1656-1664) may overflow at large text.
12. Latency chip number only. home_screen.dart:2098-2105, latency.dart:58. Add 빠름/보통/느림 by range.
13. Record button semantics lack elapsed/remaining time. home_screen.dart:1668-1674. Put elapsed (and remaining under MR cap) in Semantics value.
14. Recordings app-bar icon disabled while singing with unchanged tooltip. home_screen.dart:1060-1064. Tooltip "노래를 끝낸 뒤 열 수 있어요".
