# Plan: EchoMic 1.0.9 growth — features brought over from the competitor, in our own design

Base: main @ 3978dc5 (1.0.7+15 in pubspec, 1.0.8 steps 1-5, 10, 11 landed; step 12 `afc.h` is being
written and is untracked). Anchors below were read on that commit. Line numbers in `home_screen.dart`,
`audio_engine.cpp`, `AudioEngine.swift` and `AudioEnginePlugin.*` **will move** when 1.0.8 steps 12-17
and 9 land; every step names the function or symbol next to the line so the coder can re-anchor with
one grep.

Source: `.agent_handoff/competitor_echo_mic.md` (Play listing, scraped 2026-12-21) and
`.agent_handoff/competitor_echo_mic_apk.md` (APK 1.8.8 structure; "Competitor reference" notes below).
1.0.8 (`.agent_handoff/plan_grow_108.md`) is not changed or duplicated here. Steps marked
**[NATIVE]** touch the audio engine or its bridges; **[PAYMENT]** touch purchases, entitlement or ads.
Both need a negative review (a reviewer looking specifically for what can break: realtime safety,
earphone path bit-exactness, wrong entitlement, double grants, ads shown to buyers).

Rule for every step: no copying the competitor's text, style names, colour names or UI. Names and
copy in this plan are ours.

---

## Findings that shape the plan

- **GA, last 30 days (read-only query run for this plan):** first_open 221, echo_start 216 users,
  record_stop 104 users, **recording_play 9 users, recording_share 7 users**, autotune_hold 88 users,
  ad_interstitial_shown 6 events / 4 users, **app_remove 112 users** (about half of first_open).
  201 of 221 first_opens are in South Korea. echo_stop duration buckets (where set): 56 `<30s`,
  39 `30s-2m`, 12 `2-5m`, 8 longer.
- **No IAP data exists yet.** No `iap_*` event in 90 days and no first_open on 1.0.7: users are on
  1.0.4/1.0.6, so the remove_ads purchase has never been offered to a real user. Any price or
  subscription decision is made without conversion data.
- **Interstitials earn almost nothing** (6 shows in 30 days, because of the 3-session grace and 60 s
  minimum in `ads.dart:238-240`). Ad revenue today is essentially the banner.
- **What we already have** that the competitor lists: echo on from the first Start (karaoke preset is
  the default, `home_screen.dart:36-42`), 4 presets, echo/reverb/EQ/gain/gate sliders, momentary
  auto-tune, live pitch panel, 10-minute recording free (`AudioEnginePlugin.kt:430`,
  `AudioEnginePlugin.swift:147`), share, foreground service for the mic
  (`AndroidManifest.xml:47-50`), stop-on-unplug, speaker mode with AEC, and (1.0.8) the speaker
  feedback canceller + guard. Screen-off operation is implied by the foreground service but was
  **not verified** for this plan.
- **Echo DSP:** `echo_effect.h:68-95` is a plain comb (`wet = dry*gain + delayed*fb`), mono or
  interleaved. iOS has a separate Swift copy (`EchoEffect.swift:64-90`). iOS reverb/EQ/limiter are
  Apple units (`AudioEngine.swift:134-167`), not the C++ ones. iOS reaches shared C++ only through
  `DspBridge.h/.mm` (pattern: `pc_*`), which needs no pbxproj change; a **new Swift file does**
  need one, so this plan adds no new Swift files.
- **Android plugin is not ActivityAware** (`AudioEnginePlugin.kt:28`, `FlutterPlugin,
  MethodCallHandler` only) and is registered by hand in `MainActivity.kt:7-10`. A file picker needs
  an Activity.
- **Route info has no device name and no system volume** (`AudioEnginePlugin.kt:351-357`,
  `audio_engine.dart:146-171`). A per-speaker safe volume needs both.
- **Pitch detection reads the singer's input**, not the corrected output (`pitch_corrector.h:205-234`,
  monitor path), so a score is honest even when auto-tune is held. Detection only runs while the
  pitch panel is on (`home_screen.dart:280-287`, default on at `:452`).
- **`remove_ads` is described to buyers as "removes all ads"** (`store/iap.json`, desc
  `한 번 결제로 앱의 모든 광고를 없앱니다.`). Showing a rewarded ad to an owner would contradict that.

---

## 1. Feature ranking

Impact is judged against our three problems in order: install conversion (340 vs. 1,184), first-week
loss (app_remove ≈ 50%), revenue (banner only). Cost counts both platforms.

| # | Competitor feature | Installs | Retention | Revenue | Cost | Decision |
|---|---|---|---|---|---|---|
| 1 | Safe-gain check (howl-free max volume per speaker) | listing claim | **high**: 174/253 users are on speaker, howl is the likeliest early-uninstall cause | – | medium, reuses 1.0.8 step 12/13 | **1.0.9** |
| 2 | Add echo to an existing audio file | **high**: new use case and search intent; every result is a shareable file | medium | premium hook (length) | medium-high (decode on 2 platforms) | **1.0.9** |
| 3 | Pitch score after singing | medium (karaoke-score intent) | **high**: a result and a best score to beat | – | **low**, Dart only, panel exists | **1.0.9** (score only) |
| 4 | Premium tier | – | – | **high** relative to banner-only | low-medium (reuse product) | **1.0.9, lifetime only** |
| 5 | Rewarded video unlocks premium for 15 min | – | small | medium (first rewarded inventory) | low | **1.0.9** |
| 6 | Echo tone (darker repeats) + new styles | listing claim | small | gives premium something live | medium (C++ and Swift echo) | **1.0.9** |
| 7 | Sing-along with phone songs, lyrics, A-B loop, speed, music bed, vocal remove, key change | high | high | high | **high**: music mixing in both engines and in the recorder, platform AEC interplay, iOS session, decoder, .lrc | MR playback + import in plan (Sing-along with MR, M1-M9; owner 2026-12-21); lyrics, A-B, speed, key, vocal remove later |
| 8 | Subscription (monthly / yearly with trial) | – | – | unknown | medium-high (expiry, grace, Apple 3.1.2 terms, restore) | cut for 1.0.9 |
| 9 | Wi-Fi listen (browser on another phone) | small | small | small | high (HTTP server, encoder, iOS local-network permission); 1-3 s browser latency makes live echo listening poor | cut |
| 10 | Delayed auditory feedback practice | small (different audience) | unknown | – | low-medium | cut |
| 11 | Quick-settings tile / launcher shortcut | – | small | – | low, Android only; a tile must still open the activity to start a mic FGS on Android 14+ | cut |
| 12 | Voice changer (harmony, chorus, robot), siren | medium (kids/party) | small | premium content | medium-high (native x2) | cut for 1.0.9 |
| 13 | Free session limit (10 min) | – | **negative** | small | low | cut (never) |
| 14 | Lower free recording cap (60 s) | – | **negative** | small | low | cut (never; we give 10 min free today) |
| 15 | Howl-guard strength levels, tap tempo, voice preview/favourites, analytics opt-out toggle, latency chip | – | small | – | low each | cut (1.0.8 owns howl; rest is polish) |

**Why the cuts:**
- **Sing-along (7)**: superseded by the owner decision of 2026-12-21. The MR part (play a local MR,
  mix it into speaker output and recording) is now planned in "Sing-along with MR" (M1-M9). Lyrics,
  A-B loop, speed, key change and vocal removal stay later.
- **Subscription (8):** no IAP data at all yet, ~220 installs a month, and a subscription adds expiry,
  grace-period and Apple subscription-disclosure work. Ship lifetime, read `iap_*` for a month, then
  decide.
- **Wi-Fi listen (9)** and **DAF (10)** serve other audiences at real cost; DAF is also health-adjacent
  copy in the store.
- **Session limit (13) and recording cap (14)** would take away what free users have today; with
  half of installers removing the app, we do not add friction.
- **Voice changer (12)** is the next premium content candidate after 1.0.9 data.

**1.0.9 set:** safe-gain check, pitch score, premium lifetime (reusing `remove_ads`), rewarded 15-min
unlock, echo tone + three premium styles, add echo to a file, sing-along with MR (M1-M9; release
placement is an owner decision).

### Premium design and how it coexists with `remove_ads`
- **Reuse the existing non-consumable `remove_ads` as the lifetime Premium product.** Only its store
  title, description and price change (console work, section O). The code keeps
  `Purchases.productId = 'remove_ads'` (`purchases.dart:100`). Owning it = Premium = no ads + all
  premium features. Existing buyers get Premium automatically (today that is essentially nobody, since
  1.0.7 has no users yet). This avoids a second product, an upgrade path and a migration.
- Users on 1.0.7/1.0.8 will see the new store title/price in their old "광고 제거" sheet; the product
  still removes ads there, so the old copy stays true.
- **Premium gates only new things**: the three new styles, the echo tone slider, and file echo beyond
  60 s. Nothing free today becomes paid. Safe-gain check and pitch score stay free (they fight
  uninstalls).
- **Rewarded unlock:** a non-owner may watch one rewarded video to use premium features for 15
  minutes. It does **not** remove the banner. It is never offered to owners (they bought "no ads").
  A file render started inside the window finishes even if the window ends.

---

## 2. Steps

Order: P1-P3 (entitlement) first, because T3 and F4 gate on it. S1-S4 start only after 1.0.8 steps 12
and 13 are on main. C1-C2 are independent and can run any time.

### Safe-gain check (free)

Design: an open-loop measurement, so it never needs to howl. With echo running and the user silent
for about 4 s, the engine plays low-level noise and identifies the speaker-to-mic path with a
`FeedbackCanceller` instance from 1.0.8 step 12 used as a system identifier only (subtract off, its
step 13 delay estimator finds the round trip). The peak of that path's response (P dB) plus the
chain's worst-case small-signal gain at the current settings (C dB, computed in Dart) gives the loop
gain at master 1.0. The safe master is `10^((T − P − C)/20)`, clamped to [0.05, 1.0], where T is a
margin calibrated in the sim (separately for "speaker mode with AFC" and "plain output"). The result
is stored per route + device name + system volume step and shown as a marker on the volume slider.
It is advice, not a hard cap. Wired earphones skip the check (no acoustic loop).

Cut rule: if 1.0.8 step 13 (delay estimator) is cut, S1-S3 are cut and step S-R (ring-out
fallback) is built instead.

Competitor reference (APK §3): theirs is a ring-out. With the mic live and the user talking, it
raises gain +1 dB every 1.5 s without a detection, lets its howl detector notch and cut on a hit,
and stores (highest stable gain − 3 dB) per output type + product name. **Keep ours as the primary
method.** It never makes the room howl, takes about 4 s instead of up to 1.5 s per dB of headroom
(about 36 s from 0 to +24 dB), needs no speech from the user, and its error is bounded by sim gate
S1-1. Ring-out has one real advantage: it needs no delay estimator or canceller, only a howl
detector, and a detector error during ring-out (a voice or tone false hit) only lowers the result,
which is the safe direction. That makes it the right fallback for the case where S1-S3 cannot
exist, so it is added as step S-R rather than as a second button.

