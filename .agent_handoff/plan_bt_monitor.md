# Plan: Bluetooth monitor ("hear only the echo and reverb")

Base commit 8324efe. Every `file:line` below was read at that commit; later steps shift lines in files that earlier steps edit, so match on the quoted code.
Seven steps, one coder run and one commit each. **iOS is complete after step 6 (TestFlight point). Android is step 7.**
**Update: steps 3b, 5b and 6b (measured round trip, end of this file) must also land before TestFlight, so the TestFlight point is now after 6b. Steps 7b and 8 come later.**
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

9. *(Measurement replaced in the step 3 revision.)* Maximum stable gain found by bisection: echo only >= today - 1.0 dB in every cell, and median difference >= 0. (Existing sims show 0.5-0.94 dB noise from loops that are not monotonic, see `echo_tone_sim.cpp:9-13`.) Print the full table for today and echo only.
10. Feedback 0.8, reverb 1.0, cap off, gain 6 dB above the stable limit: output stays finite and <= 0.98.
11. Arrival, shifter off, reverb 0, D = 300, G = -12 dB, impulse: exact L gives arrivals only at `k*D`. With true L 60 ms longer than reported, arrivals appear at D + 60. A = 0 gives arrivals at D + L. Print the times.
12. *(Replaced in the step 3 revision.)* Toggling the mode every 2 s while singing at 3 dB below the limit: no howl, no click (measure as in gate 7).
13. *(Replaced in the step 3 revision.)* Falling back to full voice gives the same maximum stable gain as today within one bisection step.

**Test:** as step 2. **If gate 9 fails by more than the tolerance, do not loosen it; report the table to the architect.**

### Step 3 revision (gates 9, 12, 13): replaces gates 9, 12 and 13 above

**Result: no change to `echo_monitor.h`. One change to steps 4 and 7: the monitor's suppressor and shifter must run on every block, active or not.** Gate limits stay (-1.0 dB, 3x, one path back to today's sound); the measurements change, because today's chain compared with itself fails the old ones.

**Gate 12, clicks. Cause: notch switching in the feedback suppressors, not the toggle.**
- Two modes that were *never* toggled, compared with themselves after a start 3 dB quieter, differ by more than 3x (either way) in 46 of 192 runs, up to 930x and more. Toggled: 9 of 192, worst 5.78. In 5 of the 7 runs where the output exceeds 3x, the peak is in the very block in which a notch changed; in all 7 it is 168 to 1656 ms after the last toggle.
- Decisive test: record the mic signal of the toggled loop, then feed that same signal to a chain with the mode always off, always on, and toggled. Worst ratio over all 192 runs, the 9 failing ones included: 1.000 over the whole run, 1.82 around a toggle. The same peaks are there without toggling.
- Notch steps are in `FeedbackSuppressor` today, on every route. Changing them is outside this feature.
- The coder's fix is confirmed on fixed mic signals with EQ gains set: filters every block, worst 2.44, 0 of 96 runs over 3x; filters only while active, worst 66, 93 of 96 over 3x. Running `eqMon` every block as well changes nothing, so it may stay "only while active". Cost of both filters: 32 us per 4 ms block on the emulator.

**Gate 9. Cause: one melody per cell is a lottery.**
- Over 8 melodies, today's own limit spreads by a median of 1.9 dB per cell, up to 5.9 dB. Today against today with another melody puts 11 to 140 of 468 cells below -1.0 dB. Echo only against today, same melody: 4 to 9.
- Mean of 8 melodies: **0 of 468 distinct cells below -1.0 dB**, worst -0.94, median +1.77. The worst cell sits close to the limit; it is a cap-off cell.
- Vintage, L 200, 700 Hz room, cap off, no shifter: per melody -3.5 to +2.6 dB, mean -0.94 +- 0.86 (standard error). With both suppressors switched off the same cell is +2.11 dB, so the loss comes from how the notches happen to fall, not from the echo path. The app cannot reach this cell: step 6 forces the 0.35 cap whenever the mode is live. Mode on with the cap against today without it: -1.70 against -3.57 dB, so better by 1.9 dB. **No extra cap or level change.**
- The feedback 0.8 / reverb 1.0 cells are a small real loss with the cap off (up to -0.82, standard error 0.2). With the cap on, against today without it: at least +1.1 dB.
- What the owner gets (mode on with cap, against mode off as today): median +3.8 dB, worst cell -0.41 dB (우주). Per preset, median: 노래방 +5.0, 콘서트홀 +1.8, 동굴 +4.3, vintage +5.1, tunnel +1.6, 우주 +0.7. For one single melody it can still howl up to 1.6 dB earlier (more than 1 dB earlier in 0.4 % of the 2304 cell and melody pairs).

**Gate 13.** After the fallback the chain is today's chain: on the same mic signal the output is **bit-identical** to a chain whose mode was never on, from 87 ms after the hold at the latest (156 cells). The stable limit is then the same by construction. The old gate compared two different histories.

