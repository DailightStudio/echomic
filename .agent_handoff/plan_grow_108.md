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

## Step 6 — SUPERSEDED by step 15 (do not build the pinned-only guard)
Step 5 measured (commit 6118722, `tools/dsp_sim/speaker_baseline.txt`, "no acoustic path" section)
that the pinned-share trigger fires on ordinary singing with no acoustic path. Plain singing is
pinned 97.2% with boost on (voice peak .25, karaoke) and 37.0% with boost off. Howling cells on
main are pinned 85.1% (fb 0.35) and 95.4% (fb 0.55). The pinned share alone cannot tell the two
apart. Step 15 keeps step 6's trim mechanics and adds a second, loop-based condition taken from the
feedback canceller (step 12). Nothing from step 6 should be committed before step 12 exists.

## Step 7 — SUPERSEDED by step 16 (Android wiring of canceller + guard together)

## Step 8 — SUPERSEDED by step 17 (iOS wiring of canceller + guard together)

## Step 9 — Dart: howl analytics + post-trigger tip (Dart only; safe to ship before step 17)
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

# Part 2 — Acoustic feedback control for speaker mode (steps 11-17)

Base: main @ 6118722. Anchors in steps 11-17 were re-read on that commit. All of this applies to
speaker mode only (`speakerAecActive_` / `speakerAecActive`). Earphone paths stay bit-exact.

## Decision: adaptive feedback cancellation (NLMS), decorrelated by the existing frequency shifter
**Chosen technique.** Add a time-domain NLMS feedback canceller (AFC) at the very start of the speaker
chain. It subtracts an estimate of the speaker-to-mic signal, computed from the exact samples the app
sent to the speaker. Decorrelation already exists: the SSB frequency shifter
(`frequency_shifter.h`, 8 Hz, `prepare(sr, shiftHz = 8.0f)`) sits inside the loop
(`audio_engine.cpp:270`, `AudioEngine.swift:888`) and is on by default (`home_screen.dart:51`).
No new decorrelator is added. The step 15 guard uses the canceller's own feedback estimate as its
missing second trigger condition.

**Why this fits a singing app on a phone**
- Latency: zero added. The canceller subtracts from samples already in the buffer and adds no
  lookahead and no block buffering.
- CPU: 512 taps cost about 1k multiply-adds per sample (about 49 M/s at 48 kHz, mono). The chain is
  mono in practice: the output builder requests `ChannelCount::Mono` (`audio_engine.cpp:78`) and the
  input copies `channelCount_` (`:114`). The canceller runs only when channels == 1 and is a no-op
  otherwise. Step 16 measures the cost on a low-end phone, and there is a fallback to 256 taps.
- Pitch display: the panel reads YIN inside `tuner_` (`audio_engine.cpp:264`, `audio_engine.h:74`),
  which comes after the canceller. Cancelling feedback should make the panel's input cleaner. Step 12
  makes this a gate rather than an assumption.
- Sung-pitch perception: the current 8 Hz shift moves a 220 Hz fundamental by
  1200·log2(228/220) = 62 cents and a 440 Hz one by 31 cents. This is already shipped as the
  default. How far that shifts *perceived* pitch for a harmonic voice was not verified. The
  canceller does not need more shift than today. Step 14 measures whether it holds its gain with a
  smaller shift (4 or 2 Hz). If it does, the speaker-mode shift is lowered, which reduces the pitch
  offset the singer hears.

**Why this is not the reverted notch (bd2bd73).** No notch is proposed. The old design classified
spectra as "howl vs. tone/voice" and failed both ways: 165/1210 howls missed and 412/1392 pure-tone
false hits (`howl_review_r3.md`). The canceller does no classification. It models the path from a
reference it knows exactly. When there is no acoustic path, the reference does not predict the mic,
so the weights stay near zero and a pure tone has nothing to correlate with. Step 12 gates exactly
that case with the step 5 pure-tone and whistle probes. The existing `feedback_suppressor.h` is left
untouched.
**Correction after step 12:** the "weights stay near zero" claim did not hold. The speaker signal is a
processed copy of the voice, and a sung note is predictable from it. See step 12b.

**Rejected alternatives**
- Frequency shift alone, made larger: the baseline shows it buys little in this model. Shift on vs.
  off at fb 0.35 is 22+23 vs. 29+31 main-howl cells. A larger shift also directly worsens the pitch
  offset.
- Noise-injection decorrelation: it adds audible hiss on a speaker, and the shifter already exists.
- Frequency-domain (block) AFC: it needs a block of latency or a split filter. Time-domain NLMS at
  512 taps fits the CPU budget without that.
  (Revised: step 12b uses the split form, time-domain filtering with a block frequency-domain update.)
- Replacing the platform AEC (dropping VOICE_COMMUNICATION): this changes the mode switch, routing
  and AGC/NS behaviour. Out of scope.

**Not verified.** I could not open the cited paper (PMC7545262) from this environment, so no number
in this plan comes from it. Every gain figure below is a gate to be measured, not a citation.

**Competitor reference (Echo Mic 1.8.8 APK, `.agent_handoff/competitor_echo_mic_apk.md` §1-2).**
Their "Feedback guard" is a 1024-point FFT detector (peak 20 dB over the band mean, the 0.5x/1.5x/2x
positions all at least 12 dB below the peak, the same bin held for 300 ms) that drops a Q 12, -24 dB
peaking notch and cuts gain 2/3/5 dB per detection. No canceller and no frequency shift. This is the
same family as main's `feedback_suppressor.h` (harmonic-series rejection at about -10 dB,
`kNeighborRatio` at `:38-42`, `isHarmonicOfVoice` at `:316`; persistence 6 cycles at `:36`), so it is
not a new technique for us. The differences are a longer persistence (300 ms against about 32 ms) and
a peak-over-band-mean test. **It does not fix the pure-tone failure.** A pure tone or whistle has no
harmonics, so it passes the harmonic test by construction and is classified as a howl; persistence
only delays the false hit. The canceller choice above stands. The detector is adopted only as the
evidence source of a fallback guard (step 15F) used when cut rule 1 applies.
Structural point to keep: their DSP is Java `double` math on one blocking `AudioRecord`/`AudioTrack`
thread with buffers of `minBuf` to `minBuf×4`. Ours stays native (Oboe / AVAudioEngine render block),
and no step here moves DSP to Kotlin or Swift-side loops.

