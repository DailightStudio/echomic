# Plan: EchoMic 1.0.8 growth — speaker safety, iOS analytics gap, recording share

Base: main @ 88dffcd (1.0.7+15). All anchors below were read on that commit.
Steps marked **[NATIVE]** touch the audio engine or its bridges and need the extra DSP/realtime review.
Every step ships on its own. Each one either changes nothing the next steps depend on, or degrades
gracefully when they are missing (for example, Dart reads `event['howl']` as nullable).

New dependencies: **none**. `share_plus` is locked at 13.3.1, which is the latest on pub.dev
(published 2026-10-01, checked through the pub.dev API). `firebase_analytics` is locked at 13.0.1
(latest is 13.2.0), and nothing here needs the upgrade.

---

## Findings that shape the plan

### Item 2 — iOS analytics gap: cause found, and it is not a code/config bug
- GA Data API (read-only, property 560635676, 90 days): stream `EchoMic iOS` (16193731495) exists and
  has received events. **All iOS events fall on two dates**: 2026-10-24 (appVersion 1.0.4, 3 users) and
  2026-12-17 (appVersion 1.0.6, 4 users). Those match the build-71 upload (2026-10-24) and the build-97
  review (uploaded 2026-12-16). In other words, this is reviewer and developer traffic.
- `asc.py status` (GET only): the App Store versions are `1.0.7 WAITING_FOR_REVIEW`,
  `1.0.2 READY_FOR_SALE`, `1.0.1 READY_FOR_SALE`. **The iOS binary users are running is 1.0.2.**
- Git: `1.0.2+10` is commit de0b32a (2026-10-02). Its pubspec has `google_mobile_ads` and no firebase
  package. Firebase Analytics was added in b123ad3 on 2026-10-24 (1.0.3). AdMob was added in d188569
  on 2026-09-30.
- Conclusion: live iOS users run a build that shows AdMob ads but has no Firebase SDK, so AdMob
  counts iOS impressions while GA sees almost nothing. The iOS 1.0.4 and 1.0.6 builds never reached
  users (1.0.4 was rejected under 2.3.6, and its version record was renamed forward).
- The current config does work on iOS. The 1.0.6 review build delivered first_open, session_start,
  echo_start and record_* to GA. That build uses the Dart-only options in `lib/firebase_options.dart`
  without GoogleService-Info.plist, `Analytics.init()` at `lib/analytics.dart:19-27`, and no
  collection-disable or consent keys in `ios/Runner/Info.plist`. Since 1.0.6,
  `firebase_options.dart`, `Info.plist` and `AppDelegate.swift` are unchanged. `analytics.dart` and
  `main.dart` gained only IAP events and init.
- Fix: release 1.0.7 (already includes Firebase) on iOS, then verify. Step 1 below. No app code change.
- Not verified: the exact build attached to the `1.0.2` record. The ASC build-relationship query
  printed nothing. The mapping comes from dates and versions (build 54 was uploaded 2026-10-02, the
  same day as the 1.0.2+10 commit).

### Item 1 — speaker: what already exists on main
- Of 174 speaker users, 172 already run **speaker mode** (`echo_start` output=speaker, mode=speaker_aec,
  30 days). In that mode the gain is already capped at 2.0 and master at x0.7
  (`audio_engine.h:170-173`, `audio_engine.cpp:265-277`, `AudioEngine.swift:883-892`). The existing
  notch suppressor also runs on every output. So "safe gain defaults" for speaker exist already. Two
  things are missing: the **echo-feedback cap** and the **broadband guard**.
- The echo is an IIR comb (`echo_effect.h`: `wet = dry + delayed*feedback`), with peak gain
  1/(1-fb): +3.7 dB at 0.35 (karaoke preset), +6.9 dB at 0.55 (cave preset), +14 dB at the slider max
  of 0.8. The frequency shifter's documented margin is about +6 dB (`home_screen.dart:47-50`). The
  cave preset or a high slider setting therefore uses up the whole anti-howl margin on the speaker.
