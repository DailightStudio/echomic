# Plan: Bluetooth monitor ("hear only the echo and reverb")

Base commit 8324efe. Every `file:line` below was read at that commit; later steps shift lines in files that earlier steps edit, so match on the quoted code.
Seven steps, one coder run and one commit each. **iOS is complete after step 6 (TestFlight point). Android is step 7.**
Do not bump the version, do not touch stores, do not refactor existing echo/reverb/recorder code.

Order: 1 is a gate. 2 and 3 do not depend on 1 and may run while waiting for it. 4 needs 1 to have passed on the simulator, and 2 and 3 to be done.

---

## A. What is built

While the output is Bluetooth and the user's switch is on, the listener hears repeats and reverb but not the dry voice. The recording keeps the dry voice.

### A1. One correction signal, existing chain untouched

Everything before the limiter is linear. So today's chain stays as it is, and one extra signal is added just before the live limiter:

```
correction = (1 - k) * d * (rep * master - full)      then through a second, identical EQ, then summed
full = voice after the frequency shifter (on iOS also after master volume)
rep  = the repeats only, read early by A
d    = dry gain of the reverb stage: 1.0 on Android (true send), measured on iOS (crossfade)
k    = 1: full voice as today, correction is exactly 0.   k = 0: dry voice removed.
```

Live result at k = 0: `d * EQ(rep) + reverb tail of the full voice`. The reverb still gets the full voice, so it sounds as it does now.

Rejected alternatives:
- Two complete chains (monitor and record): twice the reverb, and off mode would no longer be the same graph.
- Muting the dry with a mixer volume on iOS: `AVAudioUnitReverb` has no separate dry output, and mixer volume ramps are not sample-accurate in our control.

### A2. Repeat timing

`out[n] = dry[n] + fb*LP(out[n-D])`, emitted: `rep[n] = fb*LP(out[n-(D-A)])`, `A = min(L, D)`.
Repeat k reaches the ear at `k*D + L - A`:
- L <= D: exactly `k*D`. The requester's idea is correct.
- L > D: the first repeat lands at L, not D; spacing is still D. Example: 노래방 is D = 120 ms, so with L = 200 ms the first repeat is 80 ms late. This cannot be fixed.
- L unusable (missing, <= 0, not finite): A = 0, so repeats land at `k*D + L`, as today.

L is clamped to 0..500 ms and changes only when it moves by 10 ms or more.

### A3. Never silent

`wet = max(fb if D >= 20 ms else 0, reverbMix)`. Dry fully kept at wet <= 0.10, fully removed at wet >= 0.20, linear between. 원음 (0/0/0) therefore plays the voice exactly as today; every other preset is >= 0.25. These two numbers are tuning values nobody has listened to.

k goes to 1 (full voice) also when: switch off, output not Bluetooth, speaker AEC active, autotune held (the singer needs to hear the corrected voice), or iOS probe failed.
k moves at most 1.0 per 30 ms, per sample.

### A4. What L means

iOS L = `inputLatency + outputLatency + 2 * ioBufferDuration`, the formula already used at `AudioEngine.swift:810`. Apple documents `outputLatency` only as "The latency for audio output, in seconds.", with a note about AirPlay. It does not say whether the delay inside a Bluetooth speaker or headset is included. Treat it as unknown: if it is missing, repeats arrive late by that amount. No new number is shown to users; the raw values go to log and analytics (step 5, 6).

### A5. Bluetooth speaker (the owner's test device is a Sony Bluetooth speaker, iPhone 16 Pro)

Apple documents only the port type (`bluetoothA2DP`: "An output to a Bluetooth A2DP device.") and, on the port description, name, type, channels, uid, hardware voice call processing and spatial audio. There is no documented way to tell a speaker from headphones. Do not guess from the name. **The mode must be safe for a speaker, always.**

With acoustic loop gain G (speaker to mic, round trip L), no reverb:

