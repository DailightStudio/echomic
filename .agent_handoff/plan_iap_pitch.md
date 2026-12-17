# Plan: "Remove ads" IAP (Feature A) + real-time pitch display (Feature B)

Base: main @ df97391, version 1.0.6+14. Line numbers were verified at that commit.
Each numbered step is one coder handoff. Run steps in order within a feature;
A and B are independent of each other.

Test commands used below:
- Dart: `flutter test` (and `flutter analyze`, which CI runs: .github/workflows/build.yml:42)
- C++ offline: `SRC=tune_sim.cpp sh tools/dsp_sim/run.sh` (builds with NDK clang, runs on emulator-5554;
  prints `ALL PASS` / `N FAILED`, exit code 1 on failure). `report()` in tune_sim.cpp takes exactly two
  `double` format args.

---

## Key design decisions (read first)

1. **Single ad gate = `Ads.enabled` in lib/ads.dart.** Every ad path already funnels through ads.dart:
   `Ads.init()` (ads.dart:44), `AdBanner` (ads.dart:72-165, used only at home_screen.dart:954) and
   `StopInterstitial.preload()/maybeShow()` (ads.dart:183, 206; called only at home_screen.dart:137 and
   :545). No other file touches google_mobile_ads. So the entitlement flag lives in ads.dart and those
   three entry points check it; home_screen.dart needs no ad-gating edits.
2. **Entitlement is loaded before `runApp`.** `HomeScreen.initState` calls `StopInterstitial.preload()`
   immediately (home_screen.dart:137), which calls `Ads.init()` (UMP consent form + SDK init). The flag must
   be known before that, so `main()` awaits a SharedPreferences read first (a few ms).
3. **When entitled, `Ads.init()` does nothing** — no UMP consent request/form, no `MobileAds.initialize()`.
4. **No server-side receipt validation.** There is no backend in this repo, the entitlement only hides ads
   (worth USD 2.99), and a patched-APK bypass costs the developer only that user's ad revenue. Client trusts
   the store's `purchased`/`restored` status. Revisit only if a paid feature is ever added.
5. **No automatic revocation.** A failed/offline query must never take away a paid entitlement; refunds of a
   USD 2.99 item are not worth the false-negative risk. Once true, the local flag stays true.
6. **Pitch transport = the existing 50 ms `level` event** (Android AudioEnginePlugin.kt:220-224, iOS
   AudioEnginePlugin.swift:196-198) gets an extra `'hz'` field. This gives 20 Hz updates (100 points per
   5 s graph) with no new channel or timer. The brief said ~30 Hz; 20 Hz is enough for a 5 s graph and
   avoids a second polling loop. If 30 Hz is required later, change both `50`/`0.05` intervals to `33`/`0.033`.
7. **Pitch source = existing `YinDetector` inside `PitchCorrector`** (pitch_corrector.h:33-178). Today it
   analyzes only while the autotune pad is held; in bypass (pitch_corrector.h:218-226) it only `push()`es
   samples. Add a "monitor" flag so bypass also runs `analyze()` — but only every 4th hop (~21 ms) to keep
   CPU at ~1/4 of the held-pad cost — and publishes into the existing `lastHz_` atomic
   (pitch_corrector.h:372). Audio output stays bit-exact in bypass. Detection is post-gate/post-comp
   (audio_engine.cpp:247-264, AudioEngine.swift:870-876), so gated silence and the YIN silence floor
   (`kSilence`, pitch_corrector.h:167) already yield "unvoiced" -> hz 0.
8. **Monitor is on only while the pitch panel is shown** (engine running + user toggle on), so it costs
   nothing otherwise.

---

## Feature A — one-time "remove ads" purchase

### A1. Entitlement flag + ad gate in ads.dart (no store plugin yet)

Files: `lib/ads.dart`, `lib/main.dart`, new `test/ads_gate_test.dart`.