- The speaker session length per output is **already measurable**. `echo_stop` carries
  output/mode/duration_bucket/duration_s, and those definitions are registered. Of 30-day echo_stop
  events, about 70% of speaker sessions with a bucket are under 2 minutes (38 `<30s`, 29 `30s-2m`, of
  96 in total). `howl_n` is registered but is always 0, because the counter was reverted.
- The howl-guard work is **not a live branch**. `origin/howl-guard-wip` = bd2bd73 is an ancestor of
  main. aeb15c9, d61f041 and bd2bd73 were all reverted on main (9daf649, 7770455, 5e129ce).
  `feedback_suppressor.h` on main is at the 6639a7e state.

### Decision for item 1: do not salvage the howl-guard detector; build a speaker-only level guard
- Why not salvage: over three rounds, the guard tried to classify "howl vs. tone/voice" from spectral
  share and growth. Each fix for missed howls created false positives and the reverse
  (`howl_review_r3.md`: 165/1210 howls missed, 412/1392 pure-tone false positives, crescendo/whistle/
  "oo" jumps firing, NaN poisoning). The problem is the classification approach, not the tuning.
- What to build: `speaker_guard.h`, a broadband **adaptive gain trim** that only runs in speaker mode.
  It does not classify the spectrum. It acts when the output is pinned near the ceiling for most of
  the last second, which is the end state of any runaway loop and which the existing notches failed
  to prevent. It trims the output in -4 dB steps down to -12 dB, remembers a per-session ceiling, and
  releases slowly. A false positive costs a small cut on a signal that is already being limited, not
  a -9 dB duck on a sung note.
- One correction to the brief: speaker is the **majority** path (174 of 253 users), so "speaker-only
  can tolerate more false positives" only holds if each false positive is mild. That is why the
  trim is small and bounded and why the false-positive harness gate stays strict.
- What to keep from the old work: the harness sources (`git show bd2bd73:tools/dsp_sim/howl_sim.cpp`)
  and the reviewer probe matrices (`E:\Temp\howl_review\fp.cpp`, `fn.cpp`, `howl_noise.cpp`, which are
  untracked, so copy them into the repo). Also keep the old plan's lessons: never reset the event
  counter in `prepare()`, handle non-finite input, and keep the clean path bit-exact.
- Rejected alternative: a notch-only speaker profile, meaning a more aggressive suppressor on the
  speaker. It changes the detector constants that already took three rounds and still failed, and it
  does nothing for a broadband or multi-resonance runaway.

### Item 3 — share already exists
- `SharePlus.instance.share(ShareParams(files: [XFile(path)]))` runs from the recordings list
  (`recordings_screen.dart:141-149`) and from the post-record SnackBar (`home_screen.dart:510-521`).
  It logs `recording_share {share_from, share_result}`, both registered. 30 days: 7 users, 11 shares
  (record_stop: 104 users).
- What is missing: no share text, no app name, no store link, and no target app. `docs/index.html`
  has no store links.
- The video/waveform card is **not cheap**. Instagram does not take an audio-only file, so a video is
  needed, and that means a native encoder per platform (MediaCodec+MediaMuxer / AVAssetWriter) or an
  ffmpeg package. It is left out of 1.0.8.
- Privacy: `docs/privacy.html:14` already covers user-initiated sharing. The analytics list at `:18`
  must gain the new items (step 8).

---

## Step 1 — iOS: ship 1.0.7 and verify GA receives iOS data (ops + tool, no app code)
Files: new `tools/ga_platform_check.py`.
- Ops (orchestrator/sub, not coder): 1.0.7 is `WAITING_FOR_REVIEW`. After approval, confirm it is
  released, because releaseType defaults to `AFTER_APPROVAL` in `asc.py cmd_metadata` and should be
  checked on the version page. Until then, iOS GA will stay near zero regardless of code.