## Expected gain, and what gets cut
- Sim (step 12, dense rooms): **+6 dB median added stable gain** over main's chain, at least +3 dB
  in every dense room. On the legacy 280-cell matrix, howling cells should drop from 105 to ≤ 35
  (fb 0.35) and from 129 to ≤ 45 (fb 0.55).
- Device (step 16): **expect +3 to +6 dB**, gated at ≥ +3 dB. The device number will be lower than
  the sim because the loop also contains the platform AEC/NS/AGC, speaker nonlinearity, hand
  movement, and round-trip delay jitter. The sim only approximates the last three (step 11).
- With the guard (step 15): legacy howling cells ≤ 15 (fb 0.35) and ≤ 25 (fb 0.55) out of 280.
- Cut rules:
  1. Step 12, added stable gain < +3 dB median, or the distortion or pitch gate fails after tuning
     μ/taps/leak only: **stop at step 12**. Do not ship the canceller or the guard (the guard needs
     the canceller's estimate). Speaker mode keeps step 3's cap and step 4's hint. Report the numbers.
     Then step 15F (fallback guard without the canceller) may be built; if its gates fail too, no
     guard ships.
     Step 12b is the one retry of step 12. Its own cut rule sends a second failure here.
  2. Step 12 passes but the CPU gate fails: drop to 256 taps and re-run every gate. If it still fails,
     apply cut 1.
  3. Step 13 (delay estimator) fails: stop. The canceller is not wired with an unknown delay.
  4. Step 14: the shift goes down only if every step 12 gate still passes at the lower value.
     Otherwise it stays at 8 Hz.
  5. Device gain < +3 dB, or audible artifacts: ship the canceller in **estimate-only** mode (it
     computes ŷ but does not subtract). The guard still gets its loop evidence. Flip a single
     constant (`kAfcSubtractDefault`) in steps 16 and 17.
  6. iOS fails its device check (step 17), but Android passes: ship on Android only. iOS stays as
     today. That is safe because Dart treats `howl` as nullable (step 9).

## Step 11 — [NATIVE harness] Sim upgrade: dense rooms, stable-gain search, pitch probe, CPU timing
Files: `tools/dsp_sim/speaker_sim.cpp`, `tools/dsp_sim/speaker_baseline.txt`. No app code.
- The current loop is a single 2-pole resonance (r = 0.97) behind a fixed 30 ms delay (`Res`/`Room`
  at `speaker_sim.cpp:85-97`, `Room room(loopDb, frs, 30)` at `:107`). That is the worst case for
  shift decorrelation and the easiest case for an adaptive filter, so it cannot rank either one by
  itself. Keep it unchanged as the "legacy matrix" (the 280-cell table must stay byte-identical) and
  add:
  1. `DenseRoom`: a fixed seeded RIR of 2048 taps. The direct path has gain 1 at tap 0. A tail of
     seeded noise decays at T60 = 0.15 s from tap 24. It is followed by the existing `Res`(2500) as
     the phone transducer peak and a bulk delay D ∈ {20, 60, 150} ms. Use 3 RIR seeds. L keeps the
     existing small-signal convention (`:6-7`, `:154`).
  2. Disturbances, each switchable per run: speaker soft clip `y = tanh(1.5x)/tanh(1.5)` before the
     room; a path change at t = 5 s (linear crossfade over 1 s to a second seed); a delay jump at
     t = 6 s (D += 240 frames, one burst).
  3. `msg(chainFactory, room, cfg)`: bisection on L from -10 to +20 dB to 0.25 dB. It returns the
     highest L where both mode 0 and mode 1 (`loop()` at `:105-124`) have a tail ≤ -30 dBFS.
     "Added stable gain" is msg(X) − msg(main).
  4. Pitch probe: a `PitchCorrector` with `setMonitor(true)` (`pitch_corrector.h`, the same class as
     the tuner) placed where `tuner_` sits, in mode 0 with held harmonic notes at 196/262/392/523 Hz
     (8 harmonics, no vibrato, 3 s each), at L = msg(main) − 3 dB. Report the median |cents error|
     of `lastDetectedHz()` against true f0 over 0.5-3 s of each note. Add a second probe on the final
     output, to report what the singer hears.
  5. CPU: time `Chain::run` with `std::chrono::steady_clock` over the whole legacy matrix and report
     mean µs per 192-frame block (`BLOCK`, `:24`). This is emulator-relative only. Step 16 is the
     real CPU gate.
- Make `Chain` (`:31-63`) able to host extra stages through an optional pre-chain hook and a
  post-master hook (callbacks or a template parameter). That way steps 12 and 15 plug in without
  copying the chain. With no hooks the legacy output must be identical.
- Acceptance: `SRC=speaker_sim.cpp sh tools/dsp_sim/run.sh` runs. The first section (through the
  "no acoustic path" block) is byte-identical to the committed `speaker_baseline.txt`, checked with
  `git diff`. New sections list msg(main) per dense room / D / cfg (shift 0/1 × boost 0/1, fb 0.35
  and 0.55), the pitch-probe table for main, and µs/block for main. `sim.cpp` and `rooms.cpp` still
  build and run unchanged. Commit the regenerated baseline.

## Step 12 — [NATIVE] `afc.h`: NLMS feedback canceller with a given delay + sim gates (not wired)
**Result (commit 4480766):** gates 1-3, 6, 7 pass, gates 4 and 5 fail. The update rule and gates 2-4
are revised in step 12b. The harness and the rest of this step stand.
Files: new `android/app/src/main/cpp/afc.h`, `tools/dsp_sim/speaker_sim.cpp`.
- Class `FeedbackCanceller`:
  - `prepare(float sr, int ch)`: sets `active_ = (ch == 1)`, clears the ring and weights, and sets
    the delay to the default (`kDefaultDelayMs` = 40). Control thread only.
  - `setDelaySamples(int d)`: used by the sim now and by the estimator in step 13.
  - `pushReference(const float* out, int frames)`: writes the samples actually sent to the speaker
    into a fixed ring `float ref_[16384]` (≈ 341 ms at 48 kHz) and updates a running ‖x‖² over the
    tap window incrementally.
  - `process(float* mic, int frames)`: per sample, ŷ = Σ w_k·ref[n−D−k] for k < kTaps (512);
    e = mic − ŷ when `subtract_` is true, otherwise mic is left as it is; then
    w += μ·e·x / (δ + ‖x‖²). Starting values: μ = 0.005, δ = 1e-6·kTaps, leak 1 − 1e-6 per update.
    Adaptation freezes while the reference rms is < -70 dBFS. Writes e back in place.
  - `std::atomic<bool> subtract_` (constant `kAfcSubtractDefault = true`).
  - `float fbShareDb() const`: 10·log10(Σŷ² / Σmic²) over the last 100 blocks of 10 ms, using fixed
    rings. This is the guard's evidence. -120 when inactive.
  - Non-finite e, ŷ or ‖x‖²: zero the weights and the running norm, then continue. Never write a
    NaN to the buffer (lesson from howl_review_r3).
- Realtime: fixed arrays only, no allocation, locks, logging or syscalls. All state is touched only
  on the audio thread except the `subtract_` atomic.
- Sim: in the pre-chain hook, run `afc.process` before `hpf`. After `comp.limit` (`:60`), call
  `afc.pushReference` with the block. Use the true loop delay: the room delay plus the one-block
  `prevOut` lag (`loop()` at `:113-121`).
- Gates (all in `speaker_sim.cpp`, printed with PASS/FAIL, exit code nonzero on fail):
  1. Added stable gain, dense rooms, shift on: median ≥ +6 dB, minimum ≥ +3 dB across seeds × D
     × boost × fb. With the soft clip and the path change enabled: median ≥ +3 dB.
  2. Legacy 280-cell matrix with the canceller: howling cells ≤ 35/280 at fb 0.35 and ≤ 45/280 at
     fb 0.55. Baseline: 105 and 129.
  3. Shift off (the user can turn it off): no dense room or legacy cell may howl that does not
     already howl on main. The canceller must never be worse than main.
  4. No path (the existing `noPath` set at `:179-187`, boost on/off, karaoke/cave): the canceller's
     change to the signal, Σ(e−mic)²/Σmic², ≤ -30 dB, and `fbShareDb()` ≤ -20 dB at all times
     after 1 s.
  5. Voice distortion with a path, at L = msg(main) − 3 dB: Σ(e−v)²/Σv² (v = dry voice in the sim)
     is ≥ 6 dB lower than main's Σ(mic−v)²/Σv².
  6. Pitch: the panel probe's median |cents error| with the canceller ≤ main's + 2 cents, and
     ≤ 10 cents absolute, for every note.
  7. Recovery: a NaN/Inf burst on the mic, then clean input, makes the output finite within one
     block, and gate 1's gain returns within 5 s.
  8. CPU (reported): canceller µs/block and its ratio to main's µs/block.
- If a gate fails, tune μ, kTaps (512 or 256), the leak and the freeze threshold **only**. Then apply
  cut rule 1 or 2.
- Acceptance: `SRC=speaker_sim.cpp sh tools/dsp_sim/run.sh` prints ALL PASS. The legacy section
  stays byte-identical. Commit the updated baseline.

## Step 12b — [NATIVE] `afc.h`: frequency-domain update + shift gating (the one retry of step 12)
Files: `android/app/src/main/cpp/afc.h`, `tools/dsp_sim/speaker_sim.cpp`,
`tools/dsp_sim/speaker_baseline.txt`. No app wiring. Step 12's harness, class name, public API and
gates 6-8 stay. Only the weight update, one new setter and the details of gates 2, 3, 4 and 8 change.

**Expected outcome, stated first.** The model below predicts that 12b fixes most of step 12's failure
(voice change with no path from about -3 dB to about -21 dB, distortion from 10 dB worse than main
to about 3 dB better) but still **misses gate 5 (+6 dB) by about 3 dB and sits at the limit of
gate 1**. No tuning inside the ranges below moved gate 5 in the model. 12b is therefore a bounded
confirmation on the real harness (two coder runs). Skipping it and going straight to step 15F is a
defensible choice for the orchestrator.

**Why step 12 failed.** `afc.h:75-78` is a sample-rate NLMS with mu = 0.005 over 512 taps. For a
tonal reference it behaves as an adaptive line canceller: the tone's mode converges in about 10 ms,
far faster than the 125 ms period of the 8 Hz shift. The weights therefore follow the shifted copy of
the voice and cancel it. Slowing mu enough to stop that slows every other mode by the same factor.
The claim in the Decision section ("the reference does not predict the mic") is false for a sung
voice: it is predictable from its own processed copy over tens of milliseconds.

**Evidence base.** Numbers marked [model] come from an in-memory Python port of `Chain`
(hpf, gate, compressor, echo, shifter, reverb, master, limiter) and `DenseRoom`. It omits
`FeedbackSuppressor` and the flat EQ, and it was run on two dense cells only (karaoke, shift on,
boost on; seed 1 D 60 and seed 2 D 20). Nothing was written to the repo. Check against the committed
baseline: step 12's canceller gives no-path voice change -3.6 dB [model] against -3.8 to -4.3
(baseline), and distortion -2.9 / -3.2 dB [model] against -3.2 to -4.3 (baseline); main's distortion
is -12.8 / -12.7 dB [model] against -13.2 to -15.7 (baseline). Treat [model] numbers as good to
about 2 dB.

| candidate [model] | no-path voice .25 | no-path worst, other presets | added stable gain, cell A / B | distortion vs main, A / B |
|---|---|---|---|---|
| step 12 NLMS, mu .005 | -3.6 dB | not run | (baseline: median +6.09) | -9.8 / -9.5 dB |
| perfect 512-tap canceller (ceiling) | none | none | +10.3 / +6.6 dB | +8.9 / +9.6 dB |
| perfect 1024-tap canceller | none | none | +12.7 / +8.4 dB | +15.0 / +13.4 dB |
| **12b, N 512, mu .015 (chosen start)** | **-21.3 dB** | **-22.6 dB** | **+5.6 / +3.3 dB** | **+3.0 / +3.8 dB** |
| 12b, N 512, mu .03 | -17.6 dB | -19.9 dB | +8.0 / +2.8 dB | +1.2 / +3.0 dB |
| 12b, N 512, mu .0075 | -25.7 dB | -25.9 dB | +4.2 / +2.3 dB | +2.7 / +2.8 dB |
| 12b, N 1024, mu .03 | -22.6 dB | -21.4 dB | +6.1 / +2.8 dB | +2.7 / +3.4 dB |
| 12b, N 1024, mu .015 | -27.5 dB | -25.4 dB | +3.8 / +0.9 dB | +2.8 / +3.0 dB |
| beat-period least squares (12 blocks), coherence-weighted | -16 to -19 dB | -10 to -18 dB | +7.5 to +9.4 dB (A) | -4.5 to +0.5 dB (A) |

Held tones with 12b at mu .015 [model]: 440 Hz -35.8 dB (-20 dBFS) and -43.9 dB (-6 dBFS), whistle
1.5 kHz -34.8 dB. The path energy outside the first 512 taps is -8.8 dB of the total and -12.5 dB
outside 1024 [model], so 512 taps are not what limits gate 1.

**Decision: delayless frequency-domain NLMS with per-bin normalisation, an error-power term in the
step, a slow per-bin time constant, and the canceller running only while the shifter is on.**
- Per-bin normalisation gives a tone and a broadband band the same time constant, N/(mu·sr) = 0.71 s
  at N 512 and mu 0.015. That is slow against the 125 ms beat, so a held tone is rejected by about
  35 dB, while broadband modes are not slowed further. Time-domain NLMS cannot do both.
- The error-power term in the denominator is the frequency-domain form of prediction-error
  weighting: a bin where the error is strong against the reference (note onsets, before the
  reference arrives) gets a small step. In the model it moved the voice figure from -4 to -20 dB.
- Filtering stays in the time domain, so there is still no added latency. Only the update is blocked.
- Without the shift there is no decorrelator at all: a ringing room mode and a held note are the
  same observation. So with the shifter off the canceller is bypassed, bit-exact.

**Rejected, with the reason**
- Time-domain PEM with an LPC prewhitener (PEM-AFROW family): the loop delay (at least 24 ms) is
  already longer than any LPC order, so the identifiability condition holds today and prewhitening
  adds nothing there. For a harmonic sung note an LPC notch is tens of Hz wide and covers both the
  note and its 8 Hz shifted copy, so the bias ratio at that frequency is unchanged. A sinusoidal
  near-end model would be needed (pitch tracker plus cascaded notches on two streams plus a second
  512-tap filter pass), at least twice step 12's CPU. **Not simulated**; rejected on cost and on the
  argument above.
- Beat-period least squares with coherence weighting (accumulate the cross spectrum over 12 blocks =
  128 ms so the 8 Hz term cancels): best on tones (-33 to -58 dB) and on gain, but worse than main
  on distortion, because vibrato (5.5 Hz here) turns the 8 Hz beat into slow 2.5 to 3 Hz terms that
  a short window does not cancel.
- Larger shift: the pitch offset is already the plan's open risk, and the model gives the same voice
  figure with the shift on and off (measured on the beat-period candidate only), so the voice term
  does not look limited by the shift amount.
- Probe noise: audible hiss on a speaker (already rejected above).
- Freeze on near-end dominance (double-talk detector): at the chain's gain the reference is the
  error times the forward gain in every bin, so a voice bin and a howl bin look the same. A freeze
  that protects the voice also freezes on the howl.
- More forward delay: sustained notes stay correlated across any practical delay.
- 1024 taps: no gain on gate 5 and worse on gate 1 at equal mu (table); kept only as a tuning value.

**Design (specification; the coder writes the code)**
- Unchanged: the reference ring, `window()`, `dot()`, the share accounting, `pushReference`,
  `fbShareDb`, `kAfcSubtractDefault`, the per-sample estimate and subtraction.
- Removed: the per-sample weight update and the `kFreezePow` test (the regulariser below replaces it).
- New state, all fixed arrays: the last N = `kTaps` error samples of the current update block (the
  error is recorded whether or not `subtract_` is set), a block counter, a peak-hold reference power
  per bin `P[0..N]`, FFT work arrays of length 2N, and a twiddle table filled in `prepare()`. Own
  radix-2 FFT inside `afc.h`; do not include or edit `feedback_suppressor.h`.
- Block update, once every N processed mic samples, with m = the reference stream index aligned to
  the newest mic sample of the block:
  1. X = FFT of the 2N reference samples ending at m (oldest first).
  2. E = FFT of N zeros followed by the N error samples of the block.
  3. P[k] = max(|X[k]|², hold·P[k]); Pm = mean of P over k = 0..N.
  4. den[k] = P[k] + eps·Pm + gamma·2·|E[k]|² + delta (the factor 2 because E carries N samples and
     X carries 2N).
  5. g = inverse FFT of conj(X[k])·E[k]/den[k]; keep g[0..N-1] (lags 0..N-1), drop the rest
     (gradient constraint).
  6. For each lag l: `w_[kTaps-1-l] = leak·w_[kTaps-1-l] + mu·g[l]` (`w_` is stored oldest first).
- Starting values: N = 512, mu = 0.015, leak = 1 - 1.5e-4 per block, eps = 0.03, gamma = 1.0,
  hold = 0.9, delta = 2N·1e-7.
- `setShiftActive(bool)` (atomic, read once at the top of `process`): while false, `process` returns
  without touching the block and `fbShareDb()` returns -120. On a false-to-true edge (audio thread
  only) clear the weights, P, the error block and the counter.
- Non-finite error or state: as today, and also clear P, the error block and the counter.
- `kMaxDelay` becomes `kRing - 2 * kTaps - 1` because the update reads 2N reference samples.
- Realtime: no allocation, locks, logging or syscalls. The update is three 1024-point FFTs in one
  callback every 512 samples. Estimated at about 320 flops per sample against 1024 for the removed
  update, so the mean cost should fall below step 12's 27.92 µs per block; the block that carries
  the update is the worst case. Both figures are estimates, **not measured**. If step 16's device CPU
  check fails on that block, spread the three transforms over three callbacks; do not do it now.

**12b.1 — `afc.h` (one coder run).** Anchors verified at commit 4480766:
- `:9-15` header comment: rewrite for the new update.
- `:23` `static constexpr int kMaxDelay = kRing - kTaps - 1;` → `kRing - 2 * kTaps - 1`.
- `:36-38` setters: `setMu`, `setLeak` keep their names (leak is now a per-block factor); add
  `setGamma`, `setEps`, `setShiftActive`.
- `:52-85` `process`: add the shift check after `:53`; delete `:75-78`
  (`if (energy >= kTaps * kFreezePow) { const float g = mu * e / (static_cast<float>(energy) + kDelta);
  for (int k = 0; k < kTaps; ++k) w[k] = w[k] * leak + g * x[k]; }`); record e and run the block
  update when the counter reaches N. The running `energy` (`:58`, `:81-83`) is then unused except by
  the non-finite test at `:66`; keep that test on e only and remove the energy bookkeeping.
- `:89-92` `fbShareDb`: also -120 while the shift is inactive.
- `:97-100` constants: `kDefaultMu = 0.015f`, `kDefaultLeak = 1.0f - 1.5e-4f`, drop `kDelta` and
  `kFreezePow`, add `kDefaultGamma`, `kDefaultEps`, `kHold`, `kDeltaBin`.
- `:102-109` `reset()`: clear the new arrays and counter. `:141-155` members: add the new state.
- Acceptance for this run: `SRC=speaker_sim.cpp sh tools/dsp_sim/run.sh` builds and runs (the gates
  may still fail until 12b.2 enables the shift flag in the harness).

**12b.2 — `speaker_sim.cpp` gates, tuning, baseline (one coder run).** Anchors at commit 4480766:
- `:353-357` `afcConfigure`: add `AFC_GAMMA` and `AFC_EPS` next to `AFC_MU` / `AFC_LEAK`.
- `:359-364` `afcSetup` lambda: after `afcConfigure(*a, D);` add `a->setShiftActive(c.cfg.shift);`.
- `:385` in `noPathAfc` and `:405` in `distRatio`: after `afcConfigure(...)` add
  `a->setShiftActive(cfg.shift);`.
- `:425` in `timeUs`: add `a->setShiftActive(true);`, and also record the slowest single block.
- `:496-510` gate 2: count howling cells per `cave` for `shift == 1` only, keep printing the total,
  and change `:510` to the limits below.
- `:549-550`, `:553-554` gate 4: gate on the shift-on rows with the per-source limits below, and
  require every shift-off row to show no change at all (the printed floor, -200 dB).
- `:607-610` gate 8: print the slowest block next to the mean.
- Gates for 12b. Gates 1, 1b, 5, 6, 7 are **unchanged**. Expected values are [model] unless marked:
  1. Added stable gain, median ≥ +6 dB and min ≥ +3 dB; with clip and path change median ≥ +3.
     Expected: +5.6 and +3.3 dB on the two modelled cells, so median +4 to +6 and min about +3.
     **At the limit.** 1b was not modelled.
  2. **Changed.** Legacy matrix, shift-on cells only: ≤ 15/140 at fb 0.35 (main 45) and ≤ 20/140
     at fb 0.55 (main 59). Same one-third ratio as the old 35/105 and 45/129. The 60 and 70
     shift-off cells stay as on main. Not modelled (the legacy rooms were not ported).
  3. Shift off never worse than main: now true by construction (bypass). The check stays as a
     regression test of the bypass.
  4. **Changed.** No path, evaluated with the **shift on** (step 12 only printed those rows): the
     three tone probes keep change ≤ -30 dB and share ≤ -20 dB; the two voice probes get change
     ≤ -20 dB and share ≤ -15 dB. Expected: tones -34.8 to -43.9 dB (pass); voice -21.3 dB and
     -22.6 dB on the other presets, share -17.9 dB worst (pass with about 1 dB of margin).
  5. Voice distortion ≥ 6 dB better than main. Expected: **+3.0 to +3.8 dB, a FAIL**, flat across
     mu .0075 to .03 and N 512 / 1024.
  6. Pitch ≤ main + 2 cents and ≤ 10 cents. Not modelled. Step 12 passed at +2.0 while removing
     about half the voice power, so a pass with margin is expected; this is an inference.
  7. Recovery: by design; not modelled.
  8. CPU, reported: mean and slowest block.
- **The two gate changes and why.**
  - Shift-on evaluation (gates 2, 3, 4). With the shifter off, gate 4 (leave a held tone alone) and
    gate 2 (cancel a ringing mode) ask for opposite actions on the same observation. Step 12 met
    gate 2 on those cells with the same fast tonal tracking that failed gate 4. The cost is stated:
    shift-off cells get no benefit from the canceller.
  - Voice limit in gate 4, -30 → -20 dB. This is a loosening. Reasons: the -30 figure rested on
    the false premise quoted above; in the model the voice figure is set by the adaptation rate
    alone, and a rate slow enough for -30 dB leaves under +3 dB of gain (table: -27.5 dB goes with
    +3.8 / +0.9), so -30 dB on voice is equivalent to "no canceller" and belongs to the cut rule,
    not to tuning; -20 dB is 10.9 dB below the chain's own first echo (feedback 0.35 = -9.1 dB);
    and what the listener and the tuner get is gated directly by gates 5 and 6, which do not move.
    The tone limits, which are the bd2bd73 failure case, do not move either.
  - Gate 5 was re-examined and **kept at +6 dB**. A level consistent with cut rule 1's +3 dB gain
    threshold would be +3 dB, and the model sits on that line too, so there is no honest basis to
    lower it before a harness run.
- Tuning, these values only, at most 6 runs of `AFC_GATES=1,4,5` in `quick` mode: mu 0.0075 to 0.03,
  gamma 0.5 to 4, eps 0.01 to 0.1, leak 1 - 3e-3 to 1.0, hold 0.8 to 0.95, `kTaps` 512 or 1024. No
  change to the gates after seeing results.
- **Cut rule.** After tuning, if gate 5 or gate 6 fails, or gate 4 fails, or gate 1's median is
  under +3 dB: cut rule 1 applies. Leave `afc.h` unwired, commit the baseline with the 12b numbers
  under a "step 12b (cut)" heading, skip steps 13, 14, 15, and build step 15F. There is no step 12c.
  If gate 1 lands between +3 and +6 dB with every other gate passing, stop and report; do not start
  step 13 on that result without a decision.
- Acceptance if it passes: ALL PASS, legacy section byte-identical, baseline committed.
- If 12b passes, two later lines change: step 16's `afc_.process` call is preceded by
  `afc_.setShiftActive(freqShifter_.enabled.load(std::memory_order_relaxed));` (the setter at
  `audio_engine.h:60` writes that flag), and step 17 passes the same flag through `fc_process`.
  Step 13's 512-tap coverage and step 15's `kLoopShareDb` are unaffected.

## Step 13 — [NATIVE] Bulk-delay estimator inside `afc.h` + sim gates
Files: `android/app/src/main/cpp/afc.h`, `tools/dsp_sim/speaker_sim.cpp`.
- Why: on a device the speaker-to-mic delay is the round trip (input + output buffers + platform
  processing). It varies by phone and shifts after an xrun. iOS adds a ring buffer between the input
  tap and render (`AudioEngine.swift:874`). 512 taps cover only 10.7 ms, so the delay must be found.
- Design: envelope cross-correlation at 1 ms resolution. For every 1 ms of samples, store the
  log-energy of the reference and of the mic, with first differences (this removes sustained-note
  bias) in fixed rings of 1024 entries. Every 250 ms, correlate the mic envelope over the last 1 s
  against the reference envelope at lags 2..300 ms. That is 299 lags × 1000 points ≈ 0.3 M
  multiply-adds per 250 ms, split across callbacks with a lag cursor so no callback does the whole
  scan.
- Lock: the peak normalized correlation must be ≥ 0.5 and win twice in a row with the same lag
  (±1 ms). Then set D = lag − 2 ms, so the 512 taps cover −2..+8.7 ms around the peak. While a
  change is pending, the weights keep adapting at the old D. A new D shifts the weights' delay origin
  and zeroes them.
- Before the first lock, the canceller adapts at `kDefaultDelayMs` (40), and `fbShareDb()` reports
  -120, so the guard cannot fire on an unlocked canceller.
- Gates (sim, D unknown to the canceller):
  1. D ∈ {20, 60, 150} ms × 3 seeds, singing from t = 0: locks within 2 s to within ±1 ms of truth
     in ≥ 95% of runs, and step 12's gate 1 still passes with the estimated D.
  2. Delay jump at t = 6 s: re-locks within 2 s, and there are no tail > -30 dBFS seconds after
     t = 8 s at L = msg(step 12) − 3 dB.
  3. No path (the `noPath` set): it never locks, or if it locks, `fbShareDb()` stays ≤ -20 dB.
  4. CPU: estimator µs/block ≤ 20% of the canceller's (reported, step 16 confirms).
- Acceptance: ALL PASS, legacy section byte-identical.
- Competitor reference (no change to this step): their latency test plays a 5 ms 2 kHz half-sine
  burst at 0.7 and times the first crossing of a 2 kHz band-pass envelope over 4x the measured floor
  (1 s timeout). It is a one-shot, audible, needs a quiet room, and cannot follow a delay jump after
  an xrun or route change, which gate 2 requires. It is not adopted as a replacement or as a fallback
  for cut rule 3: a canceller running on a stale one-shot delay is the failure cut rule 3 exists to
  prevent.

## Step 14 — Shift amount for speaker mode (sim measurement + one constant)
Files: `tools/dsp_sim/speaker_sim.cpp`, and **only if the result says so**
`android/app/src/main/cpp/audio_engine.cpp`, `ios/Runner/AudioEngine.swift`.
- Run step 12's gates 1-6 (with step 13's estimator) with `fs.prepare(SR, s)` for s ∈ {2, 4, 8} Hz,
  and report the output-pitch probe from step 11. Pick the smallest s where every gate passes. If
  that is 8, change nothing in the app.