#### Step S1 — [NATIVE] `gain_probe.h` + sim calibration (not wired)
Files: new `android/app/src/main/cpp/gain_probe.h`, `android/app/src/main/cpp/afc.h` (additive
getter only), `tools/dsp_sim/speaker_sim.cpp`, `tools/dsp_sim/speaker_baseline.txt`.
- Precondition: 1.0.8 steps 12 and 13 merged. Re-read `afc.h`; today's draft has `kTaps = 512`
  (`:20`), `kRing = 16384` (`:21`), `pushReference` (`:41`), `process` (`:52`), `setSubtract` (`:38`).
- `afc.h`: add only `const float* weights() const` and `int delaySamples() const` and
  `bool locked() const` (if step 13 does not already expose lock state). No behaviour change; the
  1.0.8 sim output must stay byte-identical.
- `GainProbe`: `prepare(float sr, int ch)` (control thread, no alloc after), `start()`,
  `render(float* out, int frames)` writes seeded pink noise at -24 dBFS and pushes it as the
  reference, `feedMic(const float* mic, int frames)` runs the identifier with subtract off,
  `state()` = running / done / no_lock, `pathPeakDb()` computed on the **control thread** after
  done: 512-point DFT of `weights()`, max |W| over 150 Hz-6 kHz, in dB. Duration 3.5 s; no_lock if the
  estimator has not locked by 3 s. Fixed arrays, no locks or allocation in `render`/`feedMic`,
  non-finite input zeroes state (same rule as `afc.h`).