- Tool: model it on `.agent_handoff/ga_ref_breakdowns.py:1-12` (same credential path and runReport
  helper). Args: `--since YYYY-MM-DD` and `--min-version 1.0.7`. Report `platform × appVersion × date`
  activeUsers and eventCount for `first_open, session_start, echo_start` from `--since` onward. Exit 1
  if no iOS row has appVersion >= min-version and date >= since. Also print iOS activeUsers next to
  Android for the same window.
- Acceptance: `python tools/ga_platform_check.py --since 2026-12-01 --min-version 1.0.6` exits 0
  (the 1.0.6 review traffic on 20261217 is present). `--min-version 1.0.7` exits 1 today.
- Post-release check (orchestrator): 48 h after the 1.0.7 iOS release,
  `python tools/ga_platform_check.py --since <release date> --min-version 1.0.7` must exit 0. Then
  compare iOS activeUsers with the AdMob iOS impression trend. If it still exits 1, the cause is not
  the stale binary. In that case, run the 1.0.7 build from Xcode with the `-FIRDebugEnabled` launch
  argument and watch DebugView (needs the Mac server).

## Step 2 — Speaker analytics: last_output user property (Dart only)
Files: `lib/analytics.dart`, `test/analytics_test.dart`.
- `analytics.dart:47-50` currently has:
  ```dart
  static void echoStart(AudioOutput output, bool speakerAec) {
    _log('echo_start', _echoRoute(output, speakerAec));
    _bumpEchoSessions();
  }
  ```
  Add `_setUserProp('last_output', output.name)` there. Implement `_setUserProp` as a fire-and-forget
  wrapper around `_fa?.setUserProperty` with catchError, like `_log` at :33-40. Add a
  `@visibleForTesting static void Function(String, String)? propTap;` next to `logTap` (:29-31) so
  tests can see it.
- Why: GA4 documents `app_remove` as Android-only (this repo did not verify that). A user-scoped
  dimension lets app_remove be split by the route the user last sang on. This is how to tell whether
  speaker users remove the app more often. iOS cannot answer that question.
- GA admin (manual): register user-scoped custom dimension `last_output`. Then report
  `app_remove` users by `customUser:last_output` against `first_open` cohorts.
- Acceptance: `flutter analyze` is clean. In `flutter test test/analytics_test.dart`, a new test
  asserts echoStart(speaker, true) calls propTap('last_output', 'speaker') and still logs echo_start.

## Step 3 — Speaker-mode echo-feedback cap (Dart only)
Files: `lib/home_screen.dart`, new `test/speaker_profile_test.dart`.
- Add a top-level pure function next to the defaults (`home_screen.dart:44-59`):
  `const double kSpeakerMaxFeedback = 0.35;`
  `double effectiveFeedback(double fb, bool speakerMode) => speakerMode ? math.min(fb, kSpeakerMaxFeedback) : fb;`
  0.35 is the karaoke preset (`:37`), with a comb peak of +3.7 dB. That keeps the shifter's ~6 dB
  margin.
- Route every native feedback send through a `_sendFeedback()` that sends
  `effectiveFeedback(_echoFeedback, _speakerAec)`:
  - `:460` `_engine.setEchoFeedback(_echoFeedback);` (preset)
  - `:681` `await _engine.setEchoFeedback(_echoFeedback);` (start; `_speakerAec` may still be false
    here, which is why the next bullet re-sends)
  - `:848-849` slider `_sendParam('echoFeedback', () => _engine.setEchoFeedback(v));`
  - `_applyRoute` `:304-312`: after setState, call `_sendFeedback()` when `info.speakerAec` differs
    from the previous `_speakerAec`.
- Keep the stored/UI value unchanged, because earphone users keep their setting. When `_speakerAec`
  is true and `_echoFeedback > kSpeakerMaxFeedback`, the slider tile (`:840-852`) shows the
  `valueLabel` as `'${n}% (스피커 모드 최대 35%)'`.