1. In class `Ads` (lib/ads.dart:14) add:
   ```dart
   static const _removedKey = 'adsRemoved';
   /// True once the user owns `remove_ads`. Listened to by AdBanner.
   static final ValueNotifier<bool> removed = ValueNotifier(false);
   static bool get enabled => !removed.value;
   /// Call in main() before runApp.
   static Future<void> loadEntitlement() async { ...prefs.getBool(_removedKey) ?? false... }
   /// Called by Purchases on purchased/restored. Persists, flips [removed],
   /// and disposes any preloaded interstitial.
   static Future<void> grantRemoveAds() async { ... StopInterstitial._discard(); }
   ```
   Wrap prefs access in try/catch like analytics.dart:53-61 (never throw).
2. `Ads.init()` (ads.dart:44): `static Future<void> init() => enabled ? (_ready ??= _init()) : Future.value();`
   (Do not set `_ready` when disabled.)
3. `_AdBannerState`:
   - `_load` (ads.dart:101): after `await Ads.init();` return if `!Ads.enabled`.
   - `_request` / `_retryWhenVisible`: return early if `!Ads.enabled`.
   - `build` (ads.dart:154): wrap in `ValueListenableBuilder<bool>(valueListenable: Ads.removed, ...)`;
     when removed return `const SizedBox.shrink()`. Also in `initState` add a listener on `Ads.removed`
     that, when it becomes true, cancels `_retry`, disposes `_ad`, sets `_ad = null` (remove listener in
     `dispose`, ads.dart:145-150).
4. `StopInterstitial`:
   - `preload()` (ads.dart:183): first line `if (!Ads.enabled) return;`.
   - `maybeShow()` (ads.dart:206): first line `if (!Ads.enabled) return false;` (before the session
     counter increment). Return value feeds `adShown` in home_screen.dart:545 — false is correct.
   - add `static void _discard() { _ad?.dispose(); _ad = null; }` used by `grantRemoveAds`.
   - In `onAdLoaded` (ads.dart:~193) dispose immediately if `!Ads.enabled` (purchase landed mid-load).
5. `lib/main.dart:10-11`: after `await Analytics.init();` add `await Ads.loadEntitlement();` (import ads.dart).
6. Test `test/ads_gate_test.dart` (use `SharedPreferences.setMockInitialValues`):
   - default -> `Ads.enabled == true`;
   - `setMockInitialValues({'adsRemoved': true})` + `loadEntitlement()` -> `enabled == false`;
   - `grantRemoveAds()` persists `adsRemoved == true` and flips `removed.value`;
   - `StopInterstitial.maybeShow(Duration(minutes: 5))` returns false and does NOT increment `adSessions`
     when removed.
   - Widget test: pump `AdBanner` with `Ads.removed.value = true` -> finds no `AdWidget`, size 0.
   (Reset `Ads.removed.value = false` in `tearDown`.)

Run: `flutter test test/ads_gate_test.dart`, `flutter analyze`.

### A2. Purchase service (`lib/purchases.dart`) + analytics events

Files: `pubspec.yaml`, new `lib/purchases.dart`, `lib/analytics.dart`, `lib/main.dart`,
new `test/purchases_test.dart`.

1. `flutter pub add in_app_purchase` (official plugin; take the current version it resolves). iOS has no
   Podfile in git (`ios/Podfile` absent) — confirm the iOS CI build (`flutter build ios --no-codesign`,
   build.yml:60) still passes; if the plugin needs SPM/CocoaPods setup follow the error it prints.
2. `lib/analytics.dart` — add after `adInterstitialShown` (analytics.dart:129):
   ```dart
   static void iapShown() => _log('iap_shown', {});
   static void iapStart() => _log('iap_start', {});
   static void iapSuccess() => _log('iap_success', {});
   static void iapCancel() => _log('iap_cancel', {});
   static void iapFail(String code) => _log('iap_fail', {'error_code': code});
   /// [result]: 'restored' | 'none' | 'error'; [trigger]: 'button' | 'launch'.
   static void iapRestore(String result, String trigger) =>
       _log('iap_restore', {'restore_result': result, 'restore_trigger': trigger});
   ```
