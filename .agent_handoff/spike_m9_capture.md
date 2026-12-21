# Spike M9: capture other apps' playback into our recording (Android AudioPlaybackCapture)

Date: 2026-12-21. Plan step: `plan_grow_109.md` "Step M9". This spike changes no app code and will not be merged.

## TL;DR

- **Technically it works.** Our probe captured non-silent PCM from YouTube, Melon, Genie, FLO and Bugs:
  - Device: emulator play35c, Android 15 (API 35), x86_64.
  - Path: `AudioPlaybackCaptureConfiguration` on a `MediaProjection`.
  - Every tested app plays through a capturable player: USAGE_MEDIA or USAGE_UNKNOWN, flags without `FLAG_NO_MEDIA_PROJECTION`.
  - None of the seven apps opts out in its manifest.
- **The product does not hold up.**
  - The system consent dialog appears every session.
  - Free YouTube stops playing as soon as it leaves the foreground, and our app has to be in the foreground to record. Melon, Genie, FLO and Bugs keep playing.
  - Free tiers of the Korean services only play 1-minute previews.
  - The YouTube ToS forbids reproducing its content.
  - Play needs a `mediaProjection` FGS declaration with a video, and our use case does not match any listed use case.
- **Recommendation: no-go for 1.0.9; park it.** Cost if the owner wants it anyway: about 5 to 7 coder runs plus device checks (breakdown at the end). The cheaper alternative is the existing MR import (M1-M8). It already covers "sing over a song the user has a file for".

## Method

- Borrowed `play35c` from the shared pool. I never logged into any account. The Play Store was already signed in with the device account; I only used it to install and update apps.
- Read each app's manifest:
  - `dumpsys package <pkg>`: targetSdk and the private flag `ALLOW_AUDIO_PLAYBACK_CAPTURE`.
  - `aapt2 dump xmltree` on the pulled `base.apk`: the explicit `android:allowAudioPlaybackCapture` attribute.
- Throwaway probe app `dev.spike.capprobe`:
  - Built with aapt2, javac, d8 and apksigner; targetSdk 35.
  - Flow: `createScreenCaptureIntent`, then a foreground service of type `mediaProjection`, then `getMediaProjection`.
  - Capture: `AudioRecord` at 48 kHz, stereo, PCM16, with a `AudioPlaybackCaptureConfiguration` matching USAGE_MEDIA, USAGE_GAME and USAGE_UNKNOWN.
  - Logged RMS and peak once per second.
- In each app I started playback without logging in, then ran a 10-12 s capture. I logged:
  - The app's `AudioPlaybackConfiguration` from `dumpsys audio`: usage and flags.
  - The capture levels.
- Baseline with nothing playing: RMS 0, peak 0.
- Cleanup:
  - Uninstalled the probe and every app I installed.
  - Removed `/sdcard/ui.xml` and released the emulator.
  - YouTube stays on the device at the Play-updated version, because the image forces that update.
  - My files under `.scratch/` are gone. The directory now holds another session's files, which I left alone.

## Per-app result

The `allowAudioPlaybackCapture` column shows:
- the manifest attribute (absent means the targetSdk default applies),
- and the effective private flag from `dumpsys package`.