- Known window: the native mode switch is reported by route event or the 700 ms re-read (`:356-364`),
  so for up to about 1 s after a switch to speaker, the old feedback value runs. This is accepted:
  the suppressor and limiter are still active in that window.
- Acceptance: `flutter analyze`. `flutter test test/speaker_profile_test.dart` covers
  effectiveFeedback(0.55, true) = 0.35, (0.55, false) = 0.55, (0.2, true) = 0.2, (0.8, true) = 0.35.
  The existing `flutter test` still passes.

## Step 4 — Gentle earphone recommendation while on speaker (Dart only)
Files: `lib/home_screen.dart`, `test/pitch_home_test.dart` (or a new widget test in the same style).
- Today the advice is only transient: the start SnackBar `_kSpeakerHint` for the first 3 sessions
  (`:59`, `:75`, `:667-675`) and `_showRouteHint` (`:367-380`).
- Add one persistent, non-error line under `_StageHeader` (`:777-787`; `_hint` there uses
  `cs.error` and is for failures, so do not reuse it). Show it when `_running && _output ==
  AudioOutput.speaker`. Text: `'이어폰을 연결하면 하울링 없이 더 크게 들을 수 있어요'`, style
  `tt.bodySmall` with `cs.onSurfaceVariant`, plus a small headphones icon. No button and no
  dismissal, so there is no new pref.
- Do not change the SnackBars.
- Acceptance: `flutter analyze`. A widget test with a fake route event (`type: route,
  output: speaker`) while running shows the line, and with `output: wired` it does not.
  `flutter test` passes.

## Step 5 — [NATIVE harness] Speaker-path baseline sim (no app code)
Files: new `tools/dsp_sim/speaker_sim.cpp`, new `tools/dsp_sim/speaker_baseline.txt`.
- Start from `git show bd2bd73:tools/dsp_sim/howl_sim.cpp` (Chain/Settings/report/ALL PASS style).
  Bring in the source generators and config matrices from `E:\Temp\howl_review\fn.cpp` (howl sweep),
  `fp.cpp` (pure-tone/no-path probes) and `howl_noise.cpp` (non-zero noise floor). Remove every
  reference to APIs that are not on main: `howlEvents()`, `isDucking()`, `binShare_`, and
  `#define private public`.
- Only use speaker-reachable settings: effective gain <= 2.0 (`kSpeakerMaxGain`), master x0.7
  (`kSpeakerMasterCap`), echo feedback in {0.35, 0.55}, shift on/off, karaoke/cave delays, and the
  `rooms.cpp:107-113` resonances. Note that AEC is not simulated, so the sim is conservative.
- Per config, record: whether it howls with the suppressor bypassed, whether it howls on main's
  chain, the 8-10 s tail dBFS, and the fraction of 10 ms blocks with rms >= -12 dBFS before the
  limiter. Write the table to `speaker_baseline.txt`.
- Acceptance: `SRC=speaker_sim.cpp sh tools/dsp_sim/run.sh` (NDK 28.2, emulator-5554) runs and
  writes the table. `sh tools/dsp_sim/run.sh` (sim.cpp) and `SRC=rooms.cpp sh tools/dsp_sim/run.sh`
  still build and run unchanged. Report the count of main-chain howls at fb 0.35 vs 0.55. That
  measured number confirms or refutes step 3's cap.

## Step 6 — [NATIVE] speaker_guard.h + sim gates (header only, not wired)
Files: new `android/app/src/main/cpp/speaker_guard.h`, `tools/dsp_sim/speaker_sim.cpp`.
- API: `prepare(float sr, int ch)`, `reset()`,
  `process(float* buf, int frames, int ch)`, `uint32_t events() const` (relaxed atomic),
  `float trimDb() const`.