| | stable when | margin at fb 0.35 | at fb 0.8 |
|---|---|---|---|
| today, dry + echo | `fb + G < 1` | -3.7 dB | -14.0 dB |
| echo only | `fb * (1 + G) < 1` | +5.4 dB | -12.0 dB |

With reverb on, a frequency-domain calculation gave only 0.1 to 2.2 dB improvement for the presets, because the reverb tail stays in the loop. (Idealised: Android's reverb structure, L = 200 ms, worst phase, no shifter or suppressor. iOS's reverb was not modelled.) **So the mode is no worse than today, but it does not make a speaker howl-proof.**

Echo pattern on a speaker: with exact L <= D the acoustic return lands on the repeats, so there are no extra repeats at L + D, but the echo decays more slowly (effective feedback `fb*(1+G)`). With an L error e there are doublets at `D + e`. With A = 0 there are extra repeats at L + D. Today's mode has extra copies at L, L + D and so on.

Protections on a Bluetooth route:

| | today (from code) | in the new mode |
|---|---|---|
| Feedback cap 35% (`kSpeakerMaxFeedback`) | off: `_onSpeaker` is the phone speaker only | **on** (step 6) |
| Frequency shifter | on if its switch is on (default on) | also on the repeats, second instance |
| `FeedbackSuppressor` | always runs | also on the repeats, second instance |
| AEC | off: built-in speaker only | off |

The cap goes to the main echo, because that echo feeds the reverb. Consequence to accept: with the mode on, the recording and headphone users also get repeats capped at 35%.

When the mode falls back to full voice (원음, autotune), howl risk is the same as today.

### A6. Recording

