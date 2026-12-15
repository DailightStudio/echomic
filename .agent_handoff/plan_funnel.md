# Plan: measurable funnel + D1 retention levers (echomic, base commit 75a585b)

Executed as "plan path + step N". Each step is self-contained. Line numbers are as of 75a585b;
earlier steps shift later lines in `lib/home_screen.dart`, so always match on the quoted code, not the number.
Do not change audio/DSP/native engine code in any step.

## Facts verified in code (why the plan looks like this)

- `lib/home_screen.dart:536-538` start path: `_sessionStart = DateTime.now(); await _refreshRoute(); Analytics.echoStart(_output, _latencyMs, _speakerAec);`
  -> latency is read immediately after `_engine.start()`. Native value is `inputStream_->calculateLatencyMillis() + outputStream_->calculateLatencyMillis()` (`android/app/src/main/cpp/audio_engine.cpp:205-215`), which is not settled right after open.
- `lib/home_screen.dart:504` already calls `Permission.notification.request()` on Android at every Start (for the FGS notification). So on Android the POST_NOTIFICATIONS prompt already exists and is already asked at a good moment; the reminder must NOT ask again, only check `isGranted`. `POST_NOTIFICATIONS` is already in `android/app/src/main/AndroidManifest.xml:7`.
- The native `record` stop event carries `path`, `durationMs`, `reason` (`AudioEnginePlugin.kt:230-236`, `AudioEnginePlugin.swift:204-206`, doc at `lib/audio_engine.dart:24-25`). So a share CTA can be offered directly from the "saved" snackbar at `lib/home_screen.dart:149-155`.
- Share already exists only inside `lib/recordings_screen.dart:139-145` (`_share`), using `SharePlus.instance.share(ShareParams(files: [XFile(f.path)]))`. Nothing is logged for play/share/rename/delete.
- `lib/ads.dart:219-248` `StopInterstitial.maybeShow` returns `Future<void>`; it counts real sessions (>=60 s) in pref `adSessions`, with 3-session grace. Nothing logs when the ad is shown.
- Notification small icon already exists: `R.drawable.ic_stat_mic` (`EchoMicForegroundService.kt:116`).
- `.scratch/` is gitignored; `.agent_handoff/ga_ref_breakdowns.py` holds the working `rep()` helper and `.agent_handoff/ga_ref_cohort.py` the cohort request.

## GA admin: register these BEFORE/AFTER shipping (owner action, not coder)

Event-scoped custom dimensions (Admin > Custom definitions > Create custom dimension, scope Event):
| Dimension name | Event parameter | Used by event |
|---|---|---|
| latency_bucket | latency_bucket | echo_latency |
| share_from | share_from | recording_share |
| share_result | share_result | recording_share |
| review_trigger | review_trigger | review_prompt_shown |

User-scoped custom dimension: `echo_sessions` (user property `echo_sessions`).
`output` and `mode` are already registered (they are queried today). Archive the custom metric `latency_ms` (no longer sent).
Param names deliberately avoid `source`/`medium`/`campaign` (GA traffic-source reserved).

New events (no registration needed for counts): `echo_latency`, `recording_play`, `recording_share`, `recording_rename`, `recording_delete`, `ad_interstitial_shown`, `review_prompt_shown`, `reminder_scheduled`, `reminder_open`.

---

## Step 1 - Latency sampled after settle + echo_sessions user property

Files: `lib/analytics.dart`, `lib/home_screen.dart`.