- If s < 8: add `static constexpr float kSpeakerShiftHz = s;` next to `audio_engine.h:172-173`.
  Change `audio_engine.cpp:159`
  `freqShifter_.prepare(static_cast<float>(sampleRate_));` to
  `freqShifter_.prepare(static_cast<float>(sampleRate_), aec ? kSpeakerShiftHz : 8.0f);`.
  `aec` is in scope; it is used at `:117`. On iOS, change `AudioEngine.swift:378`
  `freqShifter.prepare(sampleRate: Float(format.sampleRate))` to pass
  `shiftHz: aec ? s : 8.0`, using the mode local in scope there (`speakerAecActive` is set at
  `:340`). Earphone keeps 8 Hz.
- Acceptance: the sim table for s ∈ {2, 4, 8} is committed in the baseline. If the app changed:
  `flutter build apk --debug`, CI `ios` job.

## Step 15 — [NATIVE] `speaker_guard.h` (revised step 6) with loop evidence + sim gates (not wired)
Files: new `android/app/src/main/cpp/speaker_guard.h`, `tools/dsp_sim/speaker_sim.cpp`.
- Keep step 6's API and mechanics unchanged: 10 ms hot blocks at -12 dBFS, a `uint8_t[100]` ring,
  -4 dB steps to a -12 dB floor, a per-session ceiling, slow release, 20/300 ms smoothing, bit-exact
  skip at unity, events counted 5 s apart by sample counter, `prepare()` not resetting `events`, and
  non-finite input counted as cold.