3. `lib/purchases.dart`, class `Purchases` (static, like `Ads`):
   - `static const productId = 'remove_ads';`
   - `enum StoreState { loading, unavailable, ready, pending, busy }` and
     `static final ValueNotifier<StoreState> state`, `static ProductDetails? product` (for localized `price`).
   - `static Future<void> init()` — idempotent. Subscribe ONCE to `InAppPurchase.instance.purchaseStream`
     (must be at app start so unfinished/pending transactions are delivered), then `isAvailable()`;
     if false -> `state = unavailable`, return. Else `queryProductDetails({productId})`; missing product ->
     `unavailable`; else `ready`. Wrap everything in try/catch -> `unavailable`. Never throws.
   - Launch re-verify: if `Ads.enabled` and Android (`Platform.isAndroid`), call
     `InAppPurchase.instance.restorePurchases()` silently (Play Billing query, no UI). On iOS do NOT
     auto-restore on launch: StoreKit restore can show an Apple ID sign-in prompt; the persisted flag +
     the Restore button cover iOS. (Unverified against the current plugin's StoreKit 2 path — coder:
     check the plugin README; if it states iOS restore is silent, enabling it on iOS too is fine.)
   - `static Future<void> buy()` — `Analytics.iapStart()`, `state = busy`,
     `buyNonConsumable(purchaseParam: PurchaseParam(productDetails: product!))`. Catch -> `iapFail`.
   - `static Future<String> restore()` — `state = busy`, `await restorePurchases()`, then wait up to 5 s for
     a `restored` update for `productId`; returns 'restored' | 'none' | 'error' and logs
     `iapRestore(result, 'button')`. Launch restore logs with trigger 'launch' only when restored.
   - `@visibleForTesting static Future<void> handle(PurchaseDetails p, {Future<void> Function(PurchaseDetails)? complete})`
     with the per-update logic, used by the stream listener:
     - ignore other product ids (but still complete them);
     - `pending` -> `state = pending`;
     - `purchased` -> `Ads.grantRemoveAds()`, `iapSuccess()`;
     - `restored` -> `Ads.grantRemoveAds()`, signal the restore waiter;
     - `canceled` -> `iapCancel()`; `error` -> `iapFail(p.error?.code ?? 'unknown')`;
     - always: `if (p.pendingCompletePurchase) await complete(p)` (default
       `InAppPurchase.instance.completePurchase`). On Android an unacknowledged purchase is auto-refunded
       after 3 days, so this must run for purchased AND restored.
     - after any terminal status -> `state = ready` (or stays `pending`).
4. `lib/main.dart`: after `Ads.loadEntitlement()` call `Purchases.init();` (not awaited — store query must
   not delay first frame).
5. Test `test/purchases_test.dart` (construct `PurchaseDetails(productID:, verificationData:
   PurchaseVerificationData(localVerificationData: '', serverVerificationData: '', source: ''),
   transactionDate: null, status:)`; set `pendingCompletePurchase = true`; capture events via
   `Analytics.logTap`):
   - purchased -> `Ads.enabled == false`, `iap_success` logged, complete called once;
   - restored -> entitled, complete called;
   - canceled -> still enabled, `iap_cancel`; error -> `iap_fail` with code;
   - pending -> state pending, not entitled, complete not called unless flag set;
   - other product id -> not entitled.

Run: `flutter test`, `flutter analyze`.

### A3. UI entry point + purchase sheet

Files: new `lib/remove_ads_sheet.dart`, `lib/home_screen.dart`, new `test/remove_ads_sheet_test.dart`.

1. Entry point — AppBar actions (home_screen.dart:685-694), which today holds only the recordings
   `IconButton` (disabled while `_running`, same rule here). Insert BEFORE it:
   ```dart
   ValueListenableBuilder<bool>(
     valueListenable: Ads.removed,
     builder: (context, removed, _) => removed ? const SizedBox.shrink() : IconButton(
       icon: const Icon(Icons.block), tooltip: '광고 제거',
       onPressed: _running ? null : () => showRemoveAdsSheet(context)),
   ),
   ```
   Reason for the AppBar: it is the only global-action area in the existing UI; the bottom area is the
   control deck + banner and the scroll body is effect settings.