| App (package) | Version | targetSdk | `allowAudioPlaybackCapture` | Player attributes seen while playing | Capturable? | Evidence |
|---|---|---|---|---|---|---|
| YouTube (`com.google.android.youtube`) | 21.50.522 | 37 | absent → ALLOW | AudioTrack, USAGE_MEDIA / MUSIC, flags 0xA00 | **Yes** | Entire screen: -13 to -26 dBFS, peak 22574. Single-app mode (YouTube picked): -13.7 to -24.6 dBFS, peak 31804. First ~10 s silent (player muted, ad or pre-roll). **Free YouTube pauses about 1 s after leaving the foreground**, and stopped when our consent dialog covered it. |
| YouTube Music (`com.google.android.apps.youtube.music`) | 6.49.53 | 34 | absent → ALLOW | not observed | **Unverified** (manifest: allowed) | Without an account/Premium the app shows "only available to Premium members in your area", so nothing played. |
| Melon (`com.iloen.melon`) | 6.29.0.1 | 36 | absent → ALLOW | USAGE_MEDIA, flags 0xA00 | **Yes** | 1-minute preview, logged out ("전곡 듣기는 로그인 후"). -17.4 to -28.9 dBFS, peak 17751. Kept playing in the background through the consent dialog. |
| Genie (`com.ktmusic.geniemusic`) | 06.02.01 | 36 | absent → ALLOW | USAGE_MEDIA, flags 0xA00 | **Yes** | 1-minute preview ("1분 미리듣기"). -9.1 to -16 dBFS, peak 32768. |
| FLO (`skplanet.musicmate`) | 26.121.0 | 36 | absent → ALLOW | AudioTrack, USAGE_MEDIA / MUSIC, flags 0xA00 | **Yes** | Playlist preview, logged out. -10.9 to -27.8 dBFS, peak 32767. One silent second, probably a track change. |
| Bugs (`com.neowiz.android.bugs`) | 5.08.06 | 36 | absent → ALLOW | AudioTrack, USAGE_MEDIA, flags 0xA00. A MediaPlayer with USAGE_UNKNOWN, flags 0x800 also exists. | **Yes** | Logged-out preview. -13.5 to -21.8 dBFS, peak 19814. Refuses to start until Bluetooth "nearby devices" is granted. |
| Spotify (`com.spotify.music`) | 9.2.10.3040 | 37 | **explicit `true`** → ALLOW | not observed | **Unverified** (manifest: explicitly allowed) | Opens on "Sign up free / Log in"; nothing plays without an account. |
| Samsung Music | n/a | n/a | n/a | n/a | **Unverified** | Ships only on Samsung devices. Not on the Play emulator image. |

How to read the evidence:
- Flags 0xA00 = `FLAG_DEEP_BUFFER | FLAG_MUTE_HAPTIC`.
  - The flags that would block capture are absent: `FLAG_NO_MEDIA_PROJECTION` (0x400) and `FLAG_NO_SYSTEM_CAPTURE` (0x1000).
- All seven APKs reference `setAllowedCapturePolicy` in their dex. That is most likely ExoPlayer/Media3 plumbing.
  - In the five apps we could run, the policy at runtime was "capture allowed".
  - An app could still switch policy per content, for example for full tracks played after login. A logged-in run would settle this. I did not do one, because of the no-login rule.

Extra finding (Android 15 image) about "Share one app":
- When the consent dialog was set to "A single app" and **Spotify** was picked (idle, on its login screen), the capture still recorded **Bugs** playing in the background: -19.2 to -22.9 dBFS, peak 17293.
- So the single-app choice limits the video, not the audio. Audio capture follows only the AudioPlaybackCapture rules.
- For us, the user may pick any app, even our own, and still get the music. This is measured on one image only. The docs say nothing about audio under app screen sharing.

## UX flow (what the user would go through)

1. Start the music app and begin playback.
   - On free YouTube, playback stops once our app comes to the foreground. A working setup needs YouTube Premium (background play) or picture-in-picture, which is untested.
   - The Korean apps keep playing, but logged-out or free tiers stop after a 1-minute preview.
2. In EchoMic, tap "Sing with what's playing" and confirm the explicit consent step.
3. The system dialog appears: "Start recording or casting with EchoMic?"
   - On 14 QPR2+ it defaults to "A single app" and opens an app picker; the user can switch to "Entire screen".
   - **This dialog appears in every session.** Android 14+ rejects reusing the consent intent or creating a second virtual display with `SecurityException`.
4. While capturing, the status-bar cast/recording chip shows (15 QPR1+), and the projection-active notification is visible.
   - Locking the screen stops the projection on 15 QPR1+. We must handle `MediaProjection.Callback.onStop` and end the capture leg cleanly. Mid-song screen-off kills the capture.