1a. `lib/analytics.dart:35-40` current:
```dart
  static void echoStart(AudioOutput output, double? latencyMs, bool speakerAec) =>
      _log('echo_start', {
        'output': output.name,
        'mode': speakerAec ? 'speaker_aec' : 'raw',
        if (latencyMs != null) 'latency_ms': latencyMs.round(),
      });
```
Replace with:
- `static void echoStart(AudioOutput output, bool speakerAec)` logging only `output` and `mode` (drop `latency_ms`), and then calling `_bumpEchoSessions()` (fire-and-forget).
- `static Future<void> _bumpEchoSessions()`: `SharedPreferences.getInstance()`, key `'echoSessionCount'`, increment, store, then `_fa?.setUserProperty(name: 'echo_sessions', value: _sessionBucket(n))` with `.catchError` like `_log`. Wrap in try/catch; must never throw.
- `static String _sessionBucket(int n)`: `1`->"1", `2`->"2", `3`->"3", `4-5`->"4-5", `6-10`->"6-10", else "11+".
- `static String latencyBucket(double? ms)`: null, `<0` or `>2000` -> "invalid"; `<50` "<50"; `<100` "50-100"; `<200` "100-200"; `<400` "200-400"; else "400+".
- `static void echoLatency(AudioOutput output, bool speakerAec, double? ms) => _log('echo_latency', {'output': output.name, 'mode': speakerAec ? 'speaker_aec' : 'raw', 'latency_bucket': latencyBucket(ms)});`
- Add `import 'package:shared_preferences/shared_preferences.dart';`.

1b. `lib/home_screen.dart`:
- Field: next to `double? _latencyMs;` (line 120) add `Timer? _latencyTimer;`.
- Start path, line 536-538 current:
```dart
          _sessionStart = DateTime.now();
          await _refreshRoute();
          Analytics.echoStart(_output, _latencyMs, _speakerAec);
```
  Change the call to `Analytics.echoStart(_output, _speakerAec);` and right after it schedule:
```dart
          _latencyTimer?.cancel();
          _latencyTimer = Timer(const Duration(seconds: 2), () async {
            if (!mounted || !_running) return;
            await _refreshRoute();
            if (!mounted || !_running) return;
            Analytics.echoLatency(_output, _speakerAec, _latencyMs);
          });
```
  (`_running` becomes true in the setState at line 543, well before 2 s.) Keep the immediate `_refreshRoute()` for the on-screen status.
- Cancel `_latencyTimer?.cancel(); _latencyTimer = null;` in: user-stop branch (line 464 area, just after `await _engine.stop();`), native-stop branch (line 179-180 area, after `_engine.stop();`), and `dispose()` (line 218-226).

Verify: `flutter analyze` clean; `flutter build apk --debug` succeeds. `grep -n "latency_ms" lib/` returns nothing.

---

## Step 2 - Recording-list and interstitial events

Files: `lib/analytics.dart`, `lib/recordings_screen.dart`, `lib/ads.dart`.

2a. `lib/analytics.dart` add:
```dart
  static void recordingPlay() => _log('recording_play', {});
  /// [from]: 'list' | 'post_record'; [result]: ShareResultStatus.name.
  static void recordingShare(String from, String result) =>
      _log('recording_share', {'share_from': from, 'share_result': result});
  static void recordingRename() => _log('recording_rename', {});
  static void recordingDelete() => _log('recording_delete', {});
  static void adInterstitialShown() => _log('ad_interstitial_shown', {});
```

2b. `lib/recordings_screen.dart` (add `import 'analytics.dart';`):
- `_togglePlay` line 121-123: after `await _player.play(DeviceFileSource(f.path));` add `Analytics.recordingPlay();` (only the play branch, not stop).
- `_share` line 139-145 current `await SharePlus.instance.share(ShareParams(files: [XFile(f.path)]));` -> `final r = await SharePlus.instance.share(...); Analytics.recordingShare('list', r.status.name);`
- `_rename` line 186-187: after `await f.rename(target.path);` (inside try) add `Analytics.recordingRename();`.
- `_delete` line 212-213: after `await f.delete();` (inside try) add `Analytics.recordingDelete();`.

2c. `lib/ads.dart` (add `import 'analytics.dart';`): in `maybeShow`, the `FullScreenContentCallback(` at line 236 add
`onAdShowedFullScreenContent: (_) => Analytics.adInterstitialShown(),`.
Do not change `maybeShow` signature in this step.

Verify: `flutter analyze` clean; `flutter build apk --debug` succeeds.

---

## Step 3 - Share CTA right after a recording is saved

File: `lib/home_screen.dart` (+ `lib/analytics.dart` only if Step 2 not yet applied: then add `recordingShare` exactly as in 2a).