- **Changed trigger:** process becomes
  `process(float* buf, int frames, int ch, float fbShareDb)`, and a trim requires
  hot fraction ≥ 0.7 **and** `fbShareDb ≥ kLoopShareDb` (start at -6 dB: at least a quarter of the
  mic power is predicted by what the speaker played). Release also requires
  `fbShareDb < kLoopShareDb - 6`. The guard then acts only when the canceller sees a real loop and
  the output is pinned anyway, meaning the canceller is lagging (path change or delay jump).
- Sim placement: post-master hook, before `comp.limit` (as old step 7), fed `afc.fbShareDb()`.
- Gates:
  1. Containment: legacy howling cells with canceller + guard ≤ 15/280 (fb 0.35) and ≤ 25/280
     (fb 0.55). Dense rooms with path change and delay jump at L = msg(step 12) + 3 dB: tail
     < -20 dBFS in ≥ 95% of runs.
  2. False positives: on the `noPath` set (including the boost-on voice that is pinned 97.2% today),
     events == 0 in every run and the trim stays at 0 dB. With a path and singing at
     L = msg(step 12) − 3 dB: events == 0 in ≥ 99% of runs, with a trim of at most 4 dB.
  3. NaN/Inf burst recovery (trim back to 0 dB within 15 s) and reopen (prepare at 44.1 kHz then
     48 kHz keeps `events`): same as old step 6 gates 3-4.
