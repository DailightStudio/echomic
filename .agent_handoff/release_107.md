# echomic 1.0.7 release — handoff to sub (Mac)

Boss asked (12-20) to hand the remaining 1.0.7 work to the sub bot. Code is done on main
(remove-ads IAP A1-A3, pitch display B1-B5, all reviewed, `flutter test` 140 pass).
Plan: `.agent_handoff/plan_iap_pitch.md` (A4 = store setup). Pull first.

## Steps
1. **DONE 12-20: CI run 50583171325 ios+android success on 34352fa.** ~~iOS compile on the Mac~~ (GitHub macOS runners were never acquired 3x):
   `flutter build ios --release --no-codesign`. New native code from B3 (01a4dee):
   `ios/Runner/DspBridge.h/.mm` (`pc_set_monitor`, `pc_last_hz`), `AudioEngine.swift`
   (`setPitchMonitor`, `pitchHz`), `AudioEnginePlugin.swift` (`setPitchMonitor` case, `hz` in level event).
   Fix any compile error (fix commit with `Root cause:`).
2. **Real device check (iPhone)**: pitch panel shows notes while singing (고급 설정 > 음정 표시),
   remove-ads sheet opens from the home AppBar block icon and shows the price once the product is live.
3. **Bump to 1.0.7**: `pubspec.yaml` version `1.0.7+15` (now 1.0.6+14), `store/listing.json`
   `version`, `release_notes` / `ios_whats_new` (new: 음정 표시, 광고 제거 1회 구매).
4. **App Store**: `remove_ads` IAP already created (NON_CONSUMABLE, KRW 3300, KOR) from `store/iap.json`.
   Missing: review screenshot of the remove-ads sheet →
   `python ~/.claude/skills/store-release-ios/scripts/asc.py iap store/listing.json --shot <png>`.
   First IAP must be attached to the 1.0.7 version submission. App Privacy label: add
   "Purchases > Purchase History — Analytics, not linked, no tracking" (web, Playwright).
   Build/upload: `gh workflow run build.yml -f ios_upload=true`, then `asc.py status` / `submit`.
5. **Play**: upload the 1.0.7 AAB (contains BILLING permission) to a track, then create the one-time
   product `remove_ads` KRW 3,300 (play.py has no create-from-scratch command; Console or API
   `monetization.onetimeproducts`). Data safety: add "Financial info > Purchase history (analytics)".
   Play uploads default to draft — promote with `--status completed` (memory b955faea).
6. Review before anything goes out (outward-facing rule), then submit both stores.

Text already updated: `docs/privacy.html`, `store/listing.json` (ad-removal line), `docs/store_listing.md`.

## Added 12-20 (boss approved)
7. **1.0.6 rejected again** — reason read 12-21: Guideline 2.3.10, iOS screenshots show the Android status bar (raw captures are Android). Fix = step 7a.
   Original note:: ASC reviewSubmission 19814b3d (submitted 12-17) is UNRESOLVED_ISSUES,
   version 1.0.6 REJECTED. Previous reason was 2.3.6 age rating advertising (memory b955faea).
   Read the new reason in App Store Connect (vault Chrome 9222, Resolution Center), fix it, and
   carry the fix into the 1.0.7 submission (build 123 is VALID). Tell the boss the reason in one line.

7a. **Screenshot fix (D bot, Windows — needs Malgun fonts)**: in `tools/store_shots.py` add `STATUS_H = 120`
   and crop raw captures from `(0, STATUS_H, 1080, CROP_H)` instead of `(0, 0, ...)`; use `CROP_H - STATUS_H`
   as the source height wherever the aspect is computed (`w = ...`, `h = ...`). Raw 1080x2400: Android status bar
   (clock, wifi, battery) is y 0-~110, app bar starts ~150. Re-run the tool, commit tool + regenerated
   `assets/screenshots/ios69_*.png` and `assets/play/phone_*_v104.png`, push. Sub then uploads iOS screenshots
   (`asc.py screenshots`) and attaches them to 1.0.7.
7b. **IAP review screenshot (D bot, emulator pool)**: on an emulator, open the remove-ads sheet (home AppBar
   block icon) and save a full-screen capture as `store/iap_remove_ads.png` (status bar cropped the same way,
   any price/"구매하기" state is fine). Commit and push. Sub uploads it with `asc.py iap --shot`.