Current `lib/home_screen.dart:145-155`:
```dart
            if (!rec && _recording) {
              final reason = event['reason'] as String? ?? 'unknown';
              Analytics.recordStop(
                  reason, (event['durationMs'] as num?)?.toInt() ?? 0);
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text(reason == 'cap'
                    ? '최대 녹음 시간에 도달하여 녹음을 저장했습니다.'
                    : '녹음을 저장했습니다.'),
                duration: const Duration(seconds: 3),
              ));
            }
```
Change:
- Read `final path = event['path'] as String?;`.
- SnackBar: `duration: const Duration(seconds: 8)`, and when `path != null` add `action: SnackBarAction(label: '공유', onPressed: () => _shareRecording(path))`. Keep the content text unchanged.
- New method in `_HomeScreenState` (next to `_toggleRecording`, line 399):
```dart
  Future<void> _shareRecording(String path) async {
    try {
      final r = await SharePlus.instance.share(ShareParams(files: [XFile(path)]));
      Analytics.recordingShare('post_record', r.status.name);
    } catch (e) {
      debugPrint('share failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('공유할 수 없습니다.')));
      }
    }
  }
```
- Add `import 'package:share_plus/share_plus.dart';` (already a dependency in `pubspec.yaml`).
No new screen, no dialog: the snackbar action is the CTA (record_stop count is its denominator).

Verify: `flutter analyze` clean; `flutter build apk --debug` succeeds. Manual (reviewer): record, stop recording while echo keeps running, tap 공유 -> share sheet with the .wav; echo keeps running.

---

## Step 4 - In-app review prompt, once, at a positive moment

Files: `pubspec.yaml`, new `lib/engagement.dart`, `lib/analytics.dart`, `lib/ads.dart`, `lib/home_screen.dart`.

Trigger rule (single trigger point, avoids clashing with the share snackbar and never mid-singing):
on a USER stop of an echo session that lasted >= 60 s, if no interstitial was shown on that stop, and
(saved recordings >= 2 OR real sessions >= 3), request review once ever.

4a. `flutter pub add in_app_review`.

4b. `lib/analytics.dart` add:
```dart
  /// requestReview() gives no feedback on whether the OS actually displayed it.
  static void reviewPromptShown(String trigger) =>
      _log('review_prompt_shown', {'review_trigger': trigger});
```

4c. New `lib/engagement.dart`:
```dart
class Engagement {
  Engagement._();
  static const _realSessionsKey = 'engRealSessions';
  static const _savedRecsKey = 'engSavedRecordings';
  static const _reviewAskedKey = 'reviewAsked';

  /// Call when a recording is saved with durationMs >= 10000.
  static Future<void> recordingSaved();           // ++_savedRecsKey
  /// Call after a user stop of an echo session >= 60 s. Returns new count.
  static Future<int> realSessionEnded();          // ++_realSessionsKey
  /// Once ever. trigger: 'recordings' | 'sessions'.
  static Future<void> maybeAskReview({required bool adShown});
}
```
`maybeAskReview`: return if `adShown` or pref `_reviewAskedKey` true; compute trigger from the two counters (recordings>=2 -> 'recordings', else sessions>=3 -> 'sessions', else return); `if (!await InAppReview.instance.isAvailable()) return;` set `_reviewAskedKey=true` BEFORE calling `requestReview()`; then `Analytics.reviewPromptShown(trigger)`. All in try/catch, never throws.

4d. `lib/ads.dart:219` change `static Future<void> maybeShow(Duration session)` to `static Future<bool> maybeShow(...)`: every early `return;` becomes `return false;`, and after `ad.show();` (line 247) `return true;`. Keep doc comment, add "Returns true when an ad was shown."

4e. `lib/home_screen.dart`:
- Record stop handler (line 145-148): after `Analytics.recordStop(...)`, if `reason != 'engine'` and `durationMs >= 10000` call `Engagement.recordingSaved();`.
- User stop, line 476-480 current:
```dart
        Analytics.echoStop(
            'user', started == null ? null : DateTime.now().difference(started));
        if (started != null) {
          StopInterstitial.maybeShow(DateTime.now().difference(started));
        }
```
  Replace the `if` with `if (started != null) _afterUserStop(DateTime.now().difference(started));` and add (not awaited, so `_busy` in the `finally` at line 566 is not held by an ad/review):