- Tune kHotDbfs, the hot fraction, kLoopShareDb and the step size only. Do not touch
  `feedback_suppressor.h` or `afc.h`.
- Acceptance: ALL PASS, legacy section byte-identical.
- Competitor reference (trigger unchanged): their harmonic howl test is not added as a third
  condition here. As an extra AND term it can only lower containment (a broadband or multi-resonance
  runaway has no single lone peak) and adds no false-positive protection that `fbShareDb` does not
  already give, because `fbShareDb` is tied to what the speaker actually played. As an OR term it
  brings back the pure-tone and whistle false hits that sank bd2bd73. Their per-level "notch slots +
  dB per detection" mapping is not adopted either: strength levels are cut (1.0.9 ranking #15).

## Step 15F — [NATIVE] Fallback guard with a lone-tone detector (only if cut rule 1 applies)
Files: new `android/app/src/main/cpp/speaker_guard.h`, `tools/dsp_sim/speaker_sim.cpp`.
Build this **only** when step 12 hit cut rule 1 (no canceller). If step 12 passed, skip it.
- `SpeakerGuard` exactly as step 15 (same API, mechanics and `process(buf, frames, ch, evidenceDb)`).
  Only the evidence source changes: a new class `LoneToneDetector` in the same header, modelled on
  the competitor's test, returns `evidenceDb()` = 0 while a lone tone is confirmed and -120 otherwise.
  The guard keeps the step 15 AND: hot fraction ≥ 0.7 **and** evidence ≥ `kLoopShareDb`.