- Algorithm (starting constants; the sim decides the final values):
  - Every 10 ms block (frame count from sr), compute the pre-trim block RMS. A block is "hot" if
    rms >= kHotDbfs (-12 dBFS). Keep the last 100 hot flags in a fixed `uint8_t[100]` ring. A
    non-finite rms counts as cold and must not enter any state.
  - Trigger: hot fraction >= 0.7 and target > floor. Then target -= 4 dB (floor -12 dB) and
    ceiling = target + 2 dB. Count an event if at least 5 s of samples have passed since the last
    event (sample counter, so it does not depend on the sample rate).
  - Release: after 3 s with hot fraction < 0.2, target += 1 dB every 2 s, up to `ceiling`. The
    ceiling relaxes +1 dB per 10 s clean, up to 0 dB.
  - Gain smoothing: per-sample one-pole, attack 20 ms, release 300 ms. If gain == 1 and target == 1,
    skip the loop so the path stays bit-exact.
  - `prepare()` sets coefficients and clears the ring and gain, but **does not reset `events`**,
    because Android re-prepares on every stream reopen (`audio_engine.cpp:161`) and Dart diffs the
    count.
- Realtime: no allocation, locks, logging or syscalls in process(). Fixed members only. The atomic
  is single-writer (`store(load+1, relaxed)`).
- Sim gates in `speaker_sim.cpp`, applied after master and before the limiter, as in step 7:
  1. Containment: in every config that howls on main (from step 5), the tail is < -20 dBFS in >= 95%
     of them. No config that main contains may get worse (tail +1 dB at most).
  2. False positives: the fp/noise matrix, the `sim.cpp:147` voice set, the speech source and the
     melody/crescendo/whistle/"oo"-jump controls from howl_review_r3 #3, all without a loop: events
     == 0 in >= 99% of runs, no run trims more than 4 dB, total trimmed time <= 2% overall.
  3. A NaN/Inf burst followed by clean input recovers (trim back to 0 dB within 15 s).
  4. Reopen: prepare() at 44.1 kHz then 48 kHz keeps `events`, and the 5 s spacing holds in both.
  If gate 1 or 2 fails, tune kHotDbfs, the hot fraction and the step size **only**. Do not touch
  `feedback_suppressor.h`. Report the numbers if the gates cannot both pass.
- Acceptance: `SRC=speaker_sim.cpp sh tools/dsp_sim/run.sh` prints ALL PASS and exits 0. sim.cpp and
  rooms.cpp output is byte-identical to before, since the header is not included there.

## Step 7 — [NATIVE] Android: wire the guard in speaker mode + expose the count
Files: `audio_engine.h`, `audio_engine.cpp`, `jni_bridge.cpp`, `kotlin/.../AudioEnginePlugin.kt`.
- `audio_engine.h`: `#include "speaker_guard.h"`. Add member `SpeakerGuard guard_;` next to
  `FeedbackSuppressor suppressor_;` (:133). Add getter next to `:73`:
  `uint32_t getHowlEvents() const { return guard_.events(); }`.
- `audio_engine.cpp:161-162`: add `guard_.prepare(static_cast<float>(sampleRate_), channelCount_);`.
- `audio_engine.cpp:274-282` currently has:
  ```cpp
      float master = masterGain_.load();
      if (aec) master *= kSpeakerMasterCap;
      if (master < 0.9999f) {
          for (int i = 0; i < sampleCount; ++i) buf[i] *= master;
      }

      // Limiter: always-on safety ceiling, independent of boost.
      comp_.limit(buf, sampleCount);
  ```
  Insert `if (aec) guard_.process(buf, numFrames, channels);` between the master block and
  `comp_.limit`. The `aec` local is already defined at :265. A mode switch reopens the streams, so
  prepare() resets the trim.
- `jni_bridge.cpp`: add `nativeGetHowlEvents` returning `jint`, modeled on `nativeGetRmsLevel`
  (:69-73).
- `AudioEnginePlugin.kt:226-233`: add `"howl" to nativeGetHowlEvents()` to the level map. Declare
  `private external fun nativeGetHowlEvents(): Int` next to :385.
- Realtime: one extra in-place pass, only in speaker mode. The getter is a relaxed atomic read on the
  50 ms timer thread.