```dart
  Future<void> _afterUserStop(Duration played) async {
    final adShown = await StopInterstitial.maybeShow(played);
    if (played < const Duration(seconds: 60)) return;
    await Engagement.realSessionEnded();
    if (!mounted) return;
    await Engagement.maybeAskReview(adShown: adShown);
  }
```
- `import 'engagement.dart';`.
Note: interstitial grace is 3 real sessions (`lib/ads.dart:190`), so the sessions>=3 trigger fires on the 3rd real stop, which is still ad-free.

Verify: `flutter pub get`, `flutter analyze` clean, `flutter build apk --debug` succeeds. (Play review sheet only appears for Play-installed builds; reviewer checks via internal testing track, not debug.)

---

## Step 5 - One next-day reminder notification, opt-out-able

Files: `pubspec.yaml`, `android/app/build.gradle.kts`, `android/app/src/main/AndroidManifest.xml`, new `lib/reminder.dart`, `lib/analytics.dart`, `lib/main.dart`, `lib/home_screen.dart`.

Behaviour:
- Scheduled once ever, at the end of the FIRST real session (user stop, >= 60 s) - i.e. after a positive moment, never on first launch.
- Fires ~23 h later; if that local hour is < 10 move to 10:00 same date, if >= 22 move to 21:00 same date.
- Android: no new permission prompt (Start already asks, `home_screen.dart:504`); schedule only if `Permission.notification.isGranted`. iOS: ask via the plugin at this moment; schedule only if granted. Plugin init must NOT request iOS permission.
- If the app is opened on a later calendar day before the reminder fires, cancel it (user came back on their own).
- Opt-out: a switch in the advanced settings card; OFF cancels any pending reminder and prevents scheduling.

5a. `flutter pub add flutter_local_notifications timezone`. Check the installed version's README for: required `coreLibraryDesugaring` version and the exact `zonedSchedule` signature (positional vs named changed across majors) and use what the installed version requires.

5b. `android/app/build.gradle.kts`: in `compileOptions` (line 23-26) add `isCoreLibraryDesugaringEnabled = true`; append at end of file
```kotlin
dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:<version from README>")
}
```

5c. `android/app/src/main/AndroidManifest.xml`: inside `<application>`, after the `<service .../>` (line 52-55) add
`<receiver android:exported="false" android:name="com.dexterous.flutterlocalnotifications.ScheduledNotificationReceiver" />`.
No SCHEDULE_EXACT_ALARM, no boot receiver (inexact mode; a reboot loses the single reminder - acceptable).

5d. `lib/analytics.dart` add `static void reminderScheduled() => _log('reminder_scheduled', {});` and `static void reminderOpen() => _log('reminder_open', {});`.

5e. New `lib/reminder.dart`, class `Reminder` (static, private ctor), id `1001`, payload `'d1'`, Android channel id `'reminder'` name `'다시 부르기 알림'`, small icon `'ic_stat_mic'`; prefs `'reminderEnabled'` (default true), `'reminderScheduled'` (bool), `'reminderAt'` (int epoch ms), `'reminderSetOn'` (int epoch ms):
- `static Future<void> init()`: `tz.initializeTimeZones()` (`package:timezone/data/latest.dart`); initialize plugin with `AndroidInitializationSettings('ic_stat_mic')` and `DarwinInitializationSettings(requestAlertPermission: false, requestBadgePermission: false, requestSoundPermission: false)`; then `getNotificationAppLaunchDetails()` -> if launched by payload `'d1'`, `Analytics.reminderOpen()`; then if `reminderAt` is in the future and today's local date is after the date of `reminderSetOn`, `cancel(1001)`. All in try/catch.
- `static Future<bool> isEnabled()`, `static Future<void> setEnabled(bool v)` (false -> `cancel(1001)`).
- `static Future<void> maybeScheduleAfterFirstSession()`: return if disabled or `reminderScheduled`; permission check as above; compute local time, convert `tz.TZDateTime.from(when.toUtc(), tz.UTC)`; `zonedSchedule(... androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle, payload: 'd1')`, title `'에코마이크'`, body `'오늘도 한 곡 불러볼까요? 어제 설정 그대로 준비돼 있어요.'`; set prefs; `Analytics.reminderScheduled()`.