2. `lib/remove_ads_sheet.dart`: `Future<void> showRemoveAdsSheet(BuildContext context)` ->
   `showModalBottomSheet` with a `RemoveAdsSheet` widget. On open: `Analytics.iapShown()`.
   Content (Korean, match the app's tone):
   - title `광고 제거`; body `배너와 전면 광고가 모두 사라집니다. 한 번만 결제하면 계속 적용됩니다.`
   - primary `FilledButton`: `'${Purchases.product!.price}에 광고 제거'` -> `Purchases.buy()`.
   - `TextButton('구매 복원')` -> `Purchases.restore()`; snackbar: restored `광고 제거를 복원했습니다.`,
     none `복원할 구매가 없습니다.`, error `스토어에 연결하지 못했습니다.`
   - Listen to `Purchases.state`: `loading` -> spinner; `unavailable` -> text
     `지금은 스토어에 연결할 수 없어요. 잠시 후 다시 시도해 주세요.` and both buttons disabled
     (Restore stays enabled if `isAvailable` was true but only the product query failed — simplest:
     disable both on unavailable); `pending` -> `결제 대기 중입니다. 완료되면 자동으로 적용됩니다.`;
     `busy` -> buttons disabled with spinner.
   - Listen to `Ads.removed`: when it becomes true, pop the sheet and show snackbar `광고가 제거되었습니다.`
3. Test `test/remove_ads_sheet_test.dart`: pump `RemoveAdsSheet` with `Purchases.state.value` set to each
   state (no plugin calls — the widget only reads notifiers/`product`; allow `product == null` to render
   the unavailable UI) and assert texts/button enabled state. Also assert the AppBar icon disappears when
   `Ads.removed.value = true` (pump `HomeScreen` only if it pumps without platform channels; otherwise
   skip this assertion and verify manually).

Run: `flutter test`, `flutter analyze`. Manual: Android internal-testing track with a license tester
account (buy, cancel, restore after reinstall, banner gone without restart); iOS sandbox tester on a device
(buy, restore after delete/reinstall).

### A4. Store setup + listing/privacy text (non-code, plus doc edits)

No app code. Doc files: `docs/privacy.html`, `store/listing.json`, `docs/store_listing.md`.

1. **Play Console**: payments profile / merchant account must be linked (required to sell anything; the
   app is free today, so likely not yet set up — unverified, check Console > Setup > Payments profile).
   Monetize > Products > In-app products > create `remove_ads`, one-time, KRW 3,300 / USD 2.99 (let Play
   convert other countries), activate. The product only becomes queryable after an AAB containing the
   BILLING permission (merged in by the plugin) is uploaded to any track. Add license testers.
2. **App Store Connect**:
   - **Paid Apps Agreement is required** for any IAP, even in a free app; a free-only account has just the
     Free Apps agreement. Business > Agreements: accept Paid Apps, complete banking + tax forms (Korean
     tax info included). Repo cannot show the account state — treat as needed unless the owner confirms
     it is already active.
   - Monetization > In-App Purchases > Non-Consumable, Product ID `remove_ads`, price tier KRW 3,300 /
     USD 2.99, Korean + English display name/description, review screenshot (the sheet from A3), review
     note.
   - The **first IAP must be attached to and submitted with a new app version** (1.0.7). Add the review
     note: "Remove Ads is a one-time non-consumable; Restore Purchases is in the same sheet (top-right
     block icon on the home screen)."
   - App Privacy: firebase_analytics may auto-log purchase events and A2 adds `iap_*` events; add
     "Purchases > Purchase History — Analytics, not linked to user, no tracking" if the owner agrees that
     applies. Age rating unchanged (ads still exist for non-buyers).