- Sim: for every dense room x D x seed from step 11, run the probe on the room (no chain), compute
  predicted safe L from P, C (use the sim's chain settings) and T, and compare with `msg(main)` and
  `msg(AFC)` from steps 11/12.
- Gates (PASS/FAIL, nonzero exit on fail):
  1. Safety: predicted safe L ≤ msg in ≥ 95% of runs, for both T_plain (vs. msg(main) with AFC off)
     and T_afc (vs. msg with AFC+guard).
  2. Usefulness: median (msg − predicted) ≤ 6 dB.
  3. No path (`noPath` set): P ≤ -40 dB, i.e. "safe at full volume".
  4. Delay up to 300 ms (Bluetooth-like): locks in ≥ 90% of runs; otherwise reports no_lock (never a
     wrong number).
- Tune T_plain, T_afc, probe level and duration only. Print both T values; S4 copies them.
- Acceptance: `SRC=speaker_sim.cpp sh tools/dsp_sim/run.sh` ALL PASS; legacy and 1.0.8 sections
  byte-identical; commit the regenerated baseline.

#### Step S2 — [NATIVE] Android: probe wiring, route name, system volume
Files: `audio_engine.h`, `audio_engine.cpp`, `jni_bridge.cpp`, `AudioEnginePlugin.kt`,
`lib/audio_engine.dart`.
- `audio_engine.h`: `#include "gain_probe.h"`, member `GainProbe probe_;`, `std::atomic<bool>
  probing_{false}` next to `tuner_` (`:133` today).
- `audio_engine.cpp`: `probe_.prepare(...)` where the other `prepare` calls are (`:159-162` today).
  In `processBothStreamsReady` (`:293-322` today): when `probing_`, feed the raw input to
  `probe_.feedMic` **before** `runDsp`, skip `runDsp` for that block, and fill the output with
  `probe_.render`. Do not push the probe block to the recorder or to the 1.0.8 `afc_` reference.
  When `probe_.state()` leaves running, clear `probing_` and reset the live chain's `afc_` weights so
  it re-converges on the real signal.
- Control API: `bool startGainProbe()` (false if not running or recording), `int gainProbeState()`,
  `float gainProbePathDb()`.
- `jni_bridge.cpp`: three functions modelled on `nativeGetRmsLevel` (`:70` today).
  `AudioEnginePlugin.kt`: methods `startGainProbe`, `gainProbeResult` → `{state, pathDb}`.
- `routeInfo()` (`AudioEnginePlugin.kt:351-357`): add `"name"` (the active output
  `AudioDeviceInfo.productName`, empty for the built-in speaker) and `"volStep"` / `"volMax"`
  (`AudioManager.getStreamVolume/getStreamMaxVolume` for the stream the engine plays on; check which
  stream speaker mode uses before choosing).
- `audio_engine.dart`: `RouteInfo` gains nullable `name`, `volStep`, `volMax` (`fromMap` at
  `:159-171`); add `startGainProbe()` and `gainProbeResult()` wrappers.
- Acceptance: `flutter build apk --debug`, `flutter analyze`, sim still ALL PASS. Earphone and normal
  speaker sessions unchanged when no probe runs (the probe branch is a single atomic load).

#### Step S3 — [NATIVE] iOS: same probe through DspBridge
Files: `ios/Runner/DspBridge.h`, `DspBridge.mm`, `AudioEngine.swift`, `AudioEnginePlugin.swift`.
- Mirror the `pc_*` block (`DspBridge.h:14-24`) as `gp_create/destroy/prepare/start/render/
  feed_mic/state/path_db`.
- `AudioEngine.swift` render block (`:874-906` today, after 1.0.8 step 17 edits): while probing, feed
  the ring's mic samples to `gp_feed_mic`, write `gp_render` output instead of the DSP chain, and
  **bypass the Apple EQ and set reverb wet to 0 for the probe duration** (`eq`, `reverb` at
  `:148-149`), restoring them after; otherwise P would include EQ/reverb and double-count with C.
- `routeInfo` (`AudioEnginePlugin.swift:46`): add `name` (current output port `portName`, empty for
  the built-in speaker) and `vol` (`AVAudioSession.outputVolume`, sent as `volStep` = round(vol*16),
  `volMax` = 16).
- Acceptance: CI `ios` job. Device check in section D.

#### Step S4 — Dart: safe-volume flow, storage, slider marker
Files: new `lib/safe_gain.dart`, `lib/home_screen.dart`, `lib/analytics.dart`,
new `test/safe_gain_test.dart`.
- `safe_gain.dart` (pure, tested): `double chainPeakDb({gain, boost, feedbackEff, eqGains,
  speakerMode})` = 20log10(effective gain, capped at 2.0 in speaker mode) + 20log10(1/(1−fbEff)) +
  max(0, max eq gain) + (boost ? 12 : 0) (compressor makeup, `compressor.h:87`) + 20log10(0.7 if
  speakerMode, `audio_engine.h:173`); `double safeMaster(pathDb, chainDb, speakerMode)` with T from S1;
  `String routeKey(RouteInfo)` = `'${output.name}|${name}'`; stored value `{master, volStep, volMax,
  measuredAt}` under prefs key `safeGain.<routeKey>`.
- Button "안전한 볼륨 찾기" under the volume slider (`home_screen.dart:913-924`, `_SliderTile 볼륨`),
  shown while `_running`, not recording, and output is speaker or bluetooth. Flow: dialog with a 4 s
  silent countdown and a level hint, call `startGainProbe`, poll `gainProbeResult` every 200 ms
  (timeout 6 s), then show the result: safe at full volume / safe up to N% / could not measure
  (move the phone away from the speaker and try again). Offer "이 볼륨으로 맞추기" which sets
  `_masterVolume` through the existing `_sendParam('master', ...)` path.
- Marker: a small tick on the volume slider at the stored safe value for the current route; when the
  slider is above it, the value label adds `(하울링 주의)`. If the current `volStep` differs from the
  stored one, show "시스템 볼륨이 바뀌었어요. 다시 확인해 보세요." instead of the marker.
- Analytics: `safe_gain {output, safe_result: full|limited|no_lock|error, safe_pct_bucket}`.
- Acceptance: `flutter analyze`; `flutter test test/safe_gain_test.dart` covers chainPeakDb for the
  karaoke preset on speaker vs. wired, safeMaster clamping, routeKey with empty name, stale volStep
  detection. `flutter test` passes.
- Competitor reference: their key is output type + `productName` (ours adds the system volume step,
  which theirs ignores although it changes the loop gain), and their "howls at the start gain → move
  the speaker away" result maps to our "could not measure" text. No change.

#### Step S-R — [NATIVE] Fallback: ring-out safe volume (only if 1.0.8 step 13 is cut)
Files: `android/app/src/main/cpp/speaker_guard.h` (detector only), `audio_engine.h/.cpp`,
`jni_bridge.cpp`, `AudioEnginePlugin.kt`, `tools/dsp_sim/speaker_sim.cpp`, then the S4 Dart files.
Build only when S1-S3 are cut. Two coder runs: native + sim first, Dart second.
- Detector: the `LoneToneDetector` specified in 1.0.8 step 15F (build that class and its gates 2-3
  if 15F was not built). Run it on the speaker path at the 15F position and expose a monotonic
  counter of confirmed tones as `"tone"` in the level map (same pattern as 1.0.8 step 16's `howl`).
- Dart state machine in `safe_gain.dart` (pure, tested): start at the current master − 6 dB; every
  1.5 s without a new `tone` count raise master by 1 dB (cap 1.0) and record it as stable; on a new
  count drop master by 6 dB at once and finish. Result = last stable − 3 dB, clamped to
  [0.05, 1.0]. A hit within the first 1.5 s gives "could not measure, move the phone away". Total cap
  40 s. The dialog warns that the room will ring briefly. Speaker and Bluetooth only, as S4.
- Sim gate (`speaker_sim.cpp`, same dense rooms × D × seeds as S1, voice source): run the state
  machine in the sim with the detector on the chain output. (1) Safety: result ≤ msg(main) in
  ≥ 95% of runs. (2) Ringing: total time with output above -20 dBFS that is not voice (tail
  measure) ≤ 1 s per run. (3) No path: result is full volume.
- S4's storage, marker and analytics are reused; `safe_result` gains `ringout_*` values so the two
  methods stay separable in GA.

### Pitch score (free)

#### Step C1 — Dart: scoring model
Files: new `lib/pitch_score.dart`, new `test/pitch_score_test.dart`.
- Input: the 50 ms stream of smoothed fractional MIDI values (or null) that already feeds
  `_pitchHistory` (`home_screen.dart:166-174`).
- Our metrics: **음정** (median absolute distance to the nearest semitone over held notes, where a held
  note is ≥ 300 ms within ±50 cents; mapped to 0-100), **흔들림** (median frame-to-frame spread inside
  held notes, 0-100), **음역** (lowest and highest held note, as note names via `pitch.dart` NoteInfo),
  **노래한 시간** (voiced seconds). Total = weighted mean of the first two, rounded. Return null when
  voiced time < 20 s or fewer than 8 held notes.
- Pure Dart, no Flutter imports. Tests: a synthetic perfectly-tuned melody scores ≥ 95, a melody 40
  cents off scores ≤ 40, a vibrato note is not punished more than 10 points versus straight, silence
  returns null, range reports the right note names.
- Competitor reference (done step, note only): their score is the same shape (share of frames within
  ±35 cents, steadiness from per-note standard deviation, range from notes held ≥ 0.2 s) on Java
  YIN. Nothing to adopt.

#### Step C2 — Dart: result card, best score, analytics
Files: `lib/home_screen.dart`, `lib/analytics.dart`, new `test/pitch_score_home_test.dart`.
- Collect into a `PitchScorer` while `_running && _pitchView`; reset at session start
  (`_toggle` start branch, `home_screen.dart:663+`). On a **user** stop (`_toggle` stop branch,
  `:640-662`), if a score exists, show a bottom sheet with the four metrics and the best score so far
  (prefs `pitchBest`), and a short line when it is a new best. Engine-initiated stops show nothing.
- When the sheet is shown, skip `StopInterstitial.maybeShow` for that stop (`_afterUserStop`,
  `:622-631`) and run `maybeAskReview` only after the sheet closes.
- Analytics: `pitch_score {score_bucket: 0-49|50-69|70-84|85-100, best: 0|1}`.
- Acceptance: `flutter analyze`; widget test with fake level events (hz from a tuned melody, 25 s)
  then a stop shows the sheet; with 5 s it does not; `flutter test` passes.

### Premium entitlement and rewarded unlock — all [PAYMENT]

#### Step P1 — [PAYMENT] Dart: `Premium` entitlement
Files: new `lib/premium.dart`, `lib/main.dart`, new `test/premium_test.dart`.
- `class Premium` (static, like `Ads`): `owned` mirrors `Ads.removed` (`ads.dart:20`; do not add a
  second persisted flag), `trialUntil` (prefs `premiumTrialUntil`, epoch ms), `ValueNotifier<bool>
  active` = owned || now < trialUntil, recomputed on `Ads.removed` changes and by a timer that fires
  at `trialUntil`. `grantTrial(Duration d)` refuses when owned. A device clock moved back is
  tolerated (worst case a longer trial); a stored `trialUntil` later than now + 16 min is
  treated as invalid and cleared.
- `Duration? get trialLeft`. `static DateTime Function() now` for tests.
- `main.dart`: load after `Ads.loadEntitlement()`.
- Tests: owned → active; grantTrial while owned → no-op; trial expires exactly at 15 min (fake
  clock); purchase during a trial keeps active and clears the trial; corrupt prefs value cleared.
- Competitor reference (done step, note only): they store entitlement as one local
  `premium_entitled` boolean, verified client-side, read directly by the ad SDK. Ours has the same
  weakness: `Ads.grantRemoveAds` (`ads.dart:35-45`) sets the persisted `adsRemoved` flag and nothing
  on main ever clears it (no `removed.value = false` in `lib/`), so a refunded purchase keeps Premium.
  Not changed in 1.0.9 (no purchase data yet, and revoking on an empty store query risks taking a
  paid entitlement away offline). Listed under unverified items.

#### Step P2 — [PAYMENT] Dart: rewarded ad loader
Files: `lib/ads.dart`, `lib/analytics.dart`, `test/ads_gate_test.dart`.
- Add a `RewardedUnlock` class next to `StopInterstitial` (`ads.dart:235`): unit IDs via `_pick`
  (`:56`) with real IDs from section O and Google's published rewarded test IDs (coder confirms them
  in the google_mobile_ads docs); `preload()` only when `Ads.enabled`; `show()` grants
  `Premium.grantTrial(15 min)` **only in `onUserEarnedReward`**, never on dismiss or failure; one ad
  in flight at a time; reload after use. Uses the existing `Ads.request` and consent flow.
- Owners: `preload` and `show` return immediately when `!Ads.enabled`.
- Analytics: `rewarded_offer {feature}`, `rewarded_shown`, `rewarded_earned`, `rewarded_fail
  {error_code}`.
- Tests (extend `ads_gate_test.dart` style): no load when removed; earned callback grants; dismiss
  without reward does not grant.
- Competitor reference (done step, note only): their rewarded ad unlocks **one feature for 10
  minutes** (`ad_pass` key `until_ms:<feature>`, rejected if more than 10 min ahead), not "all
  Premium for 15 minutes" as their listing says. Ours stays all Premium for 15 minutes with the banner
  kept (owner decision 2026-12-21). Our 16-minute validity clamp is the same anti-clock-skew idea.

#### Step P3 — [PAYMENT] Dart: Premium sheet and gate helper
Files: `lib/remove_ads_sheet.dart` (rename to `lib/premium_sheet.dart`), `lib/home_screen.dart`,
`lib/analytics.dart`, `test/remove_ads_sheet_test.dart` (rename accordingly).
- The sheet becomes "프리미엄": our own short list of what it includes (no ads, three extra echo
  styles, echo tone, full-length file echo), the price from `Purchases.product` as today, buy and
  restore unchanged (`remove_ads_sheet.dart:164-187`), plus a secondary button
  "광고 보고 15분 써 보기" that calls `RewardedUnlock.show()` (hidden for owners and when no ad is
  loaded).
- App bar icon (`home_screen.dart:766-776`, `Icons.block`, tooltip `광고 제거`) becomes a premium
  icon, hidden for owners as today. While a trial runs, show the minutes left next to it.
- `Future<bool> requirePremium(BuildContext, String feature)`: returns true if `Premium.active`,
  otherwise logs `premium_gate {feature}` and opens the sheet, then returns `Premium.active`.
- Keep `iap_shown/start/success/...` events unchanged so 1.0.7 data stays comparable.
- Acceptance: `flutter analyze`; widget tests: owner sees no sheet and no rewarded button; non-owner
  sees both; requirePremium returns true after a fake grant; `flutter test` passes.

### Echo tone + premium styles

#### Step T1 — [NATIVE] C++ echo tone + Android bridge + sim
Files: `android/app/src/main/cpp/echo_effect.h`, `audio_engine.h`, `jni_bridge.cpp`,
`AudioEnginePlugin.kt`, `lib/audio_engine.dart`, `tools/dsp_sim/speaker_sim.cpp`.
- `echo_effect.h:68-95`: a one-pole low-pass on `delayed` before `* feedback`, per channel, state in
  fixed arrays sized at `prepare`. `setTone(float t)` (0..1, atomic): t = 0 is an exact bypass
  (bit-exact with today), t = 1 is about 1.8 kHz; each repeat passes the filter once more, so later
  repeats are darker. |H| ≤ 1, so the comb peak gain never exceeds today's 1/(1−fb).
- `audio_engine.h:54` style setter `setEchoTone`; JNI next to `:62`; Kotlin `"setEchoTone"` next
  to `:141`; Dart `setEchoTone(double)` next to `audio_engine.dart:74`.
- Sim: legacy section byte-identical at tone 0; add a tone = 1 row to the dense-room table showing no
  new howl cells versus tone 0.
- Acceptance: build, sim ALL PASS, `flutter analyze`.

#### Step T2 — [NATIVE] iOS echo tone
Files: `ios/Runner/EchoEffect.swift`, `AudioEngine.swift`, `AudioEnginePlugin.swift`.
- Same filter in `EchoEffect.swift:64-90`, same mapping constants as T1 (copy the coefficient
  formula exactly). `AudioEngine.setEchoTone` next to `:252`; plugin case next to `:58`.
- Acceptance: CI `ios` job; device listen in section D.

#### Step T3 — Dart: tone slider and three premium styles
Files: `lib/home_screen.dart`, `test/pitch_home_test.dart` (or a new `test/premium_styles_test.dart`).
- `_Preset` (`home_screen.dart:28-34`) gains `tone` (default 0) and `premium` (default false). Add
  three styles of our own, e.g. `빈티지` (long delay, mid feedback, tone high), `터널` (long, dark,
  more reverb), `우주` (very long, light feedback, high reverb). Exact values are tuned by ear on a
  device; on speaker the existing `kSpeakerMaxFeedback` cap still applies to them.
- Locked chips show a small lock icon; selecting one calls `requirePremium(context, 'style')` and
  applies only if it returns true.
- New slider "에코 음색" in advanced settings next to the echo sliders, gated the same way
  (`requirePremium(..., 'tone')`), saved in prefs like the others (`_savePrefs`, `:466`).
- When `Premium.active` turns false (trial ended), a running premium style stays until the next
  preset change or app restart; at load, a stored premium style/tone without entitlement falls back
  to the karaoke preset and tone 0.
- Acceptance: `flutter analyze`; widget test: non-premium tap on a locked chip opens the sheet and
  does not change the preset; with fake premium it applies; `flutter test` passes.

### Add echo to a file

Output: WAV in the recordings directory with an `echo_` prefix, so the existing list, player and
share (`recording_share.dart`) work unchanged. Offline, on device, nothing uploaded. Free: first 60 s
of the file; Premium (or trial): up to 10 minutes (same as the recording cap). Rendering uses the
**shared C++** echo (with tone) + `reverb.h` + limiter on both platforms, so the file sounds the same
on Android and iOS (it can differ slightly from iOS live, which uses Apple's reverb; accepted).

#### Step F1 — [NATIVE] `offline_fx.h` + offline sim
Files: new `android/app/src/main/cpp/offline_fx.h`, new `tools/dsp_sim/offline_sim.cpp`.
- `OfflineFx`: `prepare(sr, ch, delayMs, feedback, tone, reverbMix)`, `process(float* buf, int
  frames)` (echo → reverb → limiter from `compressor.h`, in that order), `tailFrames()` (until the
  echo has decayed below -60 dB, max 4 s). No gain/boost/EQ/gate: the file is not a mic.
- Small `WavWriter` (16-bit PCM, header patched on close) inside the same header; reuse nothing from
  `recorder.h` (that one is realtime-threaded). It writes to a path the caller gives; F2/F3 pass a
  temporary path outside the recordings directory and move the file in only after `close()`.
- Competitor reference: their offline render is the live echo object run sample by sample, a 4 s
  tail trimmed 50 ms after the last sample above -60 dB, a single gain-down to peak 0.89 when
  needed, the whole file in a `float[]` in memory ("audio too large for memory" on long files), and
  resampling to 44.1 kHz with a boxcar filter and linear interpolation. Ours keeps: chunked rendering
  (no whole-file buffer), processing at the file's own sample rate (no resampler), and the limiter
  instead of the post-render gain (a gain pass would need the whole output first). Adopted: writing
  to a `.part`-style temporary file and renaming at the end (see F2/F3), because the recordings list
  shows every `.wav` in the directory (`recordings_screen.dart:51-54`), so a half-written or crashed
  `echo_*.wav` would otherwise appear, play and share as a broken file.
- Sim: render a 2 s tone burst and a speech-like noise file; gates: output finite, peak ≤ limiter
  ceiling, tail length within bounds, deterministic (two runs byte-identical), feedback 0 + reverb 0
  equals input within limiter.
- Acceptance: `SRC=offline_sim.cpp sh tools/dsp_sim/run.sh` ALL PASS.

#### Step F2 — [NATIVE] Android: picker, decode, render
Files: new `android/app/src/main/kotlin/com/dailightstudio/echomic/FileEchoPlugin.kt`,
`MainActivity.kt`, `jni_bridge.cpp`, `android/app/src/main/cpp/CMakeLists.txt` (only if a new .cpp is
needed; prefer header-only).
- Separate plugin and channel (`com.dailightstudio.echomic/file_echo`) implementing `FlutterPlugin`,
  `ActivityAware`, `PluginRegistry.ActivityResultListener`; register in `MainActivity.kt:9` next to
  `AudioEnginePlugin()`. Do not touch the live engine plugin.
- `pick` → `ACTION_OPEN_DOCUMENT`, type `audio/*`; returns `{uri, name, durationMs}` (duration from
  `MediaMetadataRetriever`) or null. No storage permission needed.
- `render {uri, maxSeconds, delayMs, feedback, tone, reverbMix}` on a worker thread:
  `MediaExtractor` + `MediaCodec` to PCM, convert to float, up to `maxSeconds` of input, chunked
  through JNI into `OfflineFx`, then the tail, written to `cacheDir/echo_render.tmp` and moved to
  `recordingsDir()/echo_<stem>.wav` only after the writer closes (reuse the unique-name logic at
  `AudioEnginePlugin.kt:197-201`). Progress and result via an
  EventChannel (`{type: progress, p}` / `{type: done, path}` / `{type: error, code}`), `cancel`
  and errors delete the temporary file; plugin start deletes a leftover one. Refuse while the live engine is recording (free-space check as
  `:193-196`).
- Acceptance: `flutter build apk --debug`; manual: an MP3, an M4A and a WAV each render; cancel
  leaves no file; the recordings list opened during a render shows no `echo_` entry until done.

#### Step F3 — [NATIVE] iOS: picker, decode, render
Files: `ios/Runner/DspBridge.h`, `DspBridge.mm`, `ios/Runner/AudioEnginePlugin.swift`,
`ios/Runner/AppDelegate.swift`.
- Bridge `ofx_create/destroy/prepare/process/tail_frames` like `pc_*`.
- No new Swift file (pbxproj): add a `FileEchoPlugin` class at the bottom of
  `AudioEnginePlugin.swift`, registered in `AppDelegate.swift` the same way `AudioEnginePlugin` is,
  same channel name and event contract as F2. `UIDocumentPickerViewController(forOpeningContentTypes:
  [.audio], asCopy: true)`; decode with `AVAudioFile` reading in chunks in its processing format
  (float), render through `ofx_*`, write WAV with `AVAudioFile` (linear PCM 16-bit settings) to
  `NSTemporaryDirectory()` and move it into the recordings directory only when done (same reason as
  F1; delete it on cancel or error).
  Files that cannot be opened (DRM) return `error {code: unreadable}`.
- Acceptance: CI `ios` job; device check in section D.

#### Step F4 — Dart: entry point, gate, progress, analytics
Files: new `lib/file_echo.dart`, `lib/recordings_screen.dart`, `lib/home_screen.dart` (pass current
settings), `lib/analytics.dart`, new `test/file_echo_test.dart`.
- Entry: an extended FAB "파일에 에코 넣기" on the recordings screen (`recordings_screen.dart:227`,
  Scaffold) and in the empty state (`:289`). Disabled while echo is running (same rule as the
  library button, `home_screen.dart:781`).
- Flow: pick → a sheet with the current preset chips (premium ones gated by `requirePremium`) and the
  file length → if the file is longer than 60 s and not premium, offer "처음 1분만 만들기" or the
  premium sheet → progress dialog with cancel → reload the list, scroll to the new file, offer share
  via `shareRecording(path, 'file_echo')`.
- `maxSeconds` = premium (checked at start) ? 600 : 60.
- Analytics: `file_echo {file_echo_result: done|cancel|error|unreadable, len_bucket, premium}`.
- Tests: pure helpers (len bucket, maxSeconds choice, output-name display in `_title`); widget test
  with a fake channel: non-premium + 3-minute file shows the 1-minute choice.
- Acceptance: `flutter analyze`, `flutter test`.

### Docs

#### Step D1 — privacy and store texts in the repo
Files: `docs/privacy.html`, `docs/store_listing.md`, `store/listing.json`, `store/iap.json`.
- `privacy.html`: files chosen for "파일에 에코 넣기" are read and processed only on the device and
  saved only where the user can see them; the safe-volume check plays a short sound and listens to the
  mic on the device only; analytics list (`:18`) adds safe-volume result, pitch score range, premium
  and rewarded-ad events. Rewarded ads use the same ad SDK and consent already described.
- `iap.json`: new `name`/`desc`/`review_note` for `remove_ads` as Premium (our own copy; review note
  says where the sheet is and that the rewarded unlock is optional and temporary). `krw` = owner's
  price.
- `store_listing.md` / `listing.json`: new feature lines written by us (no competitor phrasing).
- Acceptance: text review only.

### Adopt where theirs is better (owner 2026-12-21: "우리거 보다 좋으면 적극 반영")

Re-check of table rows 13-15 and APK §4, §8, §9 against what we ship. Kept as ours: howl test
(their harmonic test misfires on pure tones, see 1.0.8 15F), safe gain (no real ring-out), score
model (same shape), file echo. Adopted below, each in our own design and copy:

#### Step L1 — latency per output, shown to the user (theirs: §4 burst test + per-output chip)
After 1.0.8 step 13. Reuse the step 13 bulk-delay estimate (no extra click sound) and expose
`getRoundTripMs()` on both bridges; store per output key (same key as S4). Show "지연 약 N ms" under
the output label; on Bluetooth add one line that the delay comes from Bluetooth and wired/LE Audio
is lower (47 BT users in 30 days asked this). Fallback if 13 is cut: their 5 ms 2 kHz burst, -6 dB
below their 0.7 amplitude, only on user tap. Analytics `latency {output, ms_bucket}`.

#### Step H1 — howl guard strength 3 levels (theirs: §2 Gentle/Balanced/Aggressive)
After 1.0.8 step 15. Map 약/보통/강 to our guard's parameters (notch count limit and trim per
detection), default 보통 = today's behaviour so nothing changes for users who don't touch it. Sim
gate: each level runs the speaker_sim matrix; 강 must howl in fewer cells than 보통, 약 must cost
less voice distortion than 보통. Pref + `settings_change` analytics.

#### Step C3 — score sheet celebration on a new best (theirs: §8 result effect)
Light confetti/animation in the C2 sheet only when `best == 1`; respects reduced-motion. Dart only.

#### Step N1 — disk full on save (theirs: `save_no_space`; ours has no handling)
Recorder and file-echo writers: catch out-of-space, delete the partial file, show a clear message,
analytics `save_fail {reason: no_space|other}`. Check free space before file echo starts.

### Sing-along with MR (owner decision 2026-12-21, reverses the 12-17 "no in-app accompaniment" call)

Why: "녹음해서 보내는데 mr 이 없으면 이상하잖아". Today the MR plays in YouTube/Melon, so our recording
(post-limiter engine output: `recorder_.push` at `audio_engine.cpp:283`, iOS tap on `limiter` at
`AudioEngine.swift:513`) contains voice only, and in speaker mode the platform AEC removes the music
the mic picks up. Fix: the MR is played **by our engine**, mixed digitally into the speaker output and
into the recording, never through the mic chain.

First-cut scope: import a local audio file (mp3/m4a/wav required; aac/flac best effort; ogg Android
only), play/pause/seek, MR volume slider, MR mixed into speaker output and recording, MR not through
echo/reverb/EQ/gate/suppressor (voice keeps all effects), MR runs on the session clock and pauses when
the session stops. Easy import (owner follow-up 2026-12-21): system picker (Drive/iCloud/Downloads),
share sheet / "open with", "내 폰 노래", and an in-app recent-MR library. No bundled MRs.
Later (not in this cut): lyrics `.lrc`, A-B loop, speed, key change, vocal removal, stereo output,
manual sync slider (unless the D check below requires it), playback capture of other apps (spike M9).

#### Design decisions

- **Where the MR is mixed.** Android (`runDsp`, `audio_engine.cpp:243-291`): after the master block
  (`:274-279`) and before `comp_.limit` (`:282`), so the existing limiter is the final ceiling on
  voice + MR. The suppressor (`:269`) and the 1.0.8 guard (step 16 puts it between master and limit)
  only ever see the voice. Master volume does not scale the MR (it has its own slider). iOS: a new
  `AVAudioSourceNode` for the MR feeds a new `AVAudioMixerNode` inserted between `reverb` and
  `limiter` (today `:438-441`). The MR bypasses Apple EQ/reverb, and the Apple peak limiter covers the
  sum. The output stays mono on Android (`audio_engine.cpp:78` requests `ChannelCount::Mono`), so a
  stereo MR is downmixed. On iOS the channel count follows the input (usually 1).
- **Recording alignment.** The singer sings to the MR as heard. An MR sample written to the output in
  callback N is heard `Lo` later; the voice sung against it reaches a callback `Li` later. So the
  voice in block N belongs with the MR written D = Li + Lo earlier (the round trip). **The speaker
  gets the live MR; the recording gets voice + MR delayed by D.** Both come from one history buffer
  in `mr_player.h`. D comes from:
  - Android: `getLatencyMs()` (`audio_engine.cpp:206-216`, Oboe input + output
    `calculateLatencyMillis`), refreshed every 1 s and applied only when it moves by 10 ms or more
    (avoids audible skips in the recording).
  - iOS: `inputLatency + outputLatency + 2·ioBufferDuration` (same formula as `routeInfo`,
    `AudioEngine.swift:591`), recomputed on start and on route change.
  - Speaker mode after M8 (Android): the 1.0.8 step 13 acoustic delay once locked.
  - Each platform has a constant `kMrSyncTrimMs` (start 0), set from the D loopback check.
  - Clamp D to 0..500 ms. Whether Bluetooth latency is reported correctly is **unverified**; the D
    loopback check is the gate.
- **Decoder (shared with file echo).** Decoding streams in chunks and never holds the whole file.
  Android: M4 adds `PcmDecoder.kt` (`MediaExtractor` + `MediaCodec`, seekable); F2 must use this
  class instead of decoding inline. iOS: `AVAudioFile` chunked reads, the same as F3. F1
  (`offline_fx.h`) is unaffected. Decoded PCM is downmixed to mono and pushed into a lock-free ring at
  the **file** rate; the audio thread resamples to the stream rate, so a route change that changes the
  stream rate needs no re-decode or seek.
- **Sample-rate conversion.** Windowed-sinc polyphase resampler in `mr_player.h` on the audio thread:
  16 zero-crossings per side, 256 phases with linear phase interpolation, Kaiser window, cutoff
  0.46·min(fileRate, streamRate), fixed-point 32.32 phase step (no drift). File rates up to 2× the
  stream rate; higher returns `unsupported_rate`. Equal rates copy exactly.
- **Speaker mode: AEC and the howl guard never touch the MR.** The MR is added after the mic chain,
  so the platform AEC (which processes mic input only), `feedback_suppressor.h` and the 1.0.8 guard
  cannot duck, notch or cancel it. What remains is MR **bleed** into the mic:
  - iOS: VPIO's reference is the engine output, which includes the MR node, so bleed is cancelled.
    The MR is our own output, so the "other audio" ducking setting (`:331-340`) should not apply to
    it. **Unverified**; see the D checks.
  - Android: whether the VoiceCommunication AEC references our `Usage::Game` stream varies by device
    and is **unverified**. Until M8, bleed the AEC leaves is echoed and may cause false suppressor
    notches on the voice. That costs quality but adds no howl risk (loop gain is unchanged).
  - M8 puts the MR into the 1.0.8 canceller reference (a clean, known reference) and stops MR bleed
    from counting as loop evidence for the guard. Interaction with plan_grow_108 steps 12b-17 is
    covered in M8. If 1.0.8 cut rule 1 removed the canceller, M8 is skipped and the app shows the
    existing earphone hint when an MR plays on the speaker.
- **iOS audio session.** No change to `configureSession` (`AudioEngine.swift:692-705`): keep
  `.playAndRecord` + `.mixWithOthers` + `.allowBluetoothA2DP` + `.defaultToSpeaker`. The MR is a node
  in our own engine, so there is no second player or session. Dropping `.mixWithOthers` would let
  another app's playback interrupt (stop) the mic session through the observer at `:714-746`. Known
  difference: on iOS another app's music is not stopped automatically. On Bluetooth the MR plays over
  A2DP and the mic stays built-in, as today; HFP stays off (16 kHz mono would ruin the MR).
- **Android audio focus.** Today the app requests no focus (no `AudioFocus` in the Kotlin sources).
  On MR play request `AUDIOFOCUS_GAIN` (`USAGE_MEDIA`/`CONTENT_TYPE_MUSIC`) so Melon/YouTube pause. On
  `LOSS`/`LOSS_TRANSIENT` (call, another player) pause the MR only; the mic session behaves as today.
  Ignore `CAN_DUCK`. Abandon on pause, unload and session end. Android 12+ may fade the players of an
  app that loses focus, which could also fade our voice monitor: **unverified**; constant
  `MR_REQUEST_FOCUS` is the fallback switch (D check).
- **Session coupling.** The MR renders only inside the audio callback, so it is sample-locked to the
  session. On any session stop (user, unplug, interruption, engine error) the MR is paused at its
  position; the user presses Play again after Start. A reconnect (`onErrorAfterClose` restart) keeps
  the ring and position; `prepare` only re-plans the resampler. Load/unload is disabled while
  recording; seek and pause are allowed.
- **Import and library.** Every import path copies the file into app storage (Android `filesDir/mr/`,
  iOS `Application Support/mr/` excluded from backup) as `<uuid>.<ext>`, written to a temporary name,
  renamed on success, then probed with the platform decoder. Reasons: playback always reads a plain
  path; items persist without SAF persistable grants; the iOS `asCopy` temp copy would be purged. Dart
  keeps the index (title, duration, added/last used). Per-file cap 200 MB; free-space check before
  copying (size + 50 MB); above 1 GB total show a delete hint, never auto-delete.
- **Free vs. premium (OWNER DECISION).** Suggestion: MR playback, all import paths and the recent list
  stay **free** — they fix a complaint about the core use (recordings to share), and every shared
  recording with music is an install surface. Later premium candidates: lyrics `.lrc`, A-B loop,
  speed, key change. Nothing in M1-M8 calls `requirePremium`.
- **CPU budget.** Audio thread: at most 64 multiply-adds per output sample for the resampler
  (≤ 3.1 M/s at 48 kHz, worst case 2:1 down), plus history write, mix and a second limiter for the
  recording mix. Gate on the lowest-end Android phone: audio callback thread +≤ 2 percentage points
  of one core, `mr-decode` thread ≤ 3 pp average (`adb shell top -H`, as 1.0.8 step 16). iOS mixes
  the recording on the tap thread, not the render thread. M8 adds about 25% of the canceller's cost
  while an MR is loaded.
- **Order.** M1 any time (parallel with F1). Android M2 → M3 → M4; F2 after M4, reusing `pickUri`
  (M2) and `PcmDecoder` (M4). iOS M5 → M6; F3 may reuse M5's picker. M7 after M4 (iOS hidden by
  `mrSupported` until M6). M8 only after 1.0.8 steps 15+16 are on main and M3 is merged. M9 any time;
  spike only, no merge. Whether MR ships in 1.0.9 or its own release is an owner decision;
  recommendation: ship Android once M1-M4 + M7 pass the D checks, even if iOS slips.