Contains the live voice, its echo and reverb, plus whatever the mic picks up. On a speaker that means late echo and reverb (and other apps' music), which are then echoed again. The late dry copy is absent from the bleed in this mode, but **the take is not clean; do not promise it in any text.**

### A7. Default: OFF

Nobody has listened to it, the route includes speakers where people want the dry voice amplified, and the stability gain is small. The owner compares off and on at the same volume.

### A8. Not affected

Level meter (measured on the full voice), latency chip (still the true delay), speaker guard/AEC policy. Pitch display is computed before the echo; on a speaker it hears bleed, as today.

---

## Step 1. iOS probe (GATE)

**Why:** the design needs the dry gain of `AVAudioUnitReverb`, and its dry path must have no delay. The comment at `ios/Runner/AudioEngine.swift:290-302` describes the crossfade, but nobody measured it and Apple documents no gain law.

**Files:** `ios/Runner/AudioEngine.swift`, `ios/Runner/AudioEnginePlugin.swift`, `integration_test/ios_native_test.dart`.

1. At the end of `AudioEngine.swift` (same file, so `project.pbxproj` needs no entry) add `enum ReverbDryProbe` with
   `static func run(sampleRate: Double, channels: AVAudioChannelCount) -> (table: [Float], report: [String: Any])?`.
   It uses its own `AVAudioEngine` in `enableManualRenderingMode(.offline, ...)`: `AVAudioSourceNode` (one impulse) -> `AVAudioUnitReverb` (`loadFactoryPreset(.largeHall)`, as at line 446) -> main mixer.
   For mix 0, 5, ... 100 (21 points) use a fresh or fully reset reverb, wait for the mix to settle, send the impulse, and store the sample at the impulse's own frame. That is `d(mix)`.
2. Report:
   - `dryAtZero`: at mix 5..50 the first non-zero sample is at the impulse frame, positive polarity.
   - `wetAtZero`: |h[0]| at mix 100.
   - `interpErr`: largest |measured - linear interpolation| at mixes 12.5, 37.5, 62.5, 87.5.
   - `elapsedMs`.
3. DEBUG-only extras in the same enum, for the simulator test:
   - `eqCancel`: noise through EQ A minus the same noise through EQ B, with the 5 bands from lines 431-444 and non-zero gains. Residual in dB relative to the input.
   - `thirdBus`: source -> eq -> reverb -> mixer bus 0, silent source on bus 1; render without and with a third silent source on bus 2; compare samples exactly.
   - `pullOrder`: with sources on bus 0 (through eq and reverb) and bus 2, record per render cycle the order, `mSampleTime` and frame count seen by each.
4. In the plugin, before `case "setGain":` (line 60; the `routeInfo` case is at 58-59), add `case "debugReverbProbe":` inside `#if DEBUG`, returning the report.
5. New test group `reverb probe` in `ios_native_test.dart`: call the method for 48000 Hz and 44100 Hz mono, print the whole report as `RESULT reverb probe: ...`, and assert:
   - `dryAtZero` true; `wetAtZero` < 0.001; `interpErr` < 0.01; `d(0)` within 0.01 of 1
   - `eqCancel` <= -80 dB
   - `thirdBus` bit-identical
   - in `pullOrder`, bus 0 before bus 2, with equal `mSampleTime` and frame count in every cycle

**Test:** `/c/dev/flutter/bin/flutter analyze`; then CI `.github/workflows/ios-sim-test.yml` (runs on a push to `main` touching `ios/**`, or by `workflow_dispatch`; the coordinator pushes).

**If it fails, stop and return to the architect:**
- `interpErr` only: use 41 points and retry.
- `pullOrder` only: report it; the handoff in step 4 needs a different design.
- Anything else: the correction design does not hold on iOS.

A simulator pass does not prove the phone. That is why step 4 runs the same probe on the device.

---

## Step 2. Shared DSP `echo_monitor.h` and open-loop checks

**Files:** new `android/app/src/main/cpp/echo_monitor.h`, new `tools/dsp_sim/echo_monitor_sim.cpp`. Header-only, standard C++17. Do not edit `echo_effect.h`.

```cpp
class EchoMonitor {
public:
    void prepare(int sampleRate, int channels, int maxBlockFrames);  // control thread, allocates
    void reset();
    // Any thread, atomics only:
    void setDelayMs(float); void setFeedback(float); void setTone(float);   // same clamps as EchoEffect
    void setReverbMix(float); void setDryGain(float d);                     // d in 0..1
    void setEnabled(bool); void setAutotuneHold(bool);
    void setRoundTripMs(double ms);     // unusable -> 0; clamp 500; ignores moves < 10 ms
    // Audio thread, no locks or allocation:
    void capture(const float* preEcho, int frames, float gain);  // always called; fills repeats()
    float* repeats();                                            // interleaved, may be processed in place
    void correction(const float* full, float* out, int frames, float master);
    bool active() const;      // k < 1, or less than 200 ms since it returned to 1
    int advanceMs() const;    // A in use, for logging
};
```

Rules:
- Copy the loop arithmetic of `EchoEffect::process` (`echo_effect.h:80-121`), including `delayFrames` (line 84), tone coefficient (133-139), the 1e-20 flush (109) and constants (123-127). Per sample: `delayed = buf[w-D]; out = in*gain + fb*LP1(delayed); buf[w] = out; rep = fb*LP2(buf[w-(D-A)])`. The rep read comes after the write, so `A = D` is valid. LP2 has its own state.
- D < 20 ms: feedback 0, so rep is 0.
- D or A change: 20 ms crossfade between the old and new read positions; a change during a fade waits. `MrPlayer::mixRecord` (`mr_player.h:227-253`) does the same thing.
- Feedback and d are smoothed and then snap to the exact target.
- k follows A3 with the 30 ms ramp. **At k == 1, `correction()` writes exact zeros.**
- `frames > maxBlockFrames`: write zeros, never read out of bounds.

Sim, in the style of `echo_tone_sim.cpp` (`gate(n, name, ok, fmt, ...)` at 40-44; non-zero exit on failure), mono and stereo, block sizes 192, 97, 480:

1. Disabled: correction is all zero bits.
2. A = 0, steady state: `rep` equals main `EchoEffect` output minus its dry input within 1e-6, for tone 0 and 0.7.
3. Impulse, D = 300, L = 150 / 200 / 300: repeats leave at `k*D - A` to the sample. D = 120, L = 200: first repeat leaves at 0, spacing stays 120.
4. Unusable L (0, -1, NaN, infinity): A = 0. L = 9999: A = min(500, D).
5. Full Android chain (`EQ5Band` and `ReverbEffect` from the repo, EQ gains non-zero): chain + EQ(correction) equals `EQ(rep) + reverb wet` within -80 dB.
6. Never silent: 0/0/0 keeps k = 1; every preset at `home_screen.dart:54-63` except 원음 reaches k = 0; autotune hold returns to k = 1.
7. No clicks: 220 Hz sine; toggle, hold, D 120<->480, L 150<->300, feedback 0<->0.8, wet across 0.10-0.20. The largest second difference of the correction stays within 3x its steady-state value. Print the measured ratios.
8. Silence after an impulse, 80 s: last block exactly zero, no subnormals.

**Test:** `SRC=echo_monitor_sim.cpp sh tools/dsp_sim/run.sh`. This needs `adb` on PATH (`/c/dev/android-sdk/platform-tools`) and a running x86_64 emulator (`DEV=emulator-5554` by default). None was attached when this plan was written, and this PC has no host C++ compiler on PATH.
So that the sim also runs without an emulator, add a step to `.github/workflows/ios-sim-test.yml` right after `- run: flutter pub get`:
`clang++ -std=c++17 -O2 -I android/app/src/main/cpp tools/dsp_sim/echo_monitor_sim.cpp -o "$RUNNER_TEMP/ems" && "$RUNNER_TEMP/ems"`

---

## Step 3. Closed-loop checks (Bluetooth speaker)

**File:** `tools/dsp_sim/echo_monitor_sim.cpp` only (add gates 9-13; fix `echo_monitor.h` only if a gate finds a bug).

Copy `Chain`, `Voice`, `Res`, `Room` and the loop from `speaker_sim.cpp:45-162`, `HOWL_DB = -30`. Room delay = L minus one block, so the total round trip is L. Use Bluetooth settings: no AEC, master 1.0, gain 1 and 2. The monitor variant sends chain + EQ(correction) through its own `Compressor::limit` copy to the room, with a second `FrequencyShifter` and `FeedbackSuppressor` on `repeats()`.

Matrix: L 150 / 200 / 300 ms; all presets except 원음; plus feedback 0.8 (UI maximum) with reverb 0 and 1.0; each with the cap (0.35) off and on; shifter on and off; at least 3 rooms.

9. Maximum stable gain found by bisection: echo only >= today - 1.0 dB in every cell, and median difference >= 0. (Existing sims show 0.5-0.94 dB noise from loops that are not monotonic, see `echo_tone_sim.cpp:9-13`.) Print the full table for today and echo only.
10. Feedback 0.8, reverb 1.0, cap off, gain 6 dB above the stable limit: output stays finite and <= 0.98.
11. Arrival, shifter off, reverb 0, D = 300, G = -12 dB, impulse: exact L gives arrivals only at `k*D`. With true L 60 ms longer than reported, arrivals appear at D + 60. A = 0 gives arrivals at D + L. Print the times.
12. Toggling the mode every 2 s while singing at 3 dB below the limit: no howl, no click (measure as in gate 7).
13. Falling back to full voice gives the same maximum stable gain as today within one bisection step.

**Test:** as step 2. **If gate 9 fails by more than the tolerance, do not loosen it; report the table to the architect.**

---

## Step 4. iOS engine

**Files:** `ios/Runner/DspBridge.h`, `ios/Runner/DspBridge.mm`, `ios/Runner/AudioEngine.swift`. No Dart yet, so the mode stays off.

**Bridge.** Follow the `pc_*` pattern (`DspBridge.h:15-27`, `DspBridge.mm:13-35`). Include `../../android/app/src/main/cpp/echo_monitor.h` after line 8 of the `.mm`. Expose create, destroy, prepare, reset, each setter, capture, repeats, correction, active and advance_ms as `em_*`.

**Members** (near 169-181 and 204):
`monitor = em_create()`, `monSuppressor = FeedbackSuppressor()`, `monShifter = FrequencyShifter()`, `eqMon = AVAudioUnitEQ(numberOfBands: 5)`, `corrNode: AVAudioSourceNode?`, `corrScratch`, `corrTime: Float64 = -1`, `corrCount = 0`, `corrMisses`, `btMonitorOn = false`, `dryTable: [Float]?`. `em_destroy` in `deinit` (323-326).

**Setters.** Each existing line stays; add the mirror:
- `setEchoDelay` 284, `setEchoFeedback` 285, `setEchoTone` 286: also `em_*`
- `setReverbMix` 303-306: also `em_set_reverb_mix` and `em_set_dry_gain(dryGain(lastReverbMix))`, interpolated from `dryTable`
- `setFrequencyShiftEnabled` 312: also `monShifter.enabled`
- `setAutotuneHold` 315: also `em_set_autotune_hold`
- `setEQBand` 339-344: also `eqMon.bands[band].gain = clamped`

**start().**
- After echo prepare (404-409): prepare and reset the monitor with `dspScratchCapacity` as max block, and restore all cached values.
- After 414-416: prepare the second suppressor and shifter.
- In the EQ loop (438-444): same settings on `eqMon`.
- After 461-464: allocate `corrScratch` the same way.
- Source closure (477): name the timestamp instead of `_` and pass `mSampleTime` to `renderSource`.
- Create `corrNode` like `mrSource` (486-495).
- After line 500 add:
```swift
engine.connect(corr, to: eqMon, format: format)
engine.connect(eqMon, to: preLimitMix, fromBus: 0, toBus: 2, format: format)
```
- After 514-515: `updateMonitor()`, and again one second later if still running.

**Lifecycle.** Attach `eqMon` in `attachPersistentNodesIfNeeded` (819-826). In `internalStop`, handle `corrNode` like `mrNode` (852-856), add `disconnectNodeOutput(eqMon)` next to 861-864, free `corrScratch` next to 871-872. In `resetLocalState` (885-900) do the same without touching the engine.

**renderSource (1175-1225).** Order and arithmetic of the existing code do not change. Add:
- Between `pc_process` (1199) and `echo.process` (1202): `em_capture(monitor, scratch, count, sameGain)`. Compute the gain expression at 1203 once and use it for both.
- After the master loop (1211-1214), if `em_active`: run `monSuppressor` then `monShifter` on `em_repeats`, then `em_correction(monitor, scratch, corrScratch, count, vol)`. Then store `corrTime` and `corrCount`.
- If not active: `corrCount = 0`.

**renderCorr.** Render thread, no DSP. If active and `corrTime == timestamp.mSampleTime` and `corrCount == frameCount`, copy `corrScratch` de-interleaved. Otherwise write zeros. `isSilence` is true only when not active. Active but not matching: `corrMisses += 1`. A miss means the full voice is heard for that block, which is the safe direction. **Do not run the chain from this node.**

**updateMonitor()**, main thread:
```
let bt    = currentRoute.outputs contains .bluetoothA2DP/.bluetoothHFP/.bluetoothLE
let held  = isRecording && recTapNode === limiter          // see step 5
em_set_round_trip_ms(monitor, (in + out + 2*io) * 1000)    // formula of line 1113, without mrSyncTrimMs
em_set_enabled(monitor, btMonitorOn && bt && dryTable != nil && !speakerAecActive && !held)
```
Also call it from `setBtMonitor(_ on: Bool)` (new) and next to both `updateMrRecordDelay()` calls in the route observer (996, 998).

**Probe on the device.** The first time the engine runs on a Bluetooth route, run `ReverbDryProbe.run` once per process on a background queue with the current sample rate and channel count. On success set `dryTable` on the main thread, push the dry gain and call `updateMonitor()`. If `dryAtZero`, `wetAtZero` or `interpErr` misses the step 1 limits, leave `dryTable` nil: the mode is then unavailable. NSLog the report either way as `echomic: bt monitor probe ...`.

**Test:** `flutter analyze`; CI simulator run: existing tests pass and step 1's test still passes.

---

## Step 5. iOS recording, plugin and logging

**Files:** `ios/Runner/AudioEngine.swift`, `ios/Runner/AudioEnginePlugin.swift`, `integration_test/ios_native_test.dart`.

**Recording.** The `limiter` tap would record the output without the dry voice. The `reverb` output still has the full voice, and the code path for tapping it exists (used when an MR is loaded). At lines 560-563:
```swift
let mixMr = mr_state(mr) != 0
...
let tapNode: AVAudioNode = mixMr ? reverb : limiter
```
Make the choice `let tapVoice = mixMr || monitorWanted`, where `monitorWanted = btMonitorOn && Bluetooth route && dryTable != nil`. Use `tapVoice` at 563 and at 602 (`if mixMr {`). `mr_mix_record` adds nothing when no MR is loaded and then applies the C++ limiter.
- Mode off: limiter tap, exactly as today.
- Mode on: same voice content through the C++ limiter instead of Apple's, so limited peaks can differ slightly.
- A take that began on the limiter tap holds the monitor at full voice until it ends (`held` in step 4). Otherwise the dry voice would disappear from the file.

Call `updateMonitor()` before the tap is installed, after `isRecording = true` (626) and after `isRecording = false` (776). In the second case only when `removeTap && isRunning`, like line 780. Set `recTapNode` (625) before relying on `held`.

**Plugin.** After the `setAutotuneHold` case (116-119) add `case "setBtMonitor":` with the same argument pattern (`"on"`).

**routeInfo()** (793-815), add:
- always: `btMonitorSupported` = `dryTable != nil`
- inside `if isRunning`: `outLatencyMs`, `btMonitorAdvanceMs`, `btMonitorMisses`

The probe finishes after the first route event, so in the 50 ms poll, next to the `speakerAecActive` check (245-251), push a route event when `btMonitorSupported` changes.

**Log**, on each enable change and each L change:
`echomic: bt monitor on=.. in=..ms out=..ms io=..ms L=..ms A=..ms misses=..`

**Simulator test.** New group using the live-engine pattern of `ios_native_test.dart:534-594`, including its SKIP when the engine cannot start. The simulator has no Bluetooth route, so add a DEBUG-only method `debugBtMonitor {force: true}` that makes the route test true and runs the probe. Assert:
- engine keeps running through 10 toggles and echo changes
- `btMonitorMisses` does not grow in steady state
- a 2 s recording with the mode on and one with it off both produce readable files
- starting a take with the mode off and then turning it on does not stop the recording

**Test:** `flutter analyze`; CI simulator run.

---

## Step 6. Dart: switch, cap, tip, analytics

**Files:** `lib/audio_engine.dart`, `lib/home_screen.dart`, `lib/analytics.dart`, `test/home_layout_test.dart`, `test/analytics_test.dart`.

**audio_engine.dart**
- After `setAutotuneHold` (115-117): `setBtMonitor(bool on)`, invoking `setBtMonitor` with `{'on': on}`. Catch `MissingPluginException` and ignore it (pattern: `lib/mr_player.dart:50`): Android answers unknown methods with `notImplemented` (`AudioEnginePlugin.kt:252`), and an exception here would break Start.
- `RouteInfo` (152-187): `btMonitorSupported` (default false, `raw['btMonitorSupported'] == true`) and `outLatencyMs` (double?).

Android does not send `btMonitorSupported` until step 7, so the switch stays hidden there.

**home_screen.dart**
- Next to line 79: `const String _kBtMonitorKey = 'btMonitor';`, default false. State near 184: `bool _btMonitor = false; bool _btMonitorSupported = false;`
- Load and save next to 770 and 792. It is not part of the advanced reset.
- Near 651:
```dart
bool get _btMonitorLive =>
    _btMonitor && _btMonitorSupported && _output == AudioOutput.bluetooth;
bool get _capFeedback => _onSpeaker || _btMonitorLive;
```
- Use `_capFeedback` in `_sendFeedback` (654) and `_capActive` (843).
- `_applyRoute` (625-640): store `btMonitorSupported`. Read `_capFeedback` before `setState`; the condition at 636-637 becomes "speakerAec changed or `_capFeedback` changed".
- capNote (1872): on Bluetooth use `'울림만 듣기에서는 에코 반복이 최대 35%예요'` with the same percentage expression; the speaker text stays.
- Start sequence, after `setSpeakerAec` (1331): `await _engine.setBtMonitor(_btMonitor);`.
- `_routeTip` Bluetooth text (645), true in both states: `'블루투스 때문에 소리가 늦게 들려요. 유선 이어폰은 지연이 더 짧아요'`. The pinned finders `'블루투스 때문에'` and `'유선 이어폰은'` still match.
- After the tip block (1477-1496), inside the same scrolling column, shown only when `_running && _output == AudioOutput.bluetooth && _btMonitorSupported`: a `SwitchListTile` in the style of 1739-1754, key `btMonitorSwitch`.
  - title `'목소리 울림만 듣기'`
  - subtitle off: `'늦게 들리는 내 목소리를 빼고 에코와 리버브만 들려줘요'`
  - subtitle on: `'에코와 리버브만 들려요. 녹음에는 목소리도 들어가요. 원음에서는 목소리가 그대로 들려요'`
  - `onChanged`: set state, `_engine.setBtMonitor(v)`, `_sendFeedback()`, `_savePrefs()`
  - while `_recording` and the switch is off: `onChanged: null` (step 5 explains why). Turning it off while recording is allowed.

**analytics.dart**
- `echoStop` (120-135): optional `bool? btMonitor`, logged as `'bt_monitor': 'on' | 'off'` when non-null. Both callers (346-352, 1271-1277) pass `_btMonitor` only when the session's output is Bluetooth and the mode is supported, else null.
- `echoLatency` (100-106): optional `double? outMs` and `bool? btMonitor`. On Bluetooth log `lat_ms` and `out_ms` as rounded ints when usable, and `bt_monitor`. Caller: 705-706. Keep `latency_bucket`.

**Tests**
- `home_layout_test.dart`: let the `route` helper (96-107) pass `btMonitorSupported`. Check:
  - switch absent on speaker, wired, other, on unsupported Bluetooth, and when stopped
  - present and off by default on supported Bluetooth
  - tapping calls `setBtMonitor {on: true}` and persists; the saved value is sent at start
  - with stored feedback 0.55: mode on sends 0.35; off sends 0.55; Bluetooth to wired sends 0.55; Bluetooth to speaker stays 0.35
  - switch-on disabled while recording, switch-off allowed
  - tip present in both states, no SnackBar
- `analytics_test.dart` (style of 50-99): new parameters present on Bluetooth, absent elsewhere.
- Existing layout tests pass without edits to their expectations.

**Test:** `/c/dev/flutter/bin/flutter analyze` and `/c/dev/flutter/bin/flutter test`; CI simulator run.

### TestFlight point (coordinator does the version and upload)

Checks for the owner, iPhone 16 Pro and the Sony speaker, phone near the mouth, start at low volume:
1. Switch appears on Bluetooth. If not, the probe failed on the phone; read the `bt monitor probe` log.
2. 콘서트홀 (220 ms), off then on at the same volume: is the late dry voice gone, does the first repeat feel in time?
3. 노래방 (120 ms): a late first repeat is expected if the latency chip shows more than 120 ms.
4. Raise the volume slowly in both states and note where howling starts.
5. 원음 plays the voice. Holding autotune brings the voice back.
6. Record with the mode on: the voice is in the file.
7. Unplug or switch route mid-session: no silence, no clicks.
8. The latency chip value, or `lat_ms` / `out_ms`: this is the L in use.
9. If possible repeat 2 and 5 with earbuds.

---

## Step 7. Android

**Files:** `android/app/src/main/cpp/audio_engine.h`, `audio_engine.cpp`, `jni_bridge.cpp`, `android/app/src/main/kotlin/com/dailightstudio/echomic/AudioEnginePlugin.kt`.

**audio_engine.h** (160-174, 184-203): `EchoMonitor monitor_; FeedbackSuppressor monSuppressor_; FrequencyShifter monShifter_; EQ5Band eqMon_; Compressor monLimiter_; bool monWasActive_ = false; std::vector<float> corr_; std::atomic<bool> btMonitor_{false};` and `setBtMonitor(bool)`. Existing setters for echo delay, feedback, tone, reverb, shifter, autotune hold and EQ band also set the monitor copies. `setDryGain(1.0f)`, because `reverb.h:38-63` is a true send.

**openStreams**: prepare the new objects next to `audio_engine.cpp:153-167`; `corr_` next to 197-199, with the same capacity as the monitor's max block.

**L**: in `updateMrRecordDelayLocked`, after both readings (276-277) and before the early returns: if the output reading is > 0, `monitor_.setRoundTripMs(out + (in usable ? in : kMrInputLatencyFallbackMs))`. If it is not, keep the last value.

**runDsp**
- After line 374: `monitor_.setEnabled(btMonitor_ && outputRoute_ == kRouteBluetooth && !aec)`.
- Before `echo_.process(buf, numFrames, g)` (375): `monitor_.capture(buf, numFrames, g)`.
- After `freqShifter_.process` (377), if `monitor_.active()`: `monSuppressor_`, `monShifter_` on `repeats()`; `correction(buf, corr_, numFrames, 1.0f)`; `eqMon_.process(corr_)`. Then multiply `corr_` by `master` where `buf` is (384-386).
- The meter (391-395) stays on the full voice.
- No-MR branch (407-413). Not active: the current code, unchanged. Active:
  1. on the first active block, `monLimiter_ = comp_` (plain floats, no allocation)
  2. `recMix_` = copy of `buf`; `comp_.limit(recMix_)`; `recorder_.push(recMix_)`. The recording is bit-identical to today.
  3. `buf += corr_`; `monLimiter_.limit(buf)`; `renderFrames_ += numFrames; return;`
- MR branch: recording lines 426-428 unchanged. At 429, if active, also add `corr_[i]`.

**JNI and Kotlin**: copy the `nativeSetAutotuneHold` pattern (`jni_bridge.cpp:155-159`; Kotlin 215-218 and 479) for `setBtMonitor`. `routeInfo` (409-420): add `info["btMonitorSupported"] = true`. `outLatencyMs` is optional; leave it out.

**Sim**: gate 14 in `echo_monitor_sim.cpp`: the no-MR branch logic with the mode on gives recorder samples bit-identical to today's chain, also across toggles.

**Test:** `flutter analyze`, `flutter test`, `flutter build apk --debug`, the sim, then on an Android phone with Bluetooth if one is available: toggle while singing, record, change route.

---

## Known limits

- Nobody has heard this mode. The 0.10/0.20 wet thresholds and the default need the owner's ears.
- Whether iOS's L contains the speaker's own delay is unknown.
- L > D gives a late first repeat.
- iOS reverb was not modelled in the loop calculation; the closed-loop sim uses Android's reverb. Howl behaviour on the Sony speaker is only settled by the owner's test.
- The first repeat is still a delayed copy of the voice, only quieter and on the beat of the echo.
- "No AEC on Bluetooth" keeps today's behaviour; whether iOS voice processing could work there was not investigated.