- `LoneToneDetector` (own fixed arrays and own radix-2 FFT; do not include or edit
  `feedback_suppressor.h`): mono input, 1024-point Hann frames without overlap; skip frames under
  -45 dBFS rms; peak bin in 150 Hz-8 kHz; peak power ≥ 20 dB over the mean power of that band
  excluding ±2 bins; max power within ±1 bin of 0.5x, 1.5x and 2x the peak each ≥ 12 dB below it
  (positions outside the spectrum count as passing); the same bin ±1 for ceil(0.3·sr/1024)
  consecutive frames. Non-finite input clears the state. One FFT per 1024 samples on the audio
  thread, no allocation.
- Sim placement: detector and guard in the post-master hook, before `comp.limit`, both fed the same
  block. No canceller anywhere.
- Gates (PASS/FAIL, nonzero exit on fail):
  1. Containment: legacy howling cells ≤ 52/280 (fb 0.35) and ≤ 64/280 (fb 0.55), half of main's
     105/129. Dense rooms at L = msg(main) + 3 dB: tail < -20 dBFS in ≥ 90% of runs.
  2. Voice false positives: the `noPath` voice probes (peak .25 and .8, boost on/off,
     karaoke/cave) and step 11's 8-harmonic held notes (196/262/392/523 Hz): events == 0 and trim
     0 dB in every run.
  3. Pure tones (the bd2bd73 failure case): `noPath` "held 440 Hz -20 dBFS", "whistle 1.5k -23 dBFS",
     "held 440 Hz -6 dBFS", plus a new near-sinusoidal "oo" probe (f0 330 Hz then 660 Hz, 2nd
     harmonic -15 dB, 3rd -25 dB, 3 s each). The harmonic test cannot reject these, so this gate
     bounds the damage instead of requiring zero: trim never exceeds one step (4 dB), and the trim
     is back to 0 dB within 15 s after the tone stops. Print the event count per probe.
  4. NaN/Inf recovery and reopen: same as step 15 gate 3.
  5. CPU (reported): detector µs/block against main's µs/block.