#### Step M1 — [NATIVE] `mr_player.h` + `mr_sim.cpp` (not wired)
Files: new `android/app/src/main/cpp/mr_player.h`, new `tools/dsp_sim/mr_sim.cpp`.
- `class MrPlayer`, all fixed arrays allocated in the constructor: mono file-rate ring 2^17 floats
  (about 2.7 s at 48 kHz), stream-rate mono history 2^17 floats, resampler table, and a
  `Compressor recLimiter_` (`compressor.h`: `prepare` `:10`, `limit` `:66`) for the recording mix.
- Control thread: `prepare(int streamRate)` (re-plans the resampler, clears history, keeps ring and
  position); `load(int fileRate, int64_t durationFrames)` (resets everything, sets `loaded_`);
  `unload()`; flush (load/unload) and history clear (prepare) are generation counters in the
  control seqlock, so several control calls before one audio block each take effect, and `load`/
  `unload` hand the whole ring back to the producer at once (`freeFrames()` is full right after
  `load` while stopped; the M4 prefill relies on it); atomics `setPlaying(bool)`, `setVolume(float 0..1)` (20 ms smoothing),
  `setRecordDelayFrames(int)`.
- Producer (decoder thread): `int freeFrames()`; `int pushInterleaved(const float*, int frames,
  int ch)` (downmix Σ/ch, returns frames taken); `beginSeek(int64_t fileFrame)` (stores
  `flushAt_ = head_` and `seekPos_`, then increments `gen_` with release; the producer then pushes data
  for the new position); `markEnd()` (stores `endAt_ = head_`). No blocking, no handshake; the
  producer waits for space.