3. **Play Data safety**: add "Financial info > Purchase history" (collected, analytics) on the same basis.
4. Text edits:
   - `docs/privacy.html:16`: after the ads sentence add that ads can be removed with a one-time purchase and
     that payment is processed by Google Play / Apple; the app receives no payment details.
   - `store/listing.json` description (line 9) ends with `앱 하단에 Google AdMob 광고가 표시됩니다.` —
     append ` 광고는 한 번 결제로 제거할 수 있습니다.` (The line `구독이나 회원가입 없이 바로 씁니다.` stays true.)
   - `docs/store_listing.md`: record the new data-safety/privacy-label answers.

Verify: owner check of both consoles; `remove_ads` returned by `queryProductDetails` in an internal/
TestFlight build (A3 sheet shows a price instead of the unavailable text).

---

## Feature B — real-time pitch display

### B1. Monitor mode in the shared C++ detector + offline test

Files: `android/app/src/main/cpp/pitch_corrector.h`, `tools/dsp_sim/tune_sim.cpp`.

1. `PitchCorrector` public API (next to `setHold`, pitch_corrector.h:205):
   ```cpp
   // Control thread: when on, bypass also estimates pitch (every kMonitorDiv hops)
   // and publishes it via lastDetectedHz(). Output stays untouched.
   void setMonitor(bool on) { monitor_.store(on, std::memory_order_relaxed); }
   ```
   Members (next to pitch_corrector.h:369-372): `std::atomic<bool> monitor_{false};`,
   `int monitorHop_ = 0;`, `static constexpr int kMonitorDiv = 4;` (4 hops ~= 21 ms @48 kHz).
2. Bypass branch (pitch_corrector.h:218-226), current code:
   ```cpp
   if (!active_ && !hold) {               // bypass: keep history only
       for (int f = 0; f < frames; ++f) {
           ...
           det_.push(fr[0]);
       }
       return;
   }
   ```
   Change to: load `monitor` once before the loop; inside the loop after `det_.push(fr[0]);`
   ```cpp
   if (monitor && det_.tick() && ++monitorHop_ >= kMonitorDiv) {
       monitorHop_ = 0; det_.analyze();
       lastHz_.store(det_.hz(), std::memory_order_relaxed);   // 0 when unvoiced
   }
   ```
   After the loop, if `!monitor`, `lastHz_.store(0.f, relaxed)` (so a stale value never shows).
   Do not touch `lastRatio_` here. No allocation, no locks — `analyze()` only uses buffers sized in
   `prepare()`.
   The held path already publishes `lastHz_` every hop in `updateTarget()` (pitch_corrector.h:302-315),
   which is the input (pre-correction) pitch — that is what the display should show.
3. `reset()` (pitch_corrector.h:196-203): add `monitorHop_ = 0;` (do not reset `monitor_`; it is a control
   setting like `hold_`).
4. `tools/dsp_sim/tune_sim.cpp` — add `testMonitor()` and call it in `main()` before the summary:
   - **bypass-exact**: `setMonitor(true)`, hold off, the impulse/voice input -> output identical to input
     (same check as `testLatency` hold==0, tune_sim.cpp ~line 150).
   - **accuracy**: `Voice(0.5f, 0.0, false, 226.0, false)`, monitor on, process 2 s in BLOCK chunks,
     sample `lastDetectedHz()` after each block from 0.2 s on: >= 90 % of samples within +-10 cents of
     226 Hz (`cents()` helper exists).
   - **melody**: melody voice (`Voice(0.5f, 0.01, true, 220.0, true)`, notes change every 0.5 s): >= 85 %
     of voiced samples within +-50 cents of the current `notes[(int)(t/0.5)%8]`.
   - **silence**: zeros (and a -80 dBFS noise floor) for 1 s -> every sample `== 0.f`.
   - **monitor-off**: after `setMonitor(false)` and one block -> `lastDetectedHz() == 0`.
   - **cpu**: time bypass+monitor per 192-frame block; `printf` INFO avg/max next to the existing hold-on
     line, and `report(max < 0.25 * budget, "mon-cpu", ...)` where budget = `1e6*BLOCK/SR` us.
   `report()` takes exactly two doubles after the format.

Run: `SRC=tune_sim.cpp sh tools/dsp_sim/run.sh` -> `ALL PASS` (existing a-e checks must still pass).

