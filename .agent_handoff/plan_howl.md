# Plan: speaker-session measurement + howl guard (pre 1.0.5 iOS)

## Key finding
A howl detector already exists: `android/app/src/main/cpp/feedback_suppressor.h` (FFT, median threshold,
IPMP persistence, growth, harmonic-voice rejection, staged notches -7/-14 dB/full). iOS runs a separate
Swift port (`ios/Runner/FeedbackSuppressor.swift`, vDSP, same constants). So do NOT add a second detector.
Instead: extend the C++ suppressor with (a) a howl-episode counter and (b) a broadband duck for when the
notches cannot contain the tone, then make iOS use the same C++ header through `DspBridge.mm` (as
`pitch_corrector.h` already does) and delete the Swift port.

How it fits with the freq shifter: in both chains the suppressor runs before the shifter
(`audio_engine.cpp:269-270`, `AudioEngine.swift:881-882`). The shifter (`frequency_shifter.h`,
8 Hz SSB, default ON per `_kDefaultFreqShift`, `home_screen.dart:46`) turns a howl into a tone that glides
+8 Hz per round trip. The notches already follow drift (`refreshNotch` 0.7/0.3 smoothing, ±2-bin dedup).
The duck is level-based, so the glide does not affect it. Keep the order as it is, and run every sim case
with the shifter both on and off.

## Step 1: echo_stop gets route, mode and duration bucket (Dart only)
Files: `lib/analytics.dart`, `lib/home_screen.dart`, new `test/analytics_test.dart`.
- `analytics.dart:82-85` currently has:
  `static void echoStop(String reason, Duration? played) => _log('echo_stop', {'reason': reason, if (played != null) 'duration_s': played.inSeconds,});`
  Change the signature to `echoStop(String reason, Duration? played, AudioOutput output, bool speakerAec, {required bool freqShift, int howls = 0})`.
  The params are `..._echoRoute(output, speakerAec)` (reuse the helper at :37-40), `'reason'`, `'duration_s'`,
  `'duration_bucket': durationBucket(played)`, `'freq_shift': freqShift ? 'on' : 'off'` and `'howl_n': howls`.
- Add a pure `static String durationBucket(Duration? d)` next to `latencyBucket` (:66). It returns
  'invalid' for null or negative, then '<30s', '30s-2m', '2-5m', '5-15m', '15m+'.
- Call site A, `home_screen.dart:199-201` (native state stop): `_output` and `_speakerAec` are still valid there
  because the setState comes after. Pass `_output, _speakerAec, freqShift: _freqShiftEnabled`.
- Call site B, `home_screen.dart:542-552` (user stop): the setState at :542-548 sets `_speakerAec = false`
  BEFORE the echoStop at :551. Capture `final output = _output, aec = _speakerAec;` before the setState
  and pass those. Without this, every user stop logs mode=raw.
- Verify: `flutter analyze`, and `flutter test` with a new `test/analytics_test.dart` that covers the
  durationBucket boundaries (29s, 30s, 119s, 120s, 15m, null, negative).

GA custom definitions to register (event-scoped). `output`, `mode` and `reason` are already queried as
customEvent:* by `tools/ga_funnel.py:123` / `.agent_handoff/ga_ref_breakdowns.py:16-18`, so I infer they are
already registered. Registration is per parameter name, so they apply to echo_stop automatically.
- Dimension `duration_bucket` (echo_stop)
- Dimension `freq_shift` (echo_stop, howl_detected)
- Metric `duration_s`, unit SECONDS. record_stop also sends this param (`analytics.dart:92-93`), so always
  filter by eventName.
- Metric `howl_n`, unit STANDARD (echo_stop: howl episodes per session; howl_detected: ordinal)
- Event `howl_detected` uses output/mode/freq_shift/howl_n, so it needs no new definitions.

## Step 2: howl counter + overflow duck in feedback_suppressor.h, with a dsp_sim regression
Files: `android/app/src/main/cpp/feedback_suppressor.h`, new `tools/dsp_sim/howl_sim.cpp`.
- Counter: add `std::atomic<uint32_t> howlEvents_{0}` and a public `uint32_t howlEvents() const`
  (relaxed load). Increment it in `refreshNotch` (:391-410) when a notch steps from stage 2 to stage 3 (a full
  notch means it was confirmed twice after IPMP and growth), at most once per 5 s. For the rate limit use
  `cyclesSinceEvent_`, incremented in `ageNotches` (:438), with the limit computed in `prepare()` (:75-83) like
  `holdCycles_`. Do NOT reset the counter in `prepare()`/`reset()`, because Android calls prepare on every
  stream reopen (`audio_engine.cpp:161`) and Dart compares deltas.
- Overflow duck: set `duckHoldCycles_ = ~0.4 s` when (a) `refreshNotch` runs on a notch that is already at
  stage 3 with `cyclesSinceStepUp >= kStepUpCooldownCycles` (the full notch is not enough), or (b) `armNotch`
  finds no free slot (:371 `if (slot < 0) return;`). Decrement it in `ageNotches`. Target gain is -9 dB while
  the hold is > 0, else 1.0. Apply it per sample after the notch bank (:124-142) with one-pole smoothing:
  attack ~10 ms, release ~1.5 s. When gain == 1 and target == 1, skip the loop so the clean path stays
  bit-exact. Add a public `bool isDucking() const` for the sim.
- Realtime rules: process() must not allocate, lock, log or make syscalls. Only fixed members are allowed.
  Coefficients go in prepare(). The atomic is single-writer, so use store(load+1) with relaxed order.
  `Chain` in sims is passed by value but always as a prvalue (C++17 elision), so the atomic member compiles.
  Confirm this with the build.