- Audio thread: `render(float* out, int frames, int ch, int64_t t)` **overwrites** `out` with
  MR·volume·fade (mono copied to every channel) and appends the mono block to the history at absolute
  stream time `t`. On a `gen_` change: tail = `flushAt_`, position = `seekPos_`, reset resampler, 5 ms
  fade-in. Pause/resume use a 5 ms fade. Paused or not loaded → zeros, history still advances.
  Underrun → zeros and `underruns_++`. Reaching `endAt_` → `playing_ = false`, `ended_ = true`.
- `readAt(float* out, int frames, int ch, int64_t t0)` copies history [t0, t0+frames); anything
  outside the written window (older than history − 4096 frames, or not yet written) is zeros.
  `mixRecord(float* voice, int frames, int ch, int64_t t)` = voice += `readAt(t − D)`, then
  `recLimiter_.limit`. Callable from the iOS tap thread (single reader, reads only old history).
- `int64_t positionMs()` (consumer-published atomic), `int state()` (0 none, 1 paused, 2 playing,
  3 ended, 4 error = loaded but unplayable at the current stream rate after `prepare` returned false;
  `prepare` with a usable rate recovers), `uint32_t underruns()`. Non-finite input is written as 0. No allocation, locks or logging
  in `render` / `readAt` / `pushInterleaved`.
- Sim gates (PASS/FAIL, nonzero exit on fail):
  1. Equal rates, volume 1: output byte-identical to the input.
  2. 1 kHz sine at 44.1→48, 48→44.1 and 22.05→48 kHz: THD+N ≤ -70 dB. 18 kHz at 44.1→48: within
     1 dB. 23 kHz tone at 48→44.1: ≤ -60 dB.
  3. 600 s at 44.1→48 consumes exactly 600·44100 ± 1 file frames; `positionMs` error ≤ 1 ms.
  4. Seek: no sample of the old position after the next consumer block (ramp test signal proves
     continuity); max step at the seek point ≤ 0.01.
  5. Pause/resume: no step > 0.01; position frozen while paused.
  6. Producer stall: zeros, underrun counted, no position jump > one block on resume.
  7. `readAt(t − D)` equals the `render` output from D frames earlier for D ∈ {0, 1, 480, 14400};
     out-of-window reads are zeros.
  8. Two-thread stress, 60 s sim time: producer random chunk sizes and random seeks, consumer blocks
     96/192/1024; the ramp shows no reordering.
  9. CPU: µs per 192-frame block at 44.1→48 (reported).
  10. play A → stop → load B (stopped) → prepare → play (0 or 3 paused blocks between): only B, from
      its start, exact position; `freeFrames()` is the whole ring right after `load`.
  11. Same after A ended (the end must not stick to B).
  12. End of track: state Ended, position == length, zeros afterwards.
  13. `prepare` that makes the file unsupported (96 kHz file, 44.1 kHz stream): returns false, state 4,
      exact silence from block 0 (the new stream starts from silence, no declick from the old stream's last
      output; position frozen, even when the stream stopped before its fade-out rendered); recovers when
      prepared with a usable rate.
  14. Load (twice) right after an unapplied seek: the newest file plays from 0; a later seek applies.
  15. Stream stopped before the fade-out rendered, then `prepare`: the first block is exact zeros, position
      frozen (`prepare` is the stream restart marker: gain 0, last output 0; a playing MR fades in from 0).
  16. Full ring, streams stopped, `beginSeek`: `freeFrames()` is the whole ring and `positionFrames()` is the
      target at once (seek releases the ring like `load`).
  17. A block in flight from before `load` reaches the end of A: the later `load` + `setPlaying(true)` survive
      (end-of-track writes check the flush generation). Documented residual: `load`/`unload`/`beginSeek`
      hand back the ring while a block that began earlier may still read it (one chunk can play garbled old
      samples), and a few instructions remain between the generation check and the `playing_` store.
  Gate 3 is now exact (rational 32.32 step with remainder): consumed == 600·44100.