#### Work for the coder

Only `tools/dsp_sim/echo_monitor_sim.cpp` (the uncommitted version is the base), `tools/dsp_sim/run.sh` and the header comment of the sim. A working prototype of the short run is in `.scratch/bt_step3_proto/f1.cpp` (local, not in git; builds with the include path of `run.sh`). Rewrite it in the sim's style; do not include it.

1. **Songs.** `howls()` and `maxStable()` (514-540) get `int song`: `voice.t = 0.5 * song; voice.ph = 0.7 * song`. Remove the `FALLBACK` mode (509, 512, 524) and its use in `boundaries` (603, 608-609, 619-620).
2. **Two sizes.** `static const bool full = getenv("SIM_FULL") != nullptr;`

| | Short (default, CI) | Full (`SIM_FULL=1`, on demand) |
|---|---|---|
| gates 1-8, 10, 11 | same | same |
| gate 9 cells | 8: cap on, L 200, room 2200+3100, gain 1, one per setting, shifter on for odd setting index | all 576 (468 distinct, `canonical`) |
| gate 9 melodies | 4 | 8 |
| gates 12a, 13 cells | the same 8 | the 48 with cap on and L 200 |
| gate 12b | not run | run |

3. **Gate 9.** Per cell, the mean over the songs of (echo only - today). Pass: every cell >= -1.0 dB and median >= 0. In the full run print the table of means, and as information only, without a gate: today's mean of songs 0-3 minus its mean of songs 4-7 (worst, count below -1.0), and mode on with cap against today without cap (worst, median).
   Limit for the gates below = min(mean today, mean echo only) of that cell.
4. **Gate 10.** Fixed loop level +6 dB instead of a level from gate 9. It is at least 6 dB above the limit of all 36 cells.
5. **Gate 12a, clicks, same mic signal.** For each cell, a melody and a 220 Hz sine (10 s, sine faded over 50 ms, 14 s in total):
   - Record the mic signal of a closed loop at limit - 3 dB: mode on for the melody, off for the sine.
   - Feed it without a loop to four chains with EQ gains 6, -4, 5, -6, 8 on `eq` and `eqMon`: off, on, toggled, and toggled with the filters running only while active. First toggle at 1.37 s, then every 1.03 s.
   - For the last one give `Chain` a member `bool filtersAlways = true` and use `if (monitor && (filtersAlways || act))` at line 468.
   - Window per toggle: 50 ms before to 250 ms after. Skip it if neither steady run reaches 0.001 there.
   - Ratio of largest second differences in the window: correction against the always-on run, output against the larger of on and off. Pass: <= 3.0.
   - **Control: the "only while active" chain must exceed 3.0 in at least one run**, otherwise the gate measures nothing and fails.
6. **Gate 12b, howls (full only).** The current `toggleRun` with songs, all cells with cap on and L 200, 8 songs each, melody only, at limit - 3 dB, modes off, on, toggled every 2 s. Pass: total howls toggled <= max(off, on). A limit averaged over melodies still leaves a few howls in steady modes, so zero is not a valid demand. Measured, 768 runs per mode with gain 1 and 2, shifter on and off: off 9, on 2, toggled 5; at 6 dB below the limit 0, 0, 0.
7. **Gate 13.** Same mic signals: one chain with the mode never on, one with it on and `setAutotuneHold(true)` at 3 s. Pass: the outputs differ before 3 s, and are bit-identical from 3.25 s to the end.
8. **run.sh**, last line: `adb -s "$DEV" shell "SIM_FULL=$SIM_FULL /data/local/tmp/sim"`; test for a non-empty value in the sim (`getenv` returns an empty string otherwise).
9. The CI step in `ios-sim-test.yml` stays as it is: the default is the short run.

**Expected.** Prototype on the emulator, 4 processes: 38 s for the whole short run (open loop 14, gate 9 17, gates 12a and 13 5.5). All pass: gate 9 worst +0.12 dB (우주), gate 12a worst 2.44 with the control at 31, gate 13 identical from 80 ms. Not timed on the CI machine. The full run is about 35 minutes, calculated from the short one. If CI takes more than about a minute, drop gate 9 to 3 songs before touching anything else.

**Test:** the short run on CI, the full run once locally. Its log goes to `.agent_handoff/bt_monitor_step3_gates.log`. If gate 9 or 12a fails in the full run, report it; do not loosen it.

**Step 4 can start now, in parallel.** The header and its API do not change, and the files do not overlap.