### B2. Android plumbing + Dart wrapper

Files: `android/app/src/main/cpp/audio_engine.h`, `android/app/src/main/cpp/jni_bridge.cpp`,
`android/app/src/main/kotlin/com/dailightstudio/echomic/AudioEnginePlugin.kt`, `lib/audio_engine.dart`.

1. `audio_engine.h:60` currently `void setAutotuneHold(bool on) { tuner_.setHold(on); }` — add below:
   `void setPitchMonitor(bool on) { tuner_.setMonitor(on); }` and next to `getRmsLevel` (line 72):
   `float getPitchHz() const { return tuner_.lastDetectedHz(); }`.
2. `jni_bridge.cpp` after `nativeSetAutotuneHold` (lines 131-135): add
   `Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetPitchMonitor(JNIEnv*, jobject, jboolean on)`
   and `..._nativeGetPitchHz(JNIEnv*, jobject)` returning `gEngine ? gEngine->getPitchHz() : 0.0f`
   (same `if (gEngine)` pattern as neighbours).
3. `AudioEnginePlugin.kt`:
   - externals next to line 385: `private external fun nativeSetPitchMonitor(on: Boolean)`,
     `private external fun nativeGetPitchHz(): Float`.
   - method handler after `"setAutotuneHold"` (lines 177-180):
     `"setPitchMonitor" -> { nativeSetPitchMonitor(call.argument<Boolean>("on") ?: false); result.success(null) }`.
   - level event (lines 221-223): `mapOf("type" to "level", "rms" to rms.toDouble(), "hz" to nativeGetPitchHz().toDouble())`.
   The monitor flag lives in the C++ `PitchCorrector`; `tuner_.prepare()` on each start does not reset it
   (prepare -> reset, which leaves `monitor_` alone per B1.3), so no re-send is needed after an engine restart.
4. `lib/audio_engine.dart`: after `setAutotuneHold` (line ~130) add
   ```dart
   /// Pitch estimation for the on-screen tuner. While on, `level` events carry
   /// `'hz'` (0 = unvoiced/silent). Costs a little CPU; turn off when hidden.
   Future<void> setPitchMonitor(bool on) =>
       _channel.invokeMethod<void>('setPitchMonitor', {'on': on});
   ```
   and extend the `audioEvents` doc comment (lines 18-25) with the `'hz'` field.

Test: `flutter analyze`; `flutter build apk --debug`; on a device, temporarily `debugPrint(event['hz'])`
in the level handler (do not commit) while singing — values near the sung note, 0 when silent. Compare
`top`/Android Studio CPU profiler for the app with monitor on vs off: no visible change; latency readout
(`echo_latency`, home_screen.dart:316) unchanged.

### B3. iOS plumbing

Files: `ios/Runner/DspBridge.h`, `ios/Runner/DspBridge.mm`, `ios/Runner/AudioEngine.swift`,
`ios/Runner/AudioEnginePlugin.swift`.

1. `DspBridge.h` after `pc_set_hold` (line 22, "Any thread (atomic)" section):
   `void pc_set_monitor(PitchCorrectorHandle* _Nonnull h, bool on);`
   `float pc_last_hz(const PitchCorrectorHandle* _Nonnull h);`
   `DspBridge.mm` after line 50: `{ h->pc.setMonitor(on); }`, `{ return h->pc.lastDetectedHz(); }`.
2. `AudioEngine.swift` after `func setAutotuneHold` (line 281):
   `func setPitchMonitor(_ on: Bool) { pc_set_monitor(tuner, on) }`
   `var pitchHz: Float { pc_last_hz(tuner) }` (atomic read on the C++ side; safe from the main thread).
   Note line 373-374 calls `pc_prepare` + `pc_reset` on start — neither clears the monitor flag after B1.
3. `AudioEnginePlugin.swift`:
   - after `case "setAutotuneHold":` (lines 98-101):
     `case "setPitchMonitor": engine.setPitchMonitor((call.arguments as? [String: Any])?["on"] as? Bool ?? false); result(nil)`.
   - level event (line 197): `sink(["type": "level", "rms": Double(self.engine.currentRMSLevel), "hz": Double(self.engine.pitchHz)])`.