- Acceptance: `SRC=mr_sim.cpp sh tools/dsp_sim/run.sh` ALL PASS. No app files change.

#### Step M2 — [NATIVE] Android: import plugin, share/open-with, device songs
Files: new `android/app/src/main/kotlin/com/dailightstudio/echomic/MrImportPlugin.kt`,
`MainActivity.kt`, `android/app/src/main/AndroidManifest.xml`.
- `MrImportPlugin` implements `FlutterPlugin`, `ActivityAware`, `ActivityResultListener`,
  `NewIntentListener`, `RequestPermissionsResultListener`. MethodChannel
  `com.dailightstudio.echomic/mr_import`, EventChannel `.../mr_import_events`. Register it in
  `MainActivity.kt:9` after `flutterEngine.plugins.add(AudioEnginePlugin())` (`AudioEnginePlugin`,
  `:28`, is not ActivityAware).
- `importUri(uri)` on a worker thread: free-space check → `ContentResolver.openInputStream` →
  `mr/.part` → rename to `<uuid>.<ext>` (ext from MIME or display name). Probe: `MediaExtractor` must
  find an `audio/*` track, else delete and return `unreadable`. Title = `OpenableColumns.DISPLAY_NAME`
  without extension; duration via `MediaMetadataRetriever`. Result `{id, file, title, durationMs,
  bytes}` or `{error: unreadable|no_space|too_large}`.
- `pick`: `ACTION_OPEN_DOCUMENT`, `CATEGORY_OPENABLE`, type `audio/*`, `EXTRA_MIME_TYPES` [mpeg, mp4,
  x-m4a, aac, wav, x-wav, flac, ogg]. Covers Downloads, Drive and file managers through their
  DocumentsProviders. Imports, or returns null on cancel.
- `pickUri`: returns `{uri, name, durationMs}` without copying — for F2, so F2 does not build its own
  Activity plumbing.
- `deviceSongs`: request `READ_MEDIA_AUDIO` (API 33+) or `READ_EXTERNAL_STORAGE` (≤ 32); query
  `MediaStore.Audio.Media.EXTERNAL_CONTENT_URI` (`_ID, TITLE, ARTIST, DURATION, MIME_TYPE, SIZE`),
  `DURATION ≥ 30000`, `DATE_ADDED DESC`, limit 500. Returns `{granted, items}`.
  `importDeviceSong(id)` → `importUri` of the content URI. `list` / `delete(file)` for `mr/`.
- Share / open-with: add two intent filters to `MainActivity` after the MAIN filter
  (`AndroidManifest.xml:35-38`): `SEND` + `DEFAULT` + `mimeType="audio/*"`; `VIEW` + `DEFAULT` +
  `scheme="content"` + `mimeType="audio/*"`. Handle in `onAttachedToActivity` (cold) and `onNewIntent`
  (`launchMode="singleTop"`, `:26`): read `EXTRA_STREAM` or `data` → `importUri` → emit
  `{type: imported, ...}` or `{type: import_error, code}`, held until `onListen`. Then replace the
  activity intent with a plain MAIN intent so a recreate does not re-import.
- Manifest permissions next to `:3-7`: `READ_MEDIA_AUDIO`; `READ_EXTERNAL_STORAGE` with
  `android:maxSdkVersion="32"`.
- Acceptance: `flutter build apk --debug`. Manual: pick from Downloads and Google Drive; share an mp3
  from Files and from a KakaoTalk file message, cold and warm (event arrives once); `deviceSongs` on
  13+ and ≤ 12, denial gives `granted:false`; a renamed .txt gives `unreadable` and leaves no file.

#### Step M3 — [NATIVE] Android engine: mix into output and recording (no decoder yet)
Files: `audio_engine.h`, `audio_engine.cpp`, `jni_bridge.cpp`, `AudioEnginePlugin.kt` (externals and
level map only).
- `audio_engine.h`: `#include "mr_player.h"` after `#include "pitch_corrector.h"` (`:21`). After
  `Recorder recorder_;` (`:135`) add `MrPlayer mr_;`, `std::vector<float> mrLive_, recMix_;`,
  `int64_t renderFrames_ = 0;`. Public wrappers after `recordingStopReason()` (`:69`): `mrLoad`,
  `mrUnload`, `mrSetPlaying`, `mrSetVolume`, `mrBeginSeek(ms)`, `mrFreeFrames`, `mrPush`, `mrMarkEnd`,
  `mrPositionMs`, `mrState`, `updateMrRecordDelay()`. `updateMrRecordDelay()` takes `lifecycleLock_`,
  computes D from the same stream latencies as `getLatencyMs` + `kMrSyncTrimMs`, clamps 0..500 ms,
  applies only when changed ≥ 10 ms.
- `openStreams`: after `tuner_.prepare(...)` (`:162`) `mr_.prepare(sampleRate_);` (handle the false
  return: the file is above 2x the stream rate, `mr_.state()` becomes 4; emit `{type: mr, error:
  unsupportedRate}` and let the UI offer unload); size `mrLive_`
  and `recMix_` like `scratch_` (`:169-170`); after `speakerAecActive_.store(aec)` (`:189`) set the
  initial D through a no-lock helper (the lock is already held there).
- `runDsp`, current `:281-283`:
  ```
      comp_.limit(buf, sampleCount);
      recorder_.push(buf, sampleCount);
  ```
  becomes:
  - If the MR is idle: exactly these two lines (earphone and speaker paths stay bit-exact). "Idle"
    is not `!mr_.loaded()`: after `unload()` the player still fades out / declicks for up to 5 ms,
    so keep the render branch while a fade is active (add `MrPlayer::rendering()` or hold the branch
    for ~10 ms after the state drops to 0), otherwise unload clicks.
  - Else: (1) compute the meter RMS on `buf` now (voice only); (2) `mr_.render(mrLive_.data(),
    numFrames, channels, renderFrames_)`; (3) copy `buf` → `recMix_`, `mr_.mixRecord(recMix_.data(),
    numFrames, channels, renderFrames_)`, `recorder_.push(recMix_.data(), sampleCount)` (returns at
    once when not recording); (4) `buf[i] += mrLive_[i]`, `comp_.limit(buf, sampleCount)`; (5) skip
    the post-limiter RMS block (`:285-290`).
  - Review fixes (commit "restart fade from silence ..."): the meter is measured once for both branches
    (voice only, after master gain, before the limiter). The MR follows the voice's master stage, live and
    recorded: master volume and, in speaker/AEC mode, `kSpeakerMasterCap` (0.7), as a per-block linear
    ramp (`mixRecord(..., g0, g1)`), so the recording keeps the balance the singer heard and the MR
    cannot eat the AEC's headroom. `prepare` starts the new stream from silence (`lastOut_ = 0`, fade in
    from 0; no step to the old stream's last sample). D: estimate (last measurement of this path, else
    40 ms / 80 ms speaker) from stream open, replaced by the first complete (input + output) measurement,
    retried natively every 100 ms for 3 s; never changed while recording (`setRecordDelayFrames(d, true)`
    is refused), otherwise moved through a 256-frame crossfade in `mixRecord`; the 1 s tick uses
    `try_lock` and skips while a reopen holds the lifecycle lock. mr_sim gates 13/15/18 expect exact
    silence/0 at the restart, gate 19 covers freeze, crossfade and the gain ramp.
  - Both branches end with `renderFrames_ += numFrames`.
  - When 1.0.8 step 16 is present its `guard_.process` stays before this block (voice only); its
    `afc_.pushReference(out, ...)` after the output copy (`processBothStreamsReady :317-320`) then
    includes the MR — M8 handles that.
- `jni_bridge.cpp`, modelled on `nativeGetRmsLevel` (`:78`) / `nativeStartRecording` (`:164`):
  `nativeMrLoad(fileRate:Int, durationMs:Long)`, `nativeMrUnload`, `nativeMrSetPlaying(Boolean)`,
  `nativeMrSetVolume(Float)`, `nativeMrBeginSeek(Long)`, `nativeMrFreeFrames():Int`,
  `nativeMrPush(buf: ByteBuffer /*direct, native order*/, frames:Int, ch:Int):Int`
  (`GetDirectBufferAddress`, no copy), `nativeMrMarkEnd`, `nativeMrPositionMs():Long`,
  `nativeMrState():Int`, `nativeMrUpdateDelay`. Declare in `AudioEnginePlugin.kt` next to `:401-425`.
- Level map (`AudioEnginePlugin.kt:244-250`): add `"mrPos"`, `"mrState"` when the state is not 0.
- Debug-only method `mrDebugTone` (`BuildConfig.DEBUG`): pushes 10 s of 440 Hz at 44.1 kHz.
- Acceptance: `flutter build apk --debug`, `flutter analyze`; `mr_sim` and `speaker_sim` ALL PASS;
  reviewer confirms by diff the no-MR branch is unchanged code. Device: debug tone audible at the
  right pitch and present in a recording made during it; a recording without MR is unchanged.