5. Stop recording. The file contains the voice plus the captured music, aligned as described below.

There is a real friction point. People often start singing with the phone locked or in a pocket. The forced dialog plus screen-lock stop make that impossible.

## Manifest, policy and declaration work

- Manifest:
  - Our service (`android/app/src/main/AndroidManifest.xml:63-66`, `EchoMicForegroundService`, now `foregroundServiceType="microphone"`) becomes `microphone|mediaProjection`.
  - Add `FOREGROUND_SERVICE_MEDIA_PROJECTION`.
  - `RECORD_AUDIO` is already present.
- Order of runtime calls, which the FGS doc makes a prerequisite:
  1. `createScreenCaptureIntent` and get the result.
  2. Start or upgrade the FGS with the `mediaProjection` type.
  3. Call `getMediaProjection`.
  4. Register the callback before `createVirtualDisplay` or capture.
  - We do not need a virtual display for audio only, but the token is still single-use.
- Capture API is Java-only: `AudioRecord.Builder().setAudioPlaybackCaptureConfig(...)`. There is no AAudio/Oboe equivalent.
  - Needed: a Kotlin capture thread that feeds a lock-free ring into the native engine.
- Play Console, App content, foreground service declaration (required for targetSdk 34+):
  - Fields: a description, the user impact if the task is deferred, a **video** of the feature, and a use case.
  - The listed `mediaProjection` use case is "projecting media to a non-primary display or external devices ... including streaming".
  - Ours ("record other apps' audio into a karaoke take") is not listed. We would file a custom use case. Review outcome is uncertain.
- Store listing: must not promote recording songs from YouTube, Melon and similar services. Owner already flagged this in the plan.
- iOS: there is no in-app equivalent.
  - The only route is a ReplayKit **broadcast upload extension**: a new target and a pbxproj change.
  - The user starts it from Control Center or an in-app `RPSystemBroadcastPickerView`.
  - The extension receives `.audioApp` buffers and runs in a separate, tightly memory-limited process.
  - When audio is unavailable, ReplayKit delivers silent buffers.
  - Whether protected or streamed audio (Apple Music, Melon, YouTube) arrives non-silent is **unverified**. Developers report missing app audio in some setups.
  - Not recommended.

## Latency and sync implications

- The captured samples are the system mixer's output for that app, taken **before** the output device. The API "does not affect the latency of the app whose audio is being captured."
- The singer, however, hears that audio **after** the output path latency L_out: speaker, wired, or Bluetooth (often 150-250 ms on BT). Our mic adds input latency L_in.
- To match what the singer heard, the recording mix needs the capture delayed by roughly D_cap = L_out + L_in − L_capture.
  - L_capture is the capture pipeline's own buffering. It was **not measured**: the emulator runs `-no-audio`, so no acoustic loopback was possible.
- Our M3 MR path computes the delay from our own output stream. Here the player is another app, so there is no timestamp for its stream.
  - Best estimate: assume the other app uses the same route, and reuse our own output-latency estimate for that route plus our input latency.
  - We would still need a manual nudge slider or a click test. That contradicts the plan's "no manual sync slider" goal.
- Speaker mode:
  - The other app also plays the song out loud.
  - That bleed reaches our mic but is not in our canceller reference.
  - Fix: feed the captured stream into the canceller reference, as M8 does for our MR.
    - It is the best possible reference, since it is the exact signal.
    - But it means a second reference ring and clock-drift handling, because the capture clock differs from the output stream's clock.
  - Without it, the guard (step 15) and the pitch scorer see music bleed. M7 already skips the pitch score when MR plays on speaker; the same rule would apply here.
- Headphones/BT: no bleed. Only the D_cap alignment matters.
- Drift: the capture runs on its own `AudioRecord` clock. Over a 4-minute song, a small ppm mismatch with our input stream can drift tens of ms. Long takes need a resampler or periodic re-alignment.
- Insertion point: the recording mix at `audio_engine.cpp:350` (`recorder_.push(recMix_...)`), next to `mr_.mixRecord`. Same structure as M3, with a different source.