- `howl_sim.cpp` copies the `Chain`/`Voice`/`Room` from `sim.cpp:23-105` and follows the report/ALL PASS/
  exit-code style of `tune_sim.cpp:130-179`. Cases:
  1. Detects: closed loop at 2500 Hz, 30 ms, sing 2 s then silence, shifter off. First establish a precondition
     with `g_noSup = true` that the run howls (`howl()` returns >= 0). Then assert `howlEvents() >= 1` within
     2 s of onset and tail rms (8-10 s) < -20 dBFS. Repeat with the shifter ON at a loop gain where the
     sup-off+shift run still howls. Measure that loop gain first. Do not assume it.
  2. Multi-resonance {2000,3000} and {2200,3100} from `rooms.cpp:107-113`: assert events >= 1.
  3. No false fire: no loop, 6 s each of the `sim.cpp:147` voice set (peak 0.25/0.03, vib 1%/3%, melody) plus a
     speech-like source (f0 glide 100-180 Hz, 8 harmonics, 4 syllables/s), shifter on and off. Assert
     `howlEvents() == 0` and isDucking never true.
  4. Sub-threshold loop (L = -12 dB) with singing for 10 s: events == 0.
  If case 3 fails, tune the trigger (stage-3 transition, cooldown), not the detector constants.
  Report the before/after stage dB from `sim.cpp stages()` to show voice coloration did not change.
- Verify: `SRC=howl_sim.cpp sh tools/dsp_sim/run.sh` (NDK 28.2 + emulator-5554) prints ALL PASS. Also
  `SRC=rooms.cpp` and plain `sim.cpp` must still build and run, and their tables must not regress.

## Step 3: Android plumbing
Files: `audio_engine.h`, `jni_bridge.cpp`, `kotlin/.../AudioEnginePlugin.kt`.
- `audio_engine.h:72`: add `uint32_t getHowlEvents() const { return suppressor_.howlEvents(); }`.
- `jni_bridge.cpp`: add `nativeGetHowlEvents` returning jint, modeled on `nativeGetRmsLevel` (:69-73).
- `AudioEnginePlugin.kt:222-223`: the level map becomes `mapOf("type" to "level", "rms" to ..., "howl" to nativeGetHowlEvents())`.
  Declare the external fun next to :375.
- Realtime: the getter is a relaxed atomic read on the 50 ms timer thread. Nothing changes on the audio thread.
- Verify: `flutter build apk --debug` (CMake + Kotlin compile) and `flutter analyze`.

## Step 4: iOS uses the shared C++ suppressor
Files: `ios/Runner/DspBridge.h/.mm`, `AudioEngine.swift`, `AudioEnginePlugin.swift`,
`Runner.xcodeproj/project.pbxproj`, delete `FeedbackSuppressor.swift`.
- `DspBridge.h/.mm`: mirror the `pc_*` API (DspBridge.h:14-24, .mm:31-54) as `fs_create/destroy/prepare/
  reset/process/howl_events`, with `#include "../../android/app/src/main/cpp/feedback_suppressor.h"`.
- `AudioEngine.swift:171` changes from `private let suppressor = FeedbackSuppressor()` to an `OpaquePointer = fs_create()`.
  Also update :370-371 (prepare), :881 (process) and deinit :283 (add `fs_destroy`). Add
  `var howlEvents: Int { Int(fs_howl_events(suppressor)) }`.
- `AudioEnginePlugin.swift:197` adds `"howl": self.engine.howlEvents` to the level event.
- pbxproj: remove the 4 FeedbackSuppressor.swift lines (:19, :56, :117, :241) and delete the file.
- Realtime: fs_process is called on the render thread. The C++ code has fixed arrays and stack scratch
  (`im_full[1024]`, `scratch[512]` ≈ 6 KB stack), so it does not allocate.
- Verify: CI `ios` job (`flutter build ios --release --no-codesign`, build.yml). No local Mac is available.
  Then do a device smoke test: hold the phone near its speaker in speaker mode and confirm the howl clamps.

## Step 5: Dart howl event, analytics and one-time tip
Files: `lib/analytics.dart`, `lib/home_screen.dart`, `lib/audio_engine.dart` (doc comment :18-25).
- Add `Analytics.howlDetected(AudioOutput o, bool aec, {required bool freqShift, required int n})`, which logs
  `howl_detected` with `_echoRoute` + `freq_shift` + `howl_n`.
- Level handler `home_screen.dart:142-144`: read `event['howl'] as int?`. Keep `int? _howlBase` (set to null
  at session start :611 and in the state-start branch :187). The first level event of a session sets the base.
  Each increase raises `_sessionHowls`. Log howl_detected for at most 3 per session. Pass `howls: _sessionHowls`
  into both echoStop sites from step 1.
- Tip: once ever (prefs key `howlTipShown`, loaded in `_loadPrefs` :348), only while `_running`. Show a 5 s
  SnackBar such as '하울링을 감지해 소리를 잠시 줄였어요. 이어폰을 쓰거나 볼륨을 낮추면 더 깨끗해요.'
  Do not show it on the same session the headset hint (:583) appeared, because that SnackBar would be replaced.
- Verify: `flutter analyze`, `flutter test`, and a DebugView check that howl_detected carries output/mode.

## Item 3 (extra retention work): skipped
I found nothing small enough in the code to justify a separate change. The speaker caps (`kSpeakerMaxGain`
2.0, master ×0.7) may make speaker sessions quieter, but changing them is not justified until step 1 data
shows how speaker session duration compares.