- Acceptance: `flutter build apk --debug` (CMake + Kotlin) and `flutter analyze`.
  `SRC=speaker_sim.cpp sh tools/dsp_sim/run.sh` still ALL PASS. Device smoke test (Android phone,
  speaker, default settings, phone held facing its own speaker): the howl is cut within about 2 s,
  and normal singing at arm's length does not audibly drop.

## Step 8 — [NATIVE] iOS: same guard through DspBridge
Files: `ios/Runner/DspBridge.h`, `ios/Runner/DspBridge.mm`, `ios/Runner/AudioEngine.swift`,
`ios/Runner/AudioEnginePlugin.swift`. No pbxproj change: DspBridge.mm is already compiled, and the
header comes in through its relative include like `pitch_corrector.h` (`DspBridge.mm:3-4`).
- `DspBridge.h/.mm`: mirror the `pc_*` block (`.h:14-24`, `.mm:6-28`) as `SpeakerGuardHandle`,
  `sg_create/sg_destroy/sg_prepare/sg_process/sg_events`, with
  `#include "../../android/app/src/main/cpp/speaker_guard.h"`.
- `AudioEngine.swift`:
  - next to `:174` (`private let tuner: OpaquePointer = pc_create()`), add
    `private let guardH: OpaquePointer = sg_create()`
  - `:289` `deinit { pc_destroy(tuner) }` becomes `deinit { pc_destroy(tuner); sg_destroy(guardH) }`
  - after `:378` `pc_prepare(...)`, add `sg_prepare(guardH, Float(format.sampleRate), Int32(channels))`
  - render, `:890-897` currently multiplies by `vol` and accumulates `sumSq` in one loop. Split it:
    multiply by vol first, then `if speakerAecActive { sg_process(guardH, scratch, Int32(count), Int32(channels)) }`,
    then compute RMS. That way the UI level reflects the trim.
  - add `var howlEvents: Int { Int(sg_events(guardH)) }` next to `pitchHz` (:287).
- `AudioEnginePlugin.swift:201`: add `"howl": self.engine.howlEvents` to the level event dictionary.
- Acceptance: CI `ios` job (`flutter build ios --release --no-codesign`, `.github/workflows/build.yml`).
  There is no local Mac. Then the same device smoke test on an iPhone as in step 7.

## Step 9 — Dart: howl analytics + post-trigger tip (Dart only; safe to ship before step 8)
Files: `lib/analytics.dart`, `lib/home_screen.dart`, `test/analytics_test.dart`.
- `analytics.dart`: add
  `static void howlGuard(AudioOutput o, bool aec, {required bool freqShift, required int n}) =>
  _log('howl_guard', {..._echoRoute(o, aec), 'freq_shift': freqShift ? 'on' : 'off', 'howl_n': n});`
  All of these parameter names are already registered.
- `home_screen.dart` level handler (`:156`): read `final howl = (event['howl'] as num?)?.toInt();`.
  A null value (older native, or iOS before step 8) does nothing. Keep `int? _howlBase` and
  `int _sessionHowls`. Reset both where a session starts (`:212` state branch and `:695` start).
  The first non-null value of a session sets the base. Each increase adds to `_sessionHowls` and
  logs `howlGuard` for at most 3 per session.
- Pass `howls: _sessionHowls` to both `Analytics.echoStop` calls (`:229-235` and `:632-638`). The
  parameter already exists (`analytics.dart:107`).
- Tip: at most once per session, on the first increase, show a 5 s SnackBar
  `'하울링을 막으려고 소리를 조금 줄였어요. 이어폰을 쓰면 더 크게 들을 수 있어요.'`. Skip it if
  this session's start SnackBar (`:667-675`) was shown less than 3 s ago.
- Acceptance: `flutter analyze`. A `flutter test` that uses `logTap` with fake level events
  (howl: 5, 5, 6, 8) asserts howl_guard n = 1 and n = 3, and that echo_stop howl_n = 3. A run with no
  `howl` key logs nothing.
