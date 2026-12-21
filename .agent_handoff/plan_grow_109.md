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
| 7 | Sing-along with phone songs, lyrics, A-B loop, speed, music bed, vocal remove, key change | high | high | high | **high**: music mixing in both engines and in the recorder, platform AEC interplay, iOS session, decoder, .lrc | cut for 1.0.9 |
| 8 | Subscription (monthly / yearly with trial) | – | – | unknown | medium-high (expiry, grace, Apple 3.1.2 terms, restore) | cut for 1.0.9 |
| 9 | Wi-Fi listen (browser on another phone) | small | small | small | high (HTTP server, encoder, iOS local-network permission); 1-3 s browser latency makes live echo listening poor | cut |
| 10 | Delayed auditory feedback practice | small (different audience) | unknown | – | low-medium | cut |
| 11 | Quick-settings tile / launcher shortcut | – | small | – | low, Android only; a tile must still open the activity to start a mic FGS on Android 14+ | cut |
| 12 | Voice changer (harmony, chorus, robot), siren | medium (kids/party) | small | premium content | medium-high (native x2) | cut for 1.0.9 |
| 13 | Free session limit (10 min) | – | **negative** | small | low | cut (never) |
| 14 | Lower free recording cap (60 s) | – | **negative** | small | low | cut (never; we give 10 min free today) |
| 15 | Howl-guard strength levels, tap tempo, voice preview/favourites, analytics opt-out toggle, latency chip | – | small | – | low each | cut (1.0.8 owns howl; rest is polish) |

**Why the cuts:**
- **Sing-along (7)** is the most valuable cut item but is a release of its own: music must be mixed
  inside the engine (otherwise the recording has no music and iOS session handling conflicts with a
  second player), and the platform AEC in speaker mode will treat the music as echo. Needs a spike
  first. Only the **score** part is taken now, because it needs no music.
- **Subscription (8):** no IAP data at all yet, ~220 installs a month, and a subscription adds expiry,
  grace-period and Apple subscription-disclosure work. Ship lifetime, read `iap_*` for a month, then
  decide.
- **Wi-Fi listen (9)** and **DAF (10)** serve other audiences at real cost; DAF is also health-adjacent
  copy in the store.
- **Session limit (13) and recording cap (14)** would take away what free users have today; with
  half of installers removing the app, we do not add friction.
- **Voice changer (12)** is the next premium content candidate after 1.0.9 data.

**1.0.9 set:** safe-gain check, pitch score, premium lifetime (reusing `remove_ads`), rewarded 15-min
unlock, echo tone + three premium styles, add echo to a file.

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

Still cut: sing-along (row 7) is the biggest gap but a release of its own; propose a spike for
1.1.0 after 1.0.9 data. Wi-Fi listen, DAF, free limits stay cut for the reasons above.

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
[NATIVE]: S1, S2, S3, T1, T2, F1, F2, F3. [PAYMENT]: P1, P2, P3 (and T3/F4 gate calls, which must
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