**Not covered:** the sim uses Android's reverb and limiter; iOS has Apple's.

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
- After the master loop (1211-1214): run `monSuppressor` then `monShifter` on `em_repeats` **on every block, active or not**. Run only while active, their stale state clicks at the next activation (up to 66x, step 3 revision).
- Then, only if `em_active`: `em_correction(monitor, scratch, corrScratch, count, vol)`, and store `corrTime` and `corrCount`.
- If not active: `corrCount = 0`. The filters above still run; `scratch` is not touched.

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
- After `freqShifter_.process` (377), **on every block, active or not**: `monSuppressor_`, `monShifter_` on `repeats()` (reason: step 3 revision). Then, only if `monitor_.active()`: `correction(buf, corr_, numFrames, 1.0f)`; `eqMon_.process(corr_)`. Then multiply `corr_` by `master` where `buf` is (384-386).
- The meter (391-395) stays on the full voice.
- No-MR branch (407-413). Not active: the current code, unchanged (the monitor's filters have run, `buf` is untouched). Active:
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

---

# Addition: measured round trip (steps 3b, 5b, 6b, 7b, 8)

New requirement: the mode must work on every Bluetooth speaker, not on one tuned model. Steps 1 to 7 keep their numbers and content. **The `echo_monitor.h` API does not change**: a measured value goes through `setRoundTripMs`, whose existing 20 ms crossfade and 10 ms threshold already make the update click-free.

| Step | What | When |
|---|---|---|
| 3b | `delay_probe.h` + sim | **before TestFlight**; independent, can start now |
| 5b | iOS measurement | **before TestFlight**; after 3b and 5 |
| 6b | Dart button and texts | **before TestFlight**; after 5b and 6 |
| 7b | Android measurement | after TestFlight; after 7 |
| 8 | Feedback canceller, sim only | after TestFlight, optional, wires nothing |

**The TestFlight point moves from "after step 6" to "after step 6b".** Anchors below were read at cda8be7. Steps 4 to 6 shift them, so match on the quoted code.

## B. Design

### B1. Choice: an explicit measurement, started by a button

Five quiet chirps, about 4.5 s in total. The app offers it when the mode is on and the device is unmeasured. It never plays by itself.

Passive correlation while singing is rejected. The emitted signal is a delayed copy of the same voice, so the voice's own rhythm and repeats look like returns, and headphones give nothing to correlate. Two simple estimators were modelled in NumPy on synthetic singing:
- GCC-PHAT, 10 s: 0-50% correct, with the same score with and without an acoustic path.
- Envelope correlation, 20 s: 12-60% within 15 ms with a path. Median correlation was 0.06-0.09, and 0.06-0.07 with **no** path, so a wrong result cannot be recognised.

This does not prove that every passive method fails. A combination was not chosen, because the passive half would need a confidence test that these models did not find.

### B2. What is measured

In render-clock frames: from the frame where a chirp is emitted to the frame where it appears in the raw ring read (`ring.readInterleaved`, `AudioEngine.swift:1192`). That covers the speaker's own delay, the codec, both IO sides, the ring, and the air path from speaker to phone. It is the same loop that L stands for, and it needs no host clocks.

Detection rule (**the matching, acceptance and result bullets are replaced by "Step 3b revision"**; chirp and gaps stand, and the table below is for the original rule):
- Chirp: linear 700 to 3500 Hz, 80 ms, Hann window, peak 0.1.
- Start gaps 700, 770, 730, 810 ms. The uneven spacing rejects periodic music.
- For each chirp, matched filter over lags 20-600 ms, take the largest |r|.
- **Accept only if at least 4 of 5 lags are within 5 ms of their median.**
- Result: normalise each agreeing |r| curve to its own maximum, sum them, and take the **earliest** lag that reaches 0.6 of the summed maximum. The largest peak alone picked a strong reflection in about 3% of runs.

NumPy results at 16 kHz with synthetic singing and synthetic chords plus drums. "Level" is chirp rms against background rms:

| Case | Accepted | Accepted but > 10 ms wrong |
|---|---|---|
| level 0 to -12 dB, no reflections | 100% | 0 |
| level -18 dB | 100% singing, 76-80% music | 0 |
| six strong random reflections, 0 to -12 dB | 96-100% | 0 with the 0.6 rule |
| no acoustic path (headphones) | 0 of 3000 | - |
| first chirp lost, -12 dB | 100% | 0 |
| true delay 620-1200 ms | 0 of 600 | - |

Real rooms, real music and the iPhone mic's own processing are not in this model.

### B3. Memory per device

`AVAudioSessionPortDescription.uid` is documented as "A system-assigned unique identifier (UID) for the port." Apple does not say whether it survives a reconnect, reboot or new pairing. The owner check below settles it. If it does not survive, the fallback is a new measurement, not a wrong one.

Store `extra = measured - reported` per uid, and use `L = reported now + extra`. Changes that iOS does report are then still followed. The uid and the device name never leave the phone: not in analytics, not in NSLog.

### B4. Cases

| Case | Behaviour |
|---|---|
| Measurement rejected | Nothing stored. L stays as it was (stored value, else reported). |
| Headphones, mic hears nothing | Rejected, reported L is used. The text suggests holding an earpiece to the phone's mic. |
| Delay changed after reconnect, or drift | **Not detected automatically.** The button stays available as '다시 맞추기'. |
| Other music playing | Measure anyway. If rejected and `isOtherAudioPlaying`, ask to pause it. |
| MR playing or recording | Refused, with a text. |
| Start recording, MR play, route change or stop during it | The measurement is cancelled and nothing is stored. |
| Delay above 600 ms | Rejected. |

This replaces two statements above: A4 "No new number is shown" and A8 "latency chip (still the true delay)". On a measured device the chip shows the measured L.

### B5. Does the long Bluetooth delay change the canceller verdict? No.

- Step 12 (4480766) was **given** the true delay, so an unknown delay was not why it failed. It failed gate 4 (leave the voice alone when there is no path) and gate 5 (distortion).
- The cause is that the speaker signal is a processed copy of the voice. A held note is predictable from its own past at any delay.
- NumPy check of this point (simple NLMS, synthetic voice, shifter on, **no** acoustic path). Estimated "feedback" power relative to the mic, where lower is better:

| | 40 ms | 200 ms | 300 ms |
|---|---|---|---|
| song, dry + echo | -5.6 dB | -5.0 | -6.0 |
| song, echo only | -6.5 | -6.8 | -7.2 |
| held note, echo only | -6.1 | -7.7 | -6.1 |

  A harmless canceller would be near the -20 dB voice limit of plan 12b. The delay moves it by 2 dB at most.
- Bluetooth also adds codec distortion, possible clock drift, and a longer room response than 512 taps (10.7 ms) can cover. This point is reasoning, not measured.
- The frequency-domain retry (8d79fbb) and the tone guard (92d2847) are not reopened by this.

Step 8 is one cheap check with the real `afc.h`. If it fails, the topic is closed.

---

## Step 3b. `delay_probe.h` and its sim (before TestFlight)

**Files:** new `android/app/src/main/cpp/delay_probe.h`, new `tools/dsp_sim/delay_probe_sim.cpp`, `.github/workflows/ios-sim-test.yml`. Do not touch `echo_monitor_sim.cpp`: step 3 is being written there.

```cpp
class DelayProbe {
public:
    void prepare(int sampleRate);            // control thread, allocates chirp table and capture buffer
    void start();                            // control thread, only while idle
    void cancel();                           // any thread, atomic
    // Audio thread, no locks or allocation. mic = raw input before any processing, interleaved.
    // Adds the chirp to out (mono value to every channel). Returns the gain target for the voice: 0 or 1.
    float process(const float* mic, float* out, int frames, int channels);
    enum State { kIdle, kRunning, kCaptured, kCancelled };
    State state() const;
    // Worker thread, only in kCaptured. Milliseconds, or -1 when rejected.
    double analyse() const;
    void finish();                           // control thread: back to kIdle
};
```

- Timeline in frames: 600 ms lead-in (voice muted, no chirp), then the five chirps, then 680 ms after the last start. Gain target 0 until `kCaptured` or `kCancelled`.
- Capture a mono sum of `mic` from the first chirp on. All buffers are allocated in `prepare`.
- `analyse` follows B2. Stepping the lag by 4 frames is precise enough and cuts the cost by four.

**Gates**, own `main`, non-zero exit on failure, copying the `gate(...)` helper of `echo_monitor_sim.cpp:52`. At 44.1 and 48 kHz, block sizes 192, 97 and 480, at least 200 seeds per cell:

1. Clean path, L 30-590 ms: always accepted, error <= 2 ms.
2. Level -12 dB in white noise, synthetic singing, and chords with drums on a steady beat: >= 95% accepted, none more than 10 ms wrong.
3. As 2, with six reflections 2-60 ms late, gains up to +-0.9: >= 90% accepted, <= 1% wrong.
4. No path, 1000 runs per background and digital silence: **0 accepted**.
5. First chirp lost: >= 95% accepted. Two lost: never wrong.
6. L 620-1200 ms: 0 accepted.
7. Output is exactly zero outside chirps, peak <= 0.1, no NaN. After `cancel()` the gain target is 1 and no further chirp starts.
8. Print the time of one `analyse()`.

**Test:** `SRC=delay_probe_sim.cpp sh tools/dsp_sim/run.sh`, and a second line in the existing CI step "Echo monitor DSP sim", same `clang++` command with the new file. **If gate 2, 3 or 4 fails, do not loosen it; report the table to the architect.**

### Step 3b revision (after fc9c1e1): replace the acceptance rule in `analyse()`

**Decision: change the detection, keep every gate limit.** Gate 3 found a real weakness. The per-chirp "largest peak" vote throws away good measurements when two reflections are almost equally strong. The added 600-640 ms check is right in principle, but it moves from the single chirps to the summed curve.

**Evidence** (NumPy port of `delay_probe_sim.cpp`, 44.1 kHz only, not the C++ itself). The port reproduces the reported failure: 91 / 91 / 97% accepted for white / singing / music. All 995 rejected gate 3 runs in the first model run had at least 4 of 5 top lags on true returns. The table is a separate run with new seeds, made after the thresholds were chosen. Cells are accepted / of those more than 10 ms wrong:

| Case | runs | fc9c1e1 | new rule |
|---|---|---|---|
| Gate 2, all backgrounds | 4800 | 4800 / 0 | 4800 / 0 |
| Gate 3 white | 3200 | 2939 / 5 | 3184 / 4 |
| Gate 3 singing | 3200 | 2915 / 3 | 3181 / 4 |
| Gate 3 music | 3200 | 3096 / 2 | 3186 / 2 |
| Gate 4 no path, all backgrounds | 96000 | 1 / 1 | **0** |
| Gate 5 one lost | 4800 | 4800 / 0 | 4800 / 0 |
| Gate 5 two lost | 9600 | 285 / 0 | 550 / 0 |
| L 601-1200, no reflections, background +12 to -40 dB | 38400 | 0 | 0 |
| L 601-1200 **with reflections**, clean | 4800 | 11 / 11 | 0 |
| L 601-760 **with reflections**, music | 9600 | 29 / 29 | 1 / 1 |

What was tried and rejected:
- Counting support on the summed curve alone (4 of 5 chirps reach 0.5-0.8 of their own peak there): with no path it accepted up to 92% of singing runs, and still 14% at its strictest setting. Conditions 1 and 3 below are what make it safe.
- Keeping the old rule as an alternative way in ("old or new"): it brings the old rule's false accepts back.
- Dropping the check past 600 ms: 413 of 4800 clean late runs with reflections were accepted, 376 of them wrong.

**Change `delay_probe.h`, `analyse()` and constants only.** Timeline, chirps, class API and `match()` stay.

1. In `prepare`, size the curves up to the guard: `lagCount_ = (frames(kGuardLagMs) - frames(kMinLagMs)) / kLagStep + 1`. Add `usableCount_ = (frames(kMaxLagMs) - frames(kMinLagMs)) / kLagStep + 1`.
2. Compute each chirp's curve over 20-**640** ms and its largest value. Remove the per-chirp guard loop. A chirp whose peak is not > 0 has no lag and is left out of every sum.
3. Divide each curve by its own peak. Sum all of them into `S`. Let `p` be the index of the largest `S`.
4. Reject if `p >= usableCount_`. **This replaces the coder's 600-640 ms rule.**
5. Reject unless all three hold:
   - **Cluster:** some 4 of the 5 top lags lie within one 60 ms span (sorted lags: `t[3]-t[0]` or `t[4]-t[1]`).
   - **Support:** at least 4 chirps reach >= 0.85 of their own peak within +-0.5 ms of `p`.
   - **Uniqueness:** the largest `S` more than 60 ms away from `p`, searched up to 640 ms, is <= 0.6 of `S[p]`.
6. Sum again, only the 4 chirps with the best support. Return the earliest lag that reaches 0.6 of that sum's maximum (`kFirstArrival`, unchanged).

New constants: `kClusterMs = 60`, `kSupport = 0.85f`, `kSupportMs = 0.5`, `kUnique = 0.6f`. Remove `kAgreeMs`. `analyse()` needs one more preallocated curve (`S` and the second sum can share it, one after the other). Update the class comment, which still says "agree within 5 ms".

**Change `delay_probe_sim.cpp`:**
- Gates 1 to 8 keep their limits and cells. Splitting by block size is redundant, as reported, but harmless: do not loosen or merge it.
- Add gate 9: L 601-760 ms with reflections, clean and all three backgrounds, 1200 runs each: at most 3 of 4800 accepted. The present gate 6 has no reflections and so cannot see this case.

**Test:** as step 3b. Report the gate 3 table and the gate 4, 6 and 9 counts. If a gate fails, do not move a threshold; return the table to the architect.

**Remaining limits:** 48 kHz was not modelled, the C++ gates cover it. Reflections more than 60 ms late and above 0.6 of the peak cause a rejection, which is the safe direction. About 0.1% of accepted runs with strong reflections are still more than 10 ms wrong, the same as before. With two chirps lost **and** strong reflections, 4 of 3200 runs were wrong (old rule: 0); that is outside gate 5, and the button can be pressed again.

---

## Step 5b. iOS measurement (before TestFlight)

**Files:** `ios/Runner/DspBridge.h`, `ios/Runner/DspBridge.mm`, `ios/Runner/AudioEngine.swift`, `ios/Runner/AudioEnginePlugin.swift`, `integration_test/ios_native_test.dart`.

**Bridge:** expose the class as `dp_*`, same pattern as `em_*` in step 4.

**Render, `renderSource`.** Current code at 1192:
```swift
ring.readInterleaved(into: scratch, frameCount: count)

hpf.process(scratch, frameCount: count, channels: channels)
```
- While the probe runs, call `dp_process` right after the ring read, with `scratch` as mic and a preallocated, zeroed chirp buffer as out.
- Then multiply `scratch` by a gain that ramps to the returned target over 50 ms. Muting the input stops the loop, and keeps chirp returns out of the echo buffer.
- Apply the same gain to `scratch` after the master loop (`scratch[i] *= vol`) and to `corrScratch`, so old repeats are silent too. The reverb tail rings out by itself.
- Add the chirp buffer to `corrScratch` and set `corrTime` / `corrCount`, even when `em_active` is false (zero `corrScratch` first). The chirp then passes `eqMon` but not the reverb. `renderCorr` must treat "probe running" as active.
- When no probe runs and the gain is exactly 1, none of this code changes a sample.
- The monitor's suppressor and shifter keep running on every block during the probe too (step 4).

**Control, main thread, `measureBtDelay(completion:)`.** Refuse with a reason: `notRunning`, `notBluetooth`, `recording` (`isRecording`), `mrPlaying` (`mr_state(mr) == 2`), `busy`.
1. Remember the output port uid, the reported ms and `corrMisses`.
2. `dp_start`. Poll the state from the main thread. On `kCaptured`, run `dp_analyse` on a background queue.
3. Back on main, reject if the uid changed, `corrMisses` grew, or the result is < 0.
4. Accepted: `extra = measured - reported`, store it, call `updateMonitor()`.
5. Always `dp_finish`, on every path.

Cancel from `internalStop`, `startRecording`, the route observer (985) and the plugin's `mrPlay` case. `internalStop` must not free or re-prepare the probe while `dp_analyse` runs: wait for that queue first.

**Store:** `UserDefaults`, one dictionary `btDelayExtraMs` of uid to Double. Only accepted results are written.

**L in one place:**
```swift
private func loopLatencyMs() -> (ms: Double, measured: Bool)   // reported formula + extra for the current Bluetooth uid
```
Use it in `updateMonitor()` (step 4) and in `routeInfo()` for `latencyMs` (811-812). **Leave `updateMrRecordDelay()` (1112-1121) as it is**; see the limits.

**Plugin:** `case "measureBtDelay":` returns `{ok, reason, measuredMs, extraMs, otherAudio}`, reasons as above plus `cancelled` and `notHeard`. `otherAudio` is `AVAudioSession.sharedInstance().isOtherAudioPlaying`. After success call `pushRoute()`. `routeInfo` on Bluetooth also gets `btDelayMeasured` and, if measured, `btDelayExtraMs`.

**Log:** `echomic: bt delay ok=.. reason=.. measured=..ms reported=..ms extra=..ms`. No uid, no name.

**Simulator test.** The simulator has no Bluetooth route, so extend step 5's `debugBtMonitor` with `loopbackMs`: the mic input of `dp_process` is then the emitted chirp delayed by that many ms, and the uid is `debug`. Use the same SKIP rule when the engine cannot start. Assert:
- `loopbackMs: 230` gives 230 +- 3 ms and `btDelayMeasured` true; the value is still used after stop and start
- without loopback: `notHeard`, and the stored value is unchanged
- refused while recording; starting a recording during a measurement cancels it and the file is readable
- the engine still runs afterwards and `btMonitorMisses` is stable

**Test:** `/c/dev/flutter/bin/flutter analyze`; CI simulator run.

---

## Step 6b. Dart button, texts, analytics (before TestFlight)

**Files:** `lib/audio_engine.dart`, `lib/home_screen.dart`, `lib/analytics.dart`, `test/home_layout_test.dart`, `test/analytics_test.dart`.

**audio_engine.dart:** `measureBtDelay()` returning a small result class; `MissingPluginException` counts as failed. `RouteInfo` gets `btDelayMeasured` (bool?, null when the platform does not send it) and `btDelayExtraMs`.

**home_screen.dart:** directly under step 6's `btMonitorSwitch`, only when `_btMonitorLive && _running` and `btDelayMeasured != null`: one text line and one `TextButton`, key `btDelayButton`. No dialog, no SnackBar, no automatic start.

| State | Text | Button |
|---|---|---|
| not measured | `'이 기기에 맞추면 에코 박자가 더 정확해져요'` | `'소리 박자 맞추기'` |
| running | `'삐 소리로 맞추는 중이에요. 잠깐 조용히 해 주세요'` | disabled |
| measured | `'이 기기에 맞췄어요'` | `'다시 맞추기'` |
| not heard | `'소리를 잘 못 들었어요. 볼륨을 조금 올리고 폰을 스피커 가까이 두세요. 이어폰은 한쪽을 폰 마이크에 대 주세요'` | `'다시 맞추기'` |
| not heard, other audio playing | `'다른 앱의 음악을 잠깐 멈추고 다시 해 주세요'` | `'다시 맞추기'` |
| recording or MR playing | `'녹음이나 반주를 멈춘 뒤 맞출 수 있어요'` | disabled |

- After a cancel, return to the previous state without an error text.
- A failed text disappears on a route change or stop.
- The chip needs no change: `latencyMs` already carries the L in use.

**analytics.dart:** event `bt_delay_measure` with `result` (`ok` or the reason), and on success `measured_ms` and `extra_ms` as rounded ints. `echoLatency` gets `lat_src`: `measured` or `reported`, on Bluetooth only. No uid, no name.

**Tests:** button absent when the switch is off, on other routes, when stopped, and when the platform does not send `btDelayMeasured`; each state shows its text; a tap calls `measureBtDelay` exactly once; nothing is called without a tap; no overflow at the large text sizes the layout tests already use; analytics parameters present and absent as described.

**Test:** `/c/dev/flutter/bin/flutter analyze` and `/c/dev/flutter/bin/flutter test`; CI simulator run.

### More owner checks at the TestFlight point (now after step 6b)

10. Before measuring, note the chip value and listen to 콘서트홀. Measure, then compare: is the repeat closer to the beat? The chip difference is the delay iOS did not report.
11. Measure three times without moving anything. The values should agree within about 10 ms.
12. Turn the speaker off and on: does it still say '이 기기에 맞췄어요'? Repeat after restarting the phone. This tests whether the uid survives.
13. After that reconnect, measure again. If the value moved by more than about 20 ms, one stored value per device is not enough; report both numbers.
14. Measure with music playing from another app, and at low volume. A refusal is fine, a wrong value is not.
15. With earbuds in the ears: it must fail and keep the default. With one earpiece at the phone's mic: it may succeed.
16. Are the chirps too loud or too quiet? The level is one constant.
17. If possible, repeat 10 and 11 on a second speaker of another brand. One speaker cannot show that it works on every speaker.

---

## Step 7b. Android measurement (after TestFlight)

**Files:** as step 7.

- `runDsp`: `dp_process` equivalent on the input buffer before any processing; add the chirp where step 7 adds `corr_`. Same muting, refusals and cancels as 5b.
- L: in `updateMrRecordDelayLocked`, where step 7 calls `monitor_.setRoundTripMs(...)`, add the stored extra. The MR delay itself stays unchanged.
- Device key: **to be verified first.** Candidates are `AudioDeviceInfo.getAddress()` (API 28) and `productName`; whether the address is real or masked without a Bluetooth permission was not checked. Do not add a permission for this. If no key is stable, keep the value for the current connection only.
- `outputKind()` (Kotlin, 384-400) returns a kind, not a device. With two Bluetooth outputs attached the key can be ambiguous: do not store in that case.

**Test:** as step 7, plus one measurement on a real phone and speaker.

---

## Step 8. Canceller, sim only (after TestFlight, optional)

**File:** `tools/dsp_sim/echo_monitor_sim.cpp` only, behind env `AFC_BT=1` so CI is not gated by it. Nothing is wired into the app.

Put the unmodified `afc.h` in front of step 3's echo-only chain, as `afcSetup()` does (`speaker_sim.cpp:366-373`): `process` on the mic, `pushReference` with what is sent to the speaker, delay = true L. Its reference ring holds 16384 samples (341 ms at 48 kHz), enough for L = 300.

Matrix: L 150 / 200 / 300; held notes and moving notes; shifter on; feedback 0.35; mu 0.005 and 0.0015; delay error 0 and 5 ms; clock drift 0 and 50 ppm.

Pass only if **all** hold, with the limits of steps 12 and 12b:
1. No path: change to the voice <= -20 dB.
2. Added stable gain over echo only without the canceller: median >= +6 dB, minimum >= +3 dB.
3. Voice distortion at 3 dB below the limit: at least 6 dB better than without it.

**If any fails, record the table in this file and close the topic. Do not tune further.** If all pass, return to the architect; that is not permission to wire it.

---

## Added limits

- "Every Bluetooth speaker" means every speaker the phone's mic can hear, up to 600 ms. For the rest the mode falls back to the reported L.
- L > D still gives a late first repeat, however exact L is. Measuring cannot fix that.
- The measurement does not lower howl risk by itself.
- The MR recording delay uses the same reported latency, so it may have the same error on Bluetooth. Not changed here; it needs its own decision.
- Whether the iPhone's mic processing alters the chirp is unverified until check 11.

## Step 6c: review fixes before TestFlight (2026-12-26)

Review of b37e318..8a2426d. No crash, stuck mute or lost voice in a take was found. 6c-native and 6c-dart run in
parallel on disjoint files; the contract below is fixed.

### Contract (native -> Dart)
- `route` event and routeInfo get `btMonitorState`, a string:
  - `off`: switch off, not Bluetooth, mode unavailable, or AEC on.
  - `held`: switch on, but the current take taps the limiter, so the full voice stays until the take ends.
  - `missing`: enabled, but the correction does not reach the mixer (hand-off misses keep happening), so the full
    voice is heard.
  - `on`: the correction is being applied.
  The event is pushed when the state changes. A single miss does not flip the state; continuous missing for about
  0.5 s does, and about 0.5 s without a miss brings it back.
- `btMonitorMisses` stays. New `btMonitorProbe`: `none` | `ok` | `failed` (failed = every retry used up).
- `measureBtDelay` gets the reason `interrupted`: chirp blocks were lost, the volume is not to blame.
- `setBtMonitor(false)` cancels a running measurement (reason `cancelled`).

### 6c-native (ios/Runner, android/app/src/main/cpp/delay_probe.h, tools/dsp_sim, integration_test)
1. The state above (F1), computed in one place and used by routeInfo, the event and the log line.
2. F2: read the reported latency when the measurement ends, not when it starts; store measured minus that.
3. F3: `mixMrIntoTap` must run the limiter even when the tap's sample time is invalid; only the MR history is skipped.
4. F4: reverb probe: at most 3 tries per process, the next one at the next updateMonitor on Bluetooth.
5. F5: build the correction from the unfaded scratch, so the fade is applied to it once.
6. F6: see the contract.
7. F7: a chirp that is cut by a cancel fades out (about 5 ms) instead of stopping within one sample. The fade belongs
   to the audio thread and must survive finish() and an immediate new start().
8. F8: analyse() gives up when the state leaves kCaptured, checked often enough that cancel waits under about 10 ms
   (a full chirp curve is too coarse).
9. F9: `interrupted`, see the contract.
10. F16: corrMisses atomic. F17: dp_start returns whether it started; if not, answer `busy` at once.
11. F14: integration tests on audio content, with a DEBUG-only test tone in place of the mic (none of it in Release):
    - mode on, echo feedback and reverb at a setting where the dry tone is separable: the dry tone at the limiter's
      output falls by at least 30 dB against mode off, and comes back when the mode goes off;
    - a take made with the mode on contains the dry tone at the level of a take made with the mode off (1 dB);
    - `btMonitorState` goes on / held / on through the existing take sequence;
    - cancel through setBtMonitor(false) while measuring.
12. Simulation gates for 7 and 8 in tools/dsp_sim. No existing limit is loosened.

### 6c-dart (lib, test)
1. Parse the new keys. The feedback cap applies in `on` and `missing`; not in `held` or `off`. The subtitle promises
   echo and reverb only in `on`. `held`: 녹음이 끝나면 적용돼요. `missing`: 지금은 원래 목소리도 같이 들려요.
   The measure block shows in `on` and `missing`. No second derivation of "live" in Dart.
2. `interrupted`: 소리가 잠깐 끊겼어요. 다시 맞춰 주세요. Analytics `result` = interrupted.
3. F11: a latency read on a measured Bluetooth device is not remembered for the next start.
4. Analytics: echo_latency on Bluetooth also carries `bt_state`, `bt_misses`, `bt_probe`.
5. E174.1: on iOS a `save_fail` caused by a full disk is not sent at all (relabelled it still tells); Android unchanged.

### Left on purpose
- F10 (chirp level and EQ): decide after the owner's check 16.
- F12 (cap reaches native up to 50 ms late once): harmless.
- F15 (cannot switch on again during a take): harmless.
- F13: before the stores, measure the render time per block with the switch off on the oldest iPhone available. If it
  matters, run the monitor's chain only on a Bluetooth output. Not a reason to hold TestFlight (iPhone 16 Pro).

## Step 6d: re-review fixes (2026-12-26)

Re-review of ace8f98 + 4edd91a: five low findings, all fixed here by one coder (native and Dart together).
- A. Feedback cap at start: `_toggle` sends the feedback before `start()` with the state still `off`, so the mode runs
  uncapped until the route is read. When the switch is on, the mode supported and the output Bluetooth, send the capped
  value first; relax it once the real state says otherwise.
- B. The auto-tune hold keeps the full voice, but the state says `on`. New state `tuned`: enabled, but the auto-tune
  hold keeps the voice in. Subtitle in the wording the app uses for auto-tune: with it on, the own voice is heard too.
  The cap and the measure block behave as in `on`. A hold shorter than about 0.5 s does not flip the state.
- C. `btMonitorState` is `off` while the engine is not running, and a stop followed by a quick start still pushes `on`.
- D. A route event equal to the values Dart already has is not a route change (keeps the failure line, no new latency
  sample).
- E. The miss count for a measurement is taken when the capture ends, not after the analysis. In `missing` the measure
  block is hidden, and native refuses with `interrupted` at once.