## Copyright and ToS exposure

- YouTube Terms of Service, "Permissions and Restrictions":
  - Item 1 forbids "access, reproduce, download, distribute, transmit, broadcast, display, sell, license, alter, modify or otherwise use any part of the Service or any Content" except as authorized by the Service or with written permission.
  - Item 9 limits use to personal, non-commercial use.
  - Capturing YouTube audio into a saved, shareable file reproduces and alters content. That is outside what the ToS authorizes.
  - The ToS binds the user, but an app built around doing it exposes us. The store-review and DMCA angle risks a policy strike or a complaint.
- Korean services (Melon, Genie, FLO, Bugs):
  - Streaming licenses are for listening. Logged-out playback is a 1-minute preview.
  - I did not read each service's terms in this spike. Assume they forbid recording or extraction, as is standard. **Not checked.**
- Copyright (KR):
  - A take saved with the original master recording embedded is a reproduction of the sound recording.
  - Private use may cover it. Sharing it (our share sheet, uploading to social media) is not private use.
  - Our own MR import has the same issue, but there the user supplies a file they hold. Capture actively pulls from a licensed stream.
  - **Not reviewed by counsel.**
- Apps can opt out at any time with a manifest flag or a runtime policy change. The feature can break silently per app, per update, or per content (for example DRM full tracks after login).

## Go/no-go

**No-go for 1.0.9; revisit only on an explicit owner decision.**

Reasons:
1. The flagship source is YouTube. Free YouTube stops playing when our app is foregrounded, and its ToS forbids the use.
2. The consent dialog appears every session, and capture stops on screen lock (15 QPR1+).
3. The Korean apps capture fine, but only previews play without a paid account, and a logged-in full-track run is unverified.
4. Play review has to accept a custom `mediaProjection` use case backed by a video. That is uncertain.
5. Sync needs an estimated delay with no timestamp from the source app, plus drift handling. Speaker mode needs a second canceller reference.

Cost if the owner says go (Android only):

| Item | Effort |
|---|---|
| Kotlin consent and FGS upgrade flow, `onStop` and screen-lock handling, per-session UI | 1 run |
| Capture thread → lock-free ring → native `capMix` into the recording, gain, mute when not running | 1-2 runs |
| D_cap estimate from route latency + nudge, drift handling (resample or re-align) | 1-2 runs |
| Speaker mode: captured stream as a second canceller reference (with M8) + sim gate | 1 run |
| Play FGS declaration + demo video, listing wording, analytics | 0.5 run + owner |
| Device matrix: Samsung (Samsung Music), Pixel, BT/wired/speaker; one logged-in full-track check per app done by the owner | owner time |

Roughly 5 to 7 coder runs. iOS is excluded: it would need a separate extension spike with low odds.

## Sources

- Android, capture audio playback: https://developer.android.com/media/platform/av-capture
- Android, media projection (consent per session, Android 14 single-use token, app screen sharing, 15 QPR1 chip and lock stop): https://developer.android.com/media/grow/media-projection
- Android, foreground service types (`mediaProjection` prerequisites, `FOREGROUND_SERVICE_MEDIA_PROJECTION`): https://developer.android.com/develop/background-work/services/fgs/service-types
- Google Play, foreground service requirements and declaration: https://support.google.com/googleplay/android-developer/answer/13392821
- YouTube Terms of Service: https://www.youtube.com/static?template=terms&hl=en
- ReplayKit `processSampleBuffer(_:with:)` (sample types, silence when no audio): https://developer.apple.com/documentation/replaykit/rpbroadcastsamplehandler/processsamplebuffer(_:with:)
- Apple Developer Forums, "No app audio in Broadcast Upload Extension": https://developer.apple.com/forums/thread/91322