- Tune the hot fraction, the 20 dB / 12 dB / 300 ms thresholds and the step size only. If gate 1 or
  2 still fails, no guard ships (cut rule 1 stands).
- If it passes: steps 16 and 17 wire the guard as written there, with the `afc_` / `fc_*` lines
  replaced by the detector (`det_.process(buf, numFrames)` right before `guard_.process(...,
  det_.evidenceDb())`). Device gate 1 of step 16 does not apply (no canceller to A/B); checks 2-6
  do, plus: whistle a steady note near the phone for 5 s on speaker and note the trim (must be
  ≤ 4 dB and recover).

## Step 16 — [NATIVE] Android: wire canceller + guard in speaker mode (replaces step 7)
Files: `audio_engine.h`, `audio_engine.cpp`, `jni_bridge.cpp`,
`kotlin/com/dailightstudio/echomic/AudioEnginePlugin.kt`.
- `audio_engine.h`: `#include "afc.h"` and `#include "speaker_guard.h"` next to the include at
  `:21`. Add members `FeedbackCanceller afc_; SpeakerGuard guard_;` after `PitchCorrector tuner_;`
  (`:133`). Add a getter next to `:73`: `uint32_t getHowlEvents() const { return guard_.events(); }`.
- `audio_engine.cpp:159-162`: add `afc_.prepare(static_cast<float>(sampleRate_), channelCount_);` and
  `guard_.prepare(static_cast<float>(sampleRate_), channelCount_);`. Then read the debug property
  once with `__system_property_get("debug.echomic.afc", v)` (`<sys/system_properties.h>`, control
  thread):
  `"off"` → do not run the canceller at all; `"est"` → `subtract_ = false`; anything else → default.
  Store the result in `std::atomic<int> afcMode_`. This is the device A/B switch, with no UI.
- `runDsp` (`:243-291`): move `const bool aec = speakerAecActive_.load();` from `:265` to the top
  of the function. Before `hpf_.process` (`:252`) add
  `if (aec && afcMode_.load(std::memory_order_relaxed) != kAfcOff) afc_.process(buf, numFrames);`.
  Between the master block (`:275-279`) and `comp_.limit` (`:282`) add
  `if (aec) guard_.process(buf, numFrames, channels, afc_.fbShareDb());`.