Test: CI iOS job (`flutter build ios --release --no-codesign`, build.yml:60) compiles; on device, same
manual check as B2 (Xcode Instruments CPU with monitor on/off).

### B4. Pure-Dart pitch model + unit tests

Files: new `lib/pitch.dart`, new `test/pitch_test.dart`.

1. `NoteInfo? noteFromHz(double hz)` — returns null when `hz <= 0 || !hz.isFinite || hz < 60 || hz > 1200`.
   `midi = 69 + 12 * log2(hz / 440)`, `n = midi.round()`, `cents = ((midi - n) * 100)`.
   `class NoteInfo { final int midi; final double cents; String get letter; String get korean; int get octave; }`
   letters `['C','C#','D','D#','E','F','F#','G','G#','A','A#','B']`,
   Korean `['도','도#','레','레#','미','파','파#','솔','솔#','라','라#','시']`, `octave = n ~/ 12 - 1`
   (C4 = 261.63 Hz = midi 60). Display string e.g. `라 · A4`.
2. `class PitchSmoother` — input raw hz per 50 ms event, output smoothed `double?` (midi, fractional):
   - median of the last 3 voiced values (kills single-frame octave errors);
   - require 2 consecutive voiced frames before showing a note (onset debounce);
   - hold the last value for up to 2 unvoiced frames (100 ms) before returning null;
   - `reset()`.
3. `class PitchHistory` — fixed ring of `capacity` (= 100, i.e. 5 s at 20 Hz) `double?` midi values,
   `add(double?)`, `List<double?> get values` oldest->newest, `clear()`. No allocation per add beyond the
   preallocated list.
4. Tests: 440 -> A4/라, cents 0; 261.63 -> C4/도; 277.18 -> C#4/도#; 452 Hz -> A4 +46c; 0, NaN, -1,
   30, 5000 -> null; smoother: single voiced frame -> null, two -> value; one 2x octave spike inside a
   steady run is rejected by median; 2 unvoiced frames keep value, 3rd -> null; history wraps at capacity
   and keeps order.

Run: `flutter test test/pitch_test.dart`.

### B5. Pitch panel UI + wiring

Files: `lib/home_screen.dart`, new `lib/pitch_panel.dart`.

1. `lib/pitch_panel.dart`: `class PitchPanel extends StatelessWidget` taking
   `ValueListenable<double?> current` (smoothed midi) and `PitchHistory history` +
   `Listenable tick`. Layout inside a `Card` (margin `EdgeInsets.symmetric(horizontal: 16)` like the
   effects card at home_screen.dart:720): left, big note text (`noteFromHz`-derived `korean` large +
   `letter+octave` small; `–` when null); right/below, `CustomPaint(painter: _PitchGraphPainter(history,
   repaint: tick))`, height ~72 dp. Painter: y axis in semitones centred on the median of the visible
   voiced values, span +-12 semitones; faint line per semitone, stronger on C; polyline with gaps at null;
   colour `kNeonA` (ui_colors.dart). Only the painter and the note text rebuild per event
   (ValueListenableBuilder / `repaint:`), matching the existing `_rmsLevel` pattern (home_screen.dart:122-124).
2. `home_screen.dart` state (near `_rmsLevel`, line 124):
   `final PitchSmoother _pitchSmoother = PitchSmoother();`, `final PitchHistory _pitchHistory = PitchHistory(100);`,
   `final ValueNotifier<double?> _pitch = ValueNotifier(null);`, `final ValueNotifier<int> _pitchTick = ValueNotifier(0);`,
   `bool _pitchView = true;` with pref key `const String _kPitchViewKey = 'pitchView';` (next to
   `_kGuideShownKey`, line 57); load in `_loadPrefs` (line ~373), save in `_savePrefs` (line 395).