#### Step M4 — [NATIVE] Android: streaming decoder, transport, focus, sync delay
Files: new `kotlin/.../PcmDecoder.kt`, new `kotlin/.../MrTransport.kt`, `AudioEnginePlugin.kt`.
- `PcmDecoder(path)`: `MediaExtractor` on the first `audio/*` track; `MediaCodec` synchronous, 10 ms
  dequeue timeouts; PCM16 (or float when the output format's `KEY_PCM_ENCODING` says so) → interleaved
  float. Properties `sampleRate`, `channels`, `durationUs` (after `INFO_OUTPUT_FORMAT_CHANGED`; a
  mid-stream rate change is an error). `read(dst: FloatArray): Int` frames (0 = EOF). `seekTo(us)`:
  `SEEK_TO_PREVIOUS_SYNC`, `flush()`, drop decoded frames before the target by `presentationTimeUs`.
  `close()`. Chunked; never the whole file.
- `MrTransport`: one thread `mr-decode` (`THREAD_PRIORITY_AUDIO`) with a command queue (seek/unload).
  Loop: if `nativeMrFreeFrames() ≥ 4096` decode and push through a reused direct `ByteBuffer`, else
  sleep 20 ms. Seek → `decoder.seekTo` then `nativeMrBeginSeek`. EOF → `nativeMrMarkEnd`.
  `load(path)` is itself a command on the `mr-decode` queue: stop the old decoder (no push can
  follow), `nativeMrLoad` (resets the ring, `freeFrames()` is full), open the new decoder, decode.
  The 1 s prefill is non-blocking (never waits on `freeFrames()`); `{durationMs}` is returned after
  the open, not after the prefill. `nativeMrLoad` may return 1 (unsupported rate): surface it.
- `AudioEnginePlugin.kt` methods: `mrSupported` (true), `mrLoad {path}`, `mrUnload`, `mrPlay` (false
  if the engine is not running), `mrPause`, `mrSeek {ms}`, `mrVolume {v}`. The `"stop"` case (`:126`)
  also calls `nativeMrSetPlaying(false)` and abandons focus. Polling loop (`:217-270`): every 20th
  tick while running call `nativeMrUpdateDelay()`.
- Audio focus as in the design decisions: `AudioFocusRequest(AUDIOFOCUS_GAIN)` on play behind
  `MR_REQUEST_FOCUS = true`; on loss pause and emit `{type: mr, state: paused, reason: focus}` on the
  existing event sink; abandon on pause, unload, session end. Decoder error emits
  `{type: mr, error: unreadable}`.
- Acceptance: build, `flutter analyze`. Manual on two phones (one low-end): mp3 44.1 kHz, m4a 48 kHz,
  wav 22.05 kHz play at the right pitch; seek/pause/resume click-free; MR play pauses YouTube;
  restarting YouTube pauses the MR and the voice monitor keeps sounding (if it fades, set
  `MR_REQUEST_FOCUS = false` and re-test); an incoming call pauses the MR; screen off 2 min keeps
  playing; session stop pauses the MR; CPU budget met.

#### Step M5 — [NATIVE] iOS: import (picker, Open In, music library)
Files: `ios/Runner/AudioEnginePlugin.swift` (new `MrImportPlugin` class at the bottom; no new Swift
file, which would need a pbxproj change), `ios/Runner/SceneDelegate.swift`, `ios/Runner/Info.plist`.
- Same channel and event contract as M2.
- `pick`: `UIDocumentPickerViewController(forOpeningContentTypes: [.mp3, .mpeg4Audio, .wav, .aiff,
  .audio], asCopy: true)` (Files, iCloud Drive, provider apps) → copy into `mr/`, probe with
  `AVAudioFile(forReading:)` → `unreadable` on failure.
- `deviceSongs`: after `MPMediaLibrary.requestAuthorization`, present
  `MPMediaPickerController(mediaTypes: .music)` with `showsCloudItems = false`; returns
  `{granted, imported}` instead of a list. `assetURL == nil` or `hasProtectedAsset` → `{error: drm}`
  (Dart: "Apple Music·iCloud 곡은 쓸 수 없어요"). Otherwise `AVAssetExportSession(asset:, presetName:
  AVAssetExportPresetAppleM4A)` → `mr/<uuid>.m4a`. Info.plist gains `NSAppleMusicUsageDescription`
  (Korean text).
- Open In: Info.plist `CFBundleDocumentTypes` with one entry `Audio`, `LSHandlerRank` = `Alternate`,
  `LSItemContentTypes` [`public.mp3`, `public.mpeg-4-audio`, `com.microsoft.waveform-audio`,
  `public.aiff-audio`]; `LSSupportsOpeningDocumentsInPlace` = false. Plugins are registered in
  `SceneDelegate.swift:16-18` (not AppDelegate — F3's text saying AppDelegate is wrong). There handle
  `connectionOptions.urlContexts` (cold) and add `scene(_:openURLContexts:)` (warm); both forward to a
  static `MrImportPlugin.shared`, which copies from Inbox into `mr/`, deletes the Inbox file and emits
  the M2 events (held until `onListen`). A share extension is out (new target).
- Acceptance: CI `ios` job. Device checks in D.

#### Step M6 — [NATIVE] iOS engine: MR node, decoder, record mix
Files: `ios/Runner/DspBridge.h`, `DspBridge.mm`, `AudioEngine.swift`, `AudioEnginePlugin.swift`.
- Bridge: mirror the `pc_*` block (`DspBridge.h:14-24`, relative include pattern in `DspBridge.mm`) as
  `mr_create/destroy/prepare/load/unload/set_playing/set_volume/set_record_delay/begin_seek/
  free_frames/push/mark_end/render/mix_record/position_ms/state`. `mr_prepare` and `mr_load` return
  their status (false / 1 = file above 2x the stream rate): the plugin surfaces it, and state 4 is
  shown like an unreadable file.
- `AudioEngine.swift`:
  - Next to `tuner` (`:174`): `private let mr: OpaquePointer = mr_create()`,
    `private let preLimitMix = AVAudioMixerNode()`, `private var mrNode: AVAudioSourceNode?`.
    `deinit { pc_destroy(tuner) }` (`:291`) adds `mr_destroy(mr)`.
  - `attachPersistentNodesIfNeeded` (`:599-605`) attaches `preLimitMix`.
  - `start()`: after the `pc_*` prepare (`:369-386`) `mr_prepare(mr, Float(sampleRate))`; allocate an
    MR scratch next to the DSP scratch; create `mrNode` like `source`; its block calls
    `mr_render(mr, mrScratch, count, channels, Int64(timestamp.pointee.mSampleTime))` then
    de-interleaves, and sets `isSilence` when the state is 0. Connections (`:438-441`):
    `source→eq→reverb→preLimitMix (bus 0)`, `mrNode→preLimitMix (bus 1)`,
    `preLimitMix→limiter→mainMixer`. After the ring bound (`:449-451`) `mr_set_record_delay` with
    `(inputLatency + outputLatency + 2·ioBufferDuration)·sr` + `kMrSyncTrimMs`; recompute in the
    route-change handler.
  - `internalStop` (`:613-649`): detach `mrNode` like the source node, `disconnectNodeOutput
    (preLimitMix)` next to `:633-635`, `mr_set_playing(mr, false)`. `resetLocalState` (`:654-665`)
    clears `mrNode`.
  - `configureSession` (`:692-705`): no change.
- Recording (`startRecording` `:472-521`): if the MR state is not 0 at record start, install the tap
  on `reverb` (voice only) instead of `limiter` (`:512-515`); keep `recTapNode` so `stopRecording`
  (`:552-562`) removes the right tap. In `writeTapBuffer` (`:525-548`), before `file.write`:
  interleave into a buffer preallocated in `startRecording`, `mr_mix_record(mr, buf, n, ch,
  Int64(when.sampleTime))`, de-interleave, write; `writeTapBuffer` gains the `when` parameter. Without
  an MR the recording path is unchanged.
- **Spike gate first (DEBUG log):** for 10 s log the tap `when.sampleTime` against the last `mrNode`
  render `mSampleTime`. They must differ by a constant within one IO buffer. If not, fall back to
  `hostTime`: `mr_render` also records (`mHostTime`, `mSampleTime`) pairs and the tap maps
  `when.hostTime` to MR sample time by linear interpolation. Build the fallback only if the spike
  fails.
- Decoder: serial `DispatchQueue` `mr-decode` (`.userInitiated`); `AVAudioFile(forReading:)` in its
  processing format, 4096-frame reads, Swift mono downmix into a preallocated array, `mr_push`; sleep
  20 ms when free space < 4096 frames. Seek: set `framePosition`, then `mr_begin_seek`. EOF:
  `mr_mark_end`.
- `AudioEnginePlugin.swift`: same `mr*` methods as M4, `mrSupported` true; the level dict (`:218`)
  adds `mrPos`/`mrState`. Interruption already stops the engine (`AudioEngine.swift:714-746`), which
  pauses the MR.
- Acceptance: CI `ios` job plus the spike log result in the PR. Device checks in D.

#### Step M7 — Dart: MR card, library, import entry points, analytics
Files: new `lib/mr.dart`, `lib/audio_engine.dart`, `lib/home_screen.dart`, `lib/analytics.dart`,
new `test/mr_test.dart`.
- `mr.dart`: `MrLibrary` (prefs key `mrIndex`, list of `{file, title, durationMs, addedAt,
  lastUsedAt}`; `reconcile()` against native `list` drops missing files; sorted by `lastUsedAt`; total
  > 1 GB shows a delete hint). `MrController` (`ChangeNotifier`): loaded item, state, `positionMs`
  (from the `mrPos`/`mrState` fields of `audioEvents`, `audio_engine.dart:28`), duration, volume
  (prefs `mrVolume`, default 0.8). It also listens to `mr_import_events`: an external import is added
  to the library and loaded (unless recording), with a snackbar "MR을 불러왔어요".
- `audio_engine.dart`: wrappers next to `setEchoTone` (`:79-80`): `mrSupported`, `mrLoad(path)`,
  `mrUnload`, `mrPlay`, `mrPause`, `mrSeek(ms)`, `mrVolume(v)`.
- `home_screen.dart`: an MR card after the pitch panel block (`:924-930`), before the settings `Card`,
  shown only when `mrSupported`. Empty state: "MR 넣기" opens a sheet with "최근 MR" (tap to load,
  swipe to delete), "파일에서 고르기" (`pick`), "내 폰 노래" (Android: searchable list from
  `deviceSongs`; iOS: system picker), and the line "MR 파일은 이 폰 안에만 저장돼요". Loaded state:
  title; play/pause enabled only while `_running` (else hint "먼저 시작을 눌러 주세요"); seek slider
  with mm:ss; "MR 볼륨" `_SliderTile` (`:1214`); close (unload). Load and close disabled while
  recording.
- Pitch score: skip the C2 result sheet for a session in which the MR played while the output was
  `speaker` (bleed can steer the detector).
- Analytics: `mr_import {mr_src: pick|device|share|open, mr_result: ok|cancel|unreadable|drm|no_space|
  denied, ext}`; `mr_play {output}` once per session; `record_stop` gains `mr: 0|1`. Register the new
  dimensions in O3.
- Tests: reconcile, sort, size hint, mm:ss; an import event adds to the library; widget tests with a
  fake channel — play disabled when not running, load disabled while recording, card hidden when
  `mrSupported` is false.
- Acceptance: `flutter analyze`, `flutter test`.

#### Step M8 — [NATIVE] MR in the 1.0.8 canceller reference without feeding the guard (after 1.0.8 steps 15+16 and M3)
Files: `android/app/src/main/cpp/afc.h`, `audio_engine.cpp`, `tools/dsp_sim/speaker_sim.cpp`.
- Why: after M3, step 16's `afc_.pushReference(out, numOutputFrames)` includes the MR. That is wanted
  (the canceller removes MR bleed; broadband MR helps the step 13 delay lock). The problem:
  `fbShareDb()` (Σŷ²/Σmic²) then counts predicted MR bleed as loop evidence, and step 15's guard
  (hot ≥ 0.7 AND share ≥ -6 dB) could trim the voice while a loud MR plays.
- `afc.h`: add `pushReference(const float* out, const float* voiceOnly, int frames)` writing a second
  fixed ring; `fbShareDb` uses ŷ_v = Σ w_k·refVoice[n−D−k], evaluated on every 4th sample (statistics
  only). The existing one-argument call writes the same data to both rings, so 1.0.8 sim output stays
  byte-identical.
- `audio_engine.cpp`: when `mr_.loaded()`, copy the pre-MR voice block (before step 4 of the M3 block)
  into a preallocated `voiceOut_` and pass it as `voiceOnly` in the `processBothStreamsReady` call. In
  speaker mode, while the step 13 estimator is locked, D for the recording mix = the canceller's delay
  (getter added by S1).
- Sim (new "MR" section in `speaker_sim.cpp`): seeded music-like MR (harmonic chords and noise hits,
  -12 dBFS) mixed into the speaker path after the chain. Gates: (1) MR bleed in the mic reduced
  ≥ 15 dB (median, dense rooms) after 3 s; (2) guard events == 0 with the MR playing, on `noPath` and
  on a path at L = msg − 3 dB, voice singing the MR's notes; (3) 1.0.8 step 12 gate 5 (voice
  distortion) still passes with the MR; (4) added stable gain with MR ≥ without MR − 1 dB; (5) legacy
  and 1.0.8 sections byte-identical.
- iOS: no change (step 17's `fc_push_reference` already gets the voice-only scratch; VPIO removes MR
  bleed) — checked in D.
- Acceptance: sim ALL PASS, build, plus 1.0.8 step 16 device checks 1, 2 and 5 repeated with an MR.

#### Step M9 — Spike, no merge: capture other apps' playback (Android `AudioPlaybackCapture`)
One time-boxed coder run on a branch; output is a short note with numbers.
- Mechanism: `AudioPlaybackCaptureConfiguration` (API 29+) on a `MediaProjection`. Captures players
  with usage `MEDIA`, `GAME` or `UNKNOWN`. An app opts out with `android:allowAudioPlaybackCapture=
  "false"` or `setAllowedCapturePolicy`; apps targeting < 29 are not capturable by default.
- Measure per app whether capture works: YouTube, YouTube Music, Melon, Genie, FLO, Spotify, Samsung
  Music. **All unverified.** Streaming/DRM apps may opt out, in which case the feature has no source.
- Consent UX: system MediaProjection dialog in **every** session; on Android 14+ the token is
  single-use; whether audio capture works under the 14+ "share one app" choice is unverified; a
  cast/privacy indicator shows while capturing.
- Manifest and policy: FGS type `mediaProjection` + `FOREGROUND_SERVICE_MEDIA_PROJECTION` (API 34),
  started after consent and before `getMediaProjection`; our service (`AndroidManifest.xml:47-50`,
  today `microphone`) would declare `microphone|mediaProjection`. Play Console FGS declaration with a
  demo video. Recording streamed songs raises content/IP questions; no listing wording may promote
  it. **Owner decision.**
- Alignment: the captured stream has its own unknown delay, and the other app also plays the song
  acoustically; in speaker mode that bleed is not in our reference unless the capture feeds the
  canceller.
- Deliverable: debug screen (consent, capture 10 s per app to WAV, click-based offset vs. the mic),
  the per-app table, a policy reading, go/no-go.
- iOS: no in-app equivalent. The only route is a ReplayKit broadcast upload extension (new target →
  pbxproj change, user starts it from Control Center, protected content muted). Not planned;
  unverified whether it captures Melon/YouTube audio.

#### MR device checks (add to section D before release)
- **Loopback alignment (gate for D):** wired external speaker, then a Bluetooth speaker; raw mode,
  echo feedback 0, reverb 0; MR = a locally generated 120 bpm click WAV (not committed). Record 20 s
  with the phone mic near the speaker. Pass: in the WAV the mic-path click and the MR click are within
  ±15 ms (wired) and ±30 ms (BT), both platforms. Otherwise set `kMrSyncTrimMs` per platform; if BT
  error varies by device, the owner decides on a sync slider.
- Earphones (wired and BT earbuds): sing 60 s with the MR; the recording sounds in time.
- Speaker mode, MR at 80%, sing 60 s: the recording's MR is clean (no doubled/echoed MR), the voice is
  not audibly notched, no howl sooner than without the MR; iPhone on iOS 16 and 17: MR not ducked.
- Import: Android Downloads, Drive, KakaoTalk share (cold and warm), "내 폰 노래" on 13+ and ≤ 12;
  iOS Files/iCloud, Open In from Files and KakaoTalk ("다른 앱으로 열기"), a synced local song, an
  Apple Music song (must show the DRM message). The recent list survives an app restart.
- Transport: seek/pause/resume click-free; screen off 2 min keeps playing; unplug or interruption
  stops the session and pauses the MR; Play after Start resumes at the same position.
- Focus (Android): YouTube pauses on MR play; YouTube resumed → MR pauses, voice monitor stays; an
  incoming call pauses the MR.
- CPU budget on the low-end Android phone; recording overruns = 0 in a 10-minute MR recording.
- No MR loaded: earphone and speaker sessions and recordings sound unchanged on both platforms.

#### Unverified (MR)
- Android: whether the VoiceCommunication AEC references our `Usage::Game` output (cancels MR bleed
  before M8).
- Android: whether Oboe latency includes Bluetooth delay.
- Android 12+: focus-loss fade of our own stream.
- iOS: tap/render `sampleTime` equality (M6 spike).
- iOS: VPIO behaviour with our own MR node (no ducking).
- KakaoTalk share MIME types (Android may send a non-`audio/*` type; iOS needs an "Open In" path).
- Per-app playback-capture policy (M9).
- How many users own MR files at all: most Korean users stream MR (YouTube, karaoke apps). Watch
  `mr_import` volume after release.

#### Owner decisions needed (MR)
- MR + import free, later lyrics/A-B/speed/key premium (suggested).
- Ship MR inside 1.0.9 or as its own release; Android first if iOS slips (suggested).
- Whether to pursue playback capture (M9) at all, given consent-every-session UX and content/IP risk.
- Sync slider, only if the loopback check fails on Bluetooth.

Still cut: Wi-Fi listen, DAF, free limits stay cut for the reasons above.

---

## O. Console and store work (orchestrator / owner, not coder)

1. **Owner decision: Premium price.** Play one-time product `remove_ads`: change title to Premium,
   new description, new price. App Store `remove_ads`: same, plus the review screenshot of the new
   sheet. Changing name/description goes to Apple review with the 1.0.9 binary.
2. AdMob: create one rewarded ad unit for Android and one for iOS; hand the IDs to P2. Check that the
   AdMob app-level settings (consent/UMP) cover rewarded formats (they are app-wide, unverified).
3. GA admin: register event dimensions `safe_result`, `safe_pct_bucket`, `score_bucket`, `best`,
   `feature`, `file_echo_result`, `len_bucket`, `premium`.
4. Play Data safety / App Privacy: files are processed on-device and not collected, so no new data
   type is expected; confirm "app interactions" covers the new events (store-console check, not
   verifiable from the repo).
5. Listing: Play + App Store descriptions from D1, new screenshots (`tools/store_shots.py`) showing
   the safe-volume result, the score card and file echo.
6. Version bump to 1.0.9 and release after 1.0.8.

## D. On-device checks (before release)

- **Safe gain (S2/S3/S4)**, two Android phones (one low-end) and one iPhone, phone flat on a table,
  karaoke preset, boost on: run the check; set master to the result; sing 60 s: no howl longer than
  2 s. Then raise master until a howl lasts > 2 s (1.0.8 step 16 method): that point must be 2-10 dB
  above the result. Repeat with a Bluetooth speaker and with Bluetooth earbuds (earbuds: "full
  volume" or no_lock, never a low number). Change system volume: the stale-volume line appears.
  Recording during a probe is impossible; the recording made after a probe contains no noise.
- **Pitch score:** sing a known song 60 s with pitch view on: card shows, notes in range plausible;
  stop after 10 s: no card; engine stop by unplug: no card; interstitial never follows the card.
- **Premium / rewarded (sandbox and license testers):** buy on a fresh install → no ads, styles
  unlocked, rewarded button gone; restore on a second device; watch a rewarded test ad → 15 min
  unlocked, banner still shown, unlock ends on time with the app in background and after a restart;
  close the ad early → nothing unlocked; owner never sees a rewarded offer.
- **Echo tone:** tone 0 sounds identical to 1.0.8; tone high on speaker does not howl sooner.
- **File echo:** MP3/M4A/WAV from Downloads and from a voice-recorder app; a 5-minute file free →
  60 s + tail; premium → full; cancel mid-way; share the result to KakaoTalk; iOS: a file from Files,
  and a DRM track (must show unreadable, not crash).

## Negative review list
[NATIVE]: S1, S2, S3, T1, T2, F1, F2, F3, M1, M2, M3, M4, M5, M6, M8 (M9 is a spike, not merged). [PAYMENT]: P1, P2, P3 (and T3/F4 gate calls, which must
deny by default when entitlement is unknown).

## Unverified items
- Whether Apple accepts a rewarded video that unlocks app features for 15 minutes under guideline
  3.1.1. If review rejects it, P2 gets an iOS-off constant and the sheet hides the button on iOS.
- How the platform AEC in speaker mode changes the probe measurement on real phones (only the
  section D check answers it; T_afc may need a device-measured offset).
- Screen-off operation on current Android versions (claimed by the foreground service, not tested
  here).
- Entitlement is a sticky local flag (`adsRemoved`), never revoked on refund; the competitor has the
  same structure. Revisit with purchase data (see P1 note).
- Whether install gap vs. the competitor is driven by features or by listing/ASO; nothing here
  measures that. Watch Play Console store-listing conversion before and after the D1/O5 update.

## Owner decisions (2026-12-21)
- Premium price: keep the existing remove_ads price (3,300 KRW) for now; revisit after a month of purchase data.
- Existing remove_ads owners get Premium free (owner notes there are likely no buyers yet; GA shows 0 purchase events in 90 days).
- The 15-minute rewarded unlock keeps the banner ad.
- MR (2026-12-21): playback and all import paths are free; lyrics, A-B loop, speed, key come later as premium.
- MR ships in 1.0.9; if iOS (M5/M6) slips, release Android first.
- M9 (YouTube/Melon playback capture): run the spike now; merge decision after its report.
- Adopt-where-better pass and UI review (ui_review_109.md) fixes go into 1.0.9.