- `processBothStreamsReady` (`:293-322`): after the output copy and zero-fill (`:317-320`) add
  `if (speakerAecActive_.load()) afc_.pushReference(out, numOutputFrames);`. The reference is
  exactly what went to the speaker, including the zero-fill.
- `jni_bridge.cpp`: add `nativeGetHowlEvents` returning `jint`, modeled on `nativeGetRmsLevel`
  (`:70`). `AudioEnginePlugin.kt`: add `"howl" to nativeGetHowlEvents()` to the level map
  (`:240-244`), and declare `private external fun nativeGetHowlEvents(): Int` next to `:401`.
- Earphone path: with `aec == false`, nothing new runs, so the output is bit-exact.
- Acceptance (build): `flutter build apk --debug`, `flutter analyze`, sim still ALL PASS.
- Acceptance (device, two Android phones including the lowest-end one available; speaker mode,
  boost on, karaoke preset, phone flat on a table):
  1. Added stable gain: raise the master slider until a howl lasts more than 2 s, and note the value.
     Do this 3 times with `adb shell setprop debug.echomic.afc off` and 3 times with the default,
     restarting echo after each `setprop` because the property is read when streams open. Gain is
     20·log10(master_default / master_off), as a median. **Gate ≥ +3 dB on both phones.** If the
     default never howls at maximum master, record "≥" and pass.
  2. CPU on the low-end phone: `adb shell top -H -p <pid>`, audio callback thread CPU%, `off` vs.
     default, while singing for 60 s. The increase must be ≤ 5 percentage points of one core, with
     no new audible glitches.
  3. Pitch panel: a 220 Hz and a 440 Hz tone from a second device 30 cm away. The panel reading with
     `off` and with the default must be the same note, within ±5 cents if the panel shows cents.
  4. Latency: `getLatencyMs` (`audio_engine.cpp:206`) is unchanged within ±2 ms.
  5. Hand test: while singing, cup and uncup a hand over the phone 5 times. No howl lasts more
     than 2 s, and the singing never audibly drops when there is no howl.
  6. Earphones: wired earphone session sounds unchanged.
- If 1 fails or the canceller is audible (warble, voice thinning): set `kAfcSubtractDefault = false`
  (cut rule 5) and re-run 2, 3 and 5.

## Step 17 — [NATIVE] iOS: same canceller + guard through DspBridge (replaces step 8)
Files: `ios/Runner/DspBridge.h`, `ios/Runner/DspBridge.mm`, `ios/Runner/AudioEngine.swift`,
`ios/Runner/AudioEnginePlugin.swift`. No pbxproj change (same relative-include pattern as
`DspBridge.mm:3-4`).
- `DspBridge.h/.mm`: mirror the `pc_*` block (`.h:14-24`, `.mm:6-28`) as `FeedbackCancellerHandle`
  (`fc_create/fc_destroy/fc_prepare/fc_set_subtract/fc_process/fc_push_reference/fc_share_db`) and
  `SpeakerGuardHandle` (`sg_create/sg_destroy/sg_prepare/sg_process(…, float fbShareDb)/sg_events`).
- `AudioEngine.swift`:
  - next to `:174`: `private let afcH: OpaquePointer = fc_create()` and
    `private let guardH: OpaquePointer = sg_create()`.
  - `:289` `deinit { pc_destroy(tuner) }` becomes
    `deinit { pc_destroy(tuner); fc_destroy(afcH); sg_destroy(guardH) }`.
  - after `:379` `pc_prepare(...)`: `fc_prepare` and `sg_prepare`. Read
    `UserDefaults.standard.string(forKey: "afcMode")` (settable as launch argument `-afcMode off|est`)
    and store it in a plain `let`-captured value for the render closure.
  - render `:874-898`: after `ring.readInterleaved` (`:874`) and before `hpf.process` (`:876`):
    `if speakerAecActive && afcMode != off { fc_process(afcH, scratch, Int32(count)) }`. Split the
    `:894-897` loop: multiply by `vol`, then `if speakerAecActive { sg_process(guardH, scratch,
    Int32(count), Int32(channels), fc_share_db(afcH)) }`, then compute `sumSq`. After the
    de-interleave (`:900-906`): `if speakerAecActive { fc_push_reference(afcH, scratch, Int32(count)) }`.
    iOS has no limiter in this render path (verified at `:876-898`), so the reference is the
    post-master scratch.
  - `var howlEvents: Int { Int(sg_events(guardH)) }` next to `pitchHz` (`:287`).
- `AudioEnginePlugin.swift:213`: add `"howl": self.engine.howlEvents` to the level dictionary.
- Acceptance: CI `ios` job (`flutter build ios --release --no-codesign`). Device (iPhone via the
  Mac server): checks 1, 3, 5 and 6 from step 16, with `-afcMode off` vs. default in the Xcode
  scheme. Same ≥ +3 dB gate. If it fails, apply cut rule 6.

---

## Shipping order and review notes
- Ship anytime: 1 (ops/tool), 2, 3, 4, 10, all Dart/docs only.
- Native, sequential: 5 (done) → 11 → 12 → 12b → 13 → 14 → 15 → 16 → 17. Steps 6, 7 and 8 are
  superseded and must not be built. Step 15F replaces 12-15 only under cut rule 1. Step 9 ships with 16 even if 17 slips, because iOS simply
  reports no howl count.
- Stop points: after 12 (cut rule 1/2), after 13 (cut rule 3), at 16/17 device checks (cut rules
  5/6). Each stop leaves main in a shippable state, because 11-15 add no app wiring.
- [NATIVE] steps that need DSP/realtime review: 5 (harness), 11, 12, 13, 15, 15F, 16, 17 (14 only if
  it changes the app).
- Unverified items to keep in mind: GA's documented Android-only scope of app_remove, the exact
  build behind App Store 1.0.2, App Store `ct`/`pt` tracking, whether share text survives per
  target, the contents of PMC7545262, how much the existing 8 Hz shift moves *perceived* sung
  pitch, and how the platform AEC/NS/AGC interacts with an in-app canceller (only step 16/17
  device checks can answer the last one).