- Later reading (GA): `howl_guard` by output/mode, `echo_stop` avg duration_s by output and howl_n,
  and app_remove by `last_output` (step 2).

## Step 10 — Recording share: text + landing link + target analytics (Dart + docs)
Files: new `lib/recording_share.dart`, `lib/recordings_screen.dart`, `lib/home_screen.dart`,
`lib/analytics.dart`, `docs/index.html`, `docs/privacy.html`, new `test/recording_share_test.dart`.
- `recording_share.dart`:
  - `const kShareLanding = 'https://dailightstudio.github.io/echomic/';` (support_url from
    `store/listing.json:12`).
  - `String shareText() => '에코마이크로 녹음한 노래예요\n$kShareLanding';` and
    `subject: '에코마이크 녹음'`.
  - `String shareTarget(String raw)`: '' gives 'none'. `dev.fluttercommunity.plus/share/unavailable`
    gives 'unavailable'. Android's raw value is `ComponentName.flattenToString()` (share_plus
    `SharePlusPendingIntent.kt`), so keep the part before '/'. iOS gives the activityType string.
    Truncate to 100 chars (the GA parameter limit).
  - `Future<void> shareRecording(String path, String from)` calls
    `SharePlus.instance.share(ShareParams(files: [XFile(path)], text: shareText(), subject: ...))`,
    then `Analytics.recordingShare(from, status.name, shareTarget(result.raw))`. Rethrow so callers
    keep their own error SnackBar.
- Replace the bodies of `recordings_screen.dart:141-149` and `home_screen.dart:510-521` with calls to
  it ('list' / 'post_record'), keeping their catch/SnackBar.
- `analytics.dart:125-126`: add a `target` argument and send it as param `share_target`. Register the
  event-scoped dimension `share_target` in GA admin.
- `docs/index.html`: add two store links.
  Play: `https://play.google.com/store/apps/details?id=com.dailightstudio.echomic&referrer=utm_source%3Drecording_share%26utm_medium%3Dshare`
  (applicationId verified in `android/app/build.gradle*:29`; the Play referrer shows up as first_user
  source in GA on Android).
  App Store: `https://apps.apple.com/app/id6816469941` (app id from `asc.py status`). Append `ct=` only
  together with the provider token `pt=` from App Store Connect, because a campaign token without it
  is not tracked (not verified here).
- `docs/privacy.html:18`: add to the analytics list: `녹음·재생·공유 사용 여부와 공유한 앱 종류,
  하울링 방지 작동 횟수`. Check that Play Data safety and App Privacy already declare "app
  interactions". This repo cannot verify that. It is a store-console check.
- Policy notes: do not reward sharing in any way (incentivized sharing is restricted on both
  stores), and keep sharing strictly user-initiated (it already is). Recordings can contain backing
  music, so the share is the user's own act, which privacy.html:14 already states.
- Known limitation (unverified): some targets keep only the file or only the text when both are
  passed. Measure it with `share_target` × `share_result` before changing anything.
- Acceptance: `flutter analyze`. `flutter test test/recording_share_test.dart` covers shareTarget
  for '', the unavailable sentinel, 'com.kakao.talk/com.kakao.talk.SomeActivity' giving
  'com.kakao.talk', an iOS activity string kept as is, a 150-char input truncated to 100, and
  shareText containing kShareLanding. Device check: share to KakaoTalk on Android and to Messages on
  iOS, and note whether the text arrives.

---

## Shipping order and review notes
- Ship anytime: 1 (ops/tool), 2, 3, 4, 10, all Dart/docs only.
- 5 → 6 → 7 → 8 are sequential native work. 9 can ship with 7 even if 8 slips, because iOS simply
  reports no howl count.
- [NATIVE] steps that need DSP/realtime review: 5 (harness), 6, 7, 8.
- Unverified items to keep in mind: GA's documented Android-only scope of app_remove, the exact
  build behind App Store 1.0.2, App Store `ct`/`pt` tracking, and whether share text survives per
  target.