5f. `lib/main.dart:6-8` current:
```dart
  WidgetsFlutterBinding.ensureInitialized();
  await Analytics.init();
  runApp(const EchomicApp());
```
Add `await Reminder.init();` after `Analytics.init()` (import `reminder.dart`).

5g. `lib/home_screen.dart`:
- In `_afterUserStop` (from Step 4; if Step 4 not applied yet, create it as in 4e without the Engagement/review lines and with `StopInterstitial.maybeShow(played)` not awaited for a result): after the 60 s check call `Reminder.maybeScheduleAfterFirstSession();` (it is a no-op after the first time).
- State field `bool _reminderEnabled = true;`, loaded in `_loadPrefs` (line 302-320) via `await Reminder.isEnabled()` (load before the `setState`).
- Advanced card: after the '스피커 모드 자동' `SwitchListTile` (ends line 805, before the `Align(` with '기본값으로 되돌리기'), add
```dart
                          SwitchListTile(
                            title: const Text('다음 날 알림'),
                            subtitle: const Text('처음 쓴 다음 날 한 번만 알려드려요'),
                            value: _reminderEnabled,
                            onChanged: (v) {
                              setState(() => _reminderEnabled = v);
                              Reminder.setEnabled(v);
                            },
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                          ),
```
  `_resetAdvanced` must NOT touch this switch.

Verify: `flutter pub get`, `flutter analyze` clean, `flutter build apk --debug` succeeds. Manual (reviewer): temporarily shorten delay in a local build to confirm the notification fires with the mic icon and opening it logs `reminder_open` in GA DebugView; do not commit the shortened delay.

---

## Step 6 - Repeatable report: tools/ga_funnel.py

File: new `tools/ga_funnel.py` (only). Reuse `rep()`/`ev()` from `.agent_handoff/ga_ref_breakdowns.py` (lines 1-13) and the cohort request from `.agent_handoff/ga_ref_cohort.py` (lines 1-12), with these changes:
- Key path from env `GA_SA_KEY` (exit with a clear message if unset); scope `analytics.readonly`; `PROPERTY = '560635676'`; `AuthorizedSession`. No hard-coded key path.
- `argparse`: `--days` (default 28) for the date range.
- `rep()` returns rows (list of tuples) instead of printing; on API error print the message and return [] (unregistered dimensions must not crash the run).
- Sections, in order:
  1. Funnel (users who fired each event; not strictly sequential): `first_open, echo_start, preset_select, record_start, record_stop, recording_play, recording_share, autotune_hold, ad_interstitial_shown, review_prompt_shown, reminder_scheduled, reminder_open, app_remove`, metric `activeUsers`, printed with % of first_open.
  2. Cohort retention: three 14-day `firstSessionDate` cohorts computed from today so the newest ends 8 days ago (D7 complete); `cohortsRange` DAILY 0..7; print size, D1, D2, D7 users and %.
  3. echo_start split by `customEvent:output` x `customEvent:mode` (users, events).
  4. echo_latency split by `customEvent:output` x `customEvent:latency_bucket`.
  5. recording_share by `customEvent:share_from` x `customEvent:share_result`.
  6. Users by `customUser:echo_sessions`.
  7. echo_stop by `customEvent:reason`.
- `if __name__ == '__main__': main()`.

Verify: `python -I -m py_compile tools/ga_funnel.py`; then with `GA_SA_KEY` set to the service-account JSON already used by `.agent_handoff/ga_ref_breakdowns.py`, `python -I tools/ga_funnel.py --days 90` prints sections 1, 2, 3, 7 with numbers matching the current known values (first_open ~340, echo_start ~312); sections 4-6 may print an API error until the new dimensions are registered and data arrives.