3. Level handler (home_screen.dart:144-147, current code):
   ```dart
   if (type == 'level') {
     final rms = (event['rms'] as double? ?? 0.0).clamp(0.0, 1.0);
     if ((rms - _rmsLevel.value).abs() > 0.005) _rmsLevel.value = rms;
   ```
   add after it: `if (_pitchView) { final m = _pitchSmoother.add((event['hz'] as num?)?.toDouble() ?? 0); _pitch.value = m; _pitchHistory.add(m); _pitchTick.value++; }`.
4. Monitor on/off: call `_engine.setPitchMonitor(_pitchView)` once the engine reports running (the
   `running && !_running` branch, home_screen.dart:~188-197) and whenever the toggle changes while running;
   call `_engine.setPitchMonitor(false)` in `_resetLiveState()` (home_screen.dart:538-541) and also clear
   `_pitchSmoother`, `_pitchHistory`, `_pitch.value = null` there. Wrap channel calls like the other
   fire-and-forget engine setters (they are awaited nowhere critical).
5. Placement: in the scroll column, after the `_hint` block and before the effects `Card`
   (home_screen.dart:711-720): `if (_running && _pitchView) ...[PitchPanel(...), const SizedBox(height: 12)]`.
   It exists only while running, so the idle layout (and the "sliders above the fold" constraint noted at
   home_screen.dart:~1543) is unchanged; the Start button is in `_ControlDeck`, outside the scroll view, so
   the panel appearing cannot move it under the thumb.
6. Toggle: in 고급 설정, a `SwitchListTile` `음정 표시` / subtitle `노래하는 음과 최근 5초 음정 그래프를 보여줍니다`
   inserted before the `다음 날 알림` tile (home_screen.dart:912), same `contentPadding: EdgeInsets.zero,
   dense: true` style. Default on. Do not include it in `_resetAdvanced`.

Test: `flutter test` (B4 tests), `flutter analyze`. Manual on both platforms: sing a scale — note names
step 도레미파솔라시; silence/breath -> `–` within ~150 ms and gaps in the graph; autotune pad still works
while the panel shows; toggle off -> panel gone and (debug print) `hz` stays 0; no audible glitches over a
5-minute session on a low-end Android device.

---

## Risks

- **Realtime safety (B1).** `analyze()` cost is ~300 lags x 512 decimated samples (~150k MACs) per call. In
  monitor mode it runs every 4th hop, so one audio callback occasionally carries one full analysis. B1's
  `mon-cpu` check bounds the worst block; on armeabi-v7a confirm no underruns by ear. No allocation/lock is
  added; the only cross-thread data is the existing `std::atomic<float> lastHz_`. The JNI/Swift readers only
  do an atomic load.
- **Detection on a processed signal.** Pitch is taken after gate+compressor (and in speaker mode after the
  platform AEC input). Strong MR bleed into the mic could show the backing track's pitch; YIN's 0.15
  threshold + the Dart 2-frame debounce limit this but do not eliminate it.
- **iOS review for IAP.** First IAP must ship with a new version; Restore must be visible (A3 sheet);
  sandbox purchase must work at review time, i.e. the Paid Apps Agreement must be active before submission
  or the product returns empty and the sheet shows "unavailable" — a common rejection (Guideline 2.1).
  Price must be shown from `ProductDetails.price`, never hardcoded.
- **Android acknowledgement.** Missing `completePurchase` -> automatic refund after 3 days. A2 tests check
  it is called for purchased and restored.
- **Ad SDK init when entitled.** If `Ads.loadEntitlement()` is not awaited before `runApp`, the first
  `StopInterstitial.preload()` (home_screen.dart:137) can start the UMP consent form and SDK for a paying
  user. A1 orders it in `main()`. After a purchase mid-session the SDK stays initialised for that process
  (harmless; nothing more is requested) — next launch it is never initialised.
- **Reinstall on iOS before restore.** Fresh install starts with ads until the user taps Restore (no silent
  launch restore on iOS, see A2.3). Acceptable; Apple requires the button for exactly this case.
- **Plugin build impact.** `in_app_purchase` adds the Play Billing library (BILLING permission) and a StoreKit
  dependency; verify both CI jobs and app size.
