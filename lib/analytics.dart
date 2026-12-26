import 'dart:io';

import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'audio_engine.dart';
import 'firebase_options.dart';

/// Usage events for retention and funnel questions (first_open, session_start,
/// user_engagement and app_remove come from the SDK itself). Every call is
/// fire-and-forget: analytics must never block or break the audio path.
class Analytics {
  Analytics._();

  static FirebaseAnalytics? _fa;

  static Future<void> init() async {
    try {
      // Android: the default app already exists, built from resources.
      await Firebase.initializeApp(options: Platform.isIOS ? iosFirebaseOptions : null);
      _fa = FirebaseAnalytics.instance;
    } catch (e) {
      debugPrint('analytics init failed: $e');
    }
  }

  /// Tests read the events here; Firebase is not initialised under flutter test.
  @visibleForTesting
  static void Function(String name, Map<String, Object> params)? logTap;

  /// Tests read user properties here, like [logTap].
  @visibleForTesting
  static void Function(String name, String value)? propTap;

  static void _setUserProp(String name, String value) {
    propTap?.call(name, value);
    final fa = _fa;
    if (fa == null) return;
    fa.setUserProperty(name: name, value: value).catchError((Object e) {
      debugPrint('analytics user prop $name failed: $e');
    });
  }

  /// What an event calls a failure it has no name for, where that is not
  /// `other`.
  static const _genericReason = {
    'record_stop': 'error',
    'mr_import': 'unreadable',
  };

  static void _log(String name, Map<String, Object> params) {
    // Apple's required reason E174.1 (ios/Runner/PrivacyInfo.xcprivacy): what
    // the disk space says, or anything derived from it, stays on the device.
    // Events about something else are sent under their generic failure;
    // [saveFail] is not sent at all.
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      params = params.map((k, v) =>
          MapEntry(k, v == 'no_space' ? _genericReason[name] ?? 'other' : v));
    }
    logTap?.call(name, params);
    final fa = _fa;
    if (fa == null) return;
    fa.logEvent(name: name, parameters: params).catchError((Object e) {
      debugPrint('analytics $name failed: $e');
    });
  }

  static Map<String, Object> _echoRoute(AudioOutput output, bool speakerAec) => {
        'output': output.name,
        'mode': speakerAec ? 'speaker_aec' : 'raw',
      };

  static void echoStart(AudioOutput output, bool speakerAec) {
    _log('echo_start', _echoRoute(output, speakerAec));
    _setUserProp('last_output', output.name);
    _bumpEchoSessions();
  }

  /// The running session's route settled on [output] (mid-session unplug or
  /// plug): keeps last_output on what the user actually ended up using.
  static void routeSettled(AudioOutput output) =>
      _setUserProp('last_output', output.name);

  static Future<void> _bumpEchoSessions() async {
    try {
      const key = 'echoSessionCount';
      final prefs = await SharedPreferences.getInstance();
      final n = (prefs.getInt(key) ?? 0) + 1;
      await prefs.setInt(key, n);
      await _fa?.setUserProperty(name: 'echo_sessions', value: _sessionBucket(n));
    } catch (e) {
      debugPrint('analytics echo_sessions failed: $e');
    }
  }

  static String _sessionBucket(int n) {
    if (n <= 3) return n.toString();
    if (n <= 5) return '4-5';
    if (n <= 10) return '6-10';
    return '11+';
  }

  static String latencyBucket(double? ms) {
    if (ms == null || !ms.isFinite || ms < 0 || ms > 2000) return 'invalid';
    if (ms < 50) return '<50';
    if (ms < 100) return '50-100';
    if (ms < 200) return '100-200';
    if (ms < 400) return '200-400';
    return '400+';
  }

  /// [estimated]: the reading includes a guessed input latency (lat_est: 1).
  /// On Bluetooth the readings go unbucketed too: [ms] and the platform's
  /// output latency [outMs]. [btMonitor]: the echo-only switch, null where it
  /// is not on offer. [btDelayMeasured]: [ms] includes a measured Bluetooth
  /// delay (lat_src). [btState], [btMisses], [btProbe]: what the echo-only
  /// monitor reports, null where the platform does not (bt_state, bt_misses,
  /// bt_probe).
  static void echoLatency(AudioOutput output, bool speakerAec, double? ms,
          {bool estimated = false,
          double? outMs,
          bool? btMonitor,
          bool btDelayMeasured = false,
          BtMonitorState? btState,
          int? btMisses,
          String? btProbe}) =>
      _log('echo_latency', {
        ..._echoRoute(output, speakerAec),
        'latency_bucket': latencyBucket(ms),
        if (estimated) 'lat_est': 1,
        if (output == AudioOutput.bluetooth) ...{
          if (latencyBucket(ms) != 'invalid') 'lat_ms': ms!.round(),
          if (latencyBucket(outMs) != 'invalid') 'out_ms': outMs!.round(),
          'lat_src': btDelayMeasured ? 'measured' : 'reported',
          if (btState != null) 'bt_state': btState.name,
          if (btMisses != null) 'bt_misses': btMisses,
          if (btProbe != null) 'bt_probe': btProbe,
        },
        if (btMonitor != null) 'bt_monitor': btMonitor ? 'on' : 'off',
      });

  /// A Bluetooth delay measurement ended. [result]: ok, or why not; the
  /// readings go with ok only. No port uid, no device name.
  static void btDelayMeasure(String result,
          {double? measuredMs, double? extraMs}) =>
      _log('bt_delay_measure', {
        'result': result,
        if (result == 'ok') ...{
          if (measuredMs != null && measuredMs.isFinite)
            'measured_ms': measuredMs.round(),
          if (extraMs != null && extraMs.isFinite) 'extra_ms': extraMs.round(),
        },
      });

  static String durationBucket(Duration? d) {
    if (d == null || d.isNegative) return 'invalid';
    final s = d.inSeconds;
    if (s < 30) return '<30s';
    if (s < 120) return '30s-2m';
    if (s < 300) return '2-5m';
    if (s < 900) return '5-15m';
    return '15m+';
  }

  /// [reason]: 'user' for the in-app button, otherwise the native stop reason.
  /// [howls]: howl episodes the suppressor reported during the session.
  /// [btMonitor]: as in [echoLatency].
  static void echoStop(
    String reason,
    Duration? played,
    AudioOutput output,
    bool speakerAec, {
    required bool freqShift,
    int howls = 0,
    bool? btMonitor,
  }) =>
      _log('echo_stop', {
        ..._echoRoute(output, speakerAec),
        'reason': reason,
        if (played != null) 'duration_s': played.inSeconds,
        'duration_bucket': durationBucket(played),
        'freq_shift': freqShift ? 'on' : 'off',
        'howl_n': howls,
        if (btMonitor != null) 'bt_monitor': btMonitor ? 'on' : 'off',
      });

  /// [cause]: permission_denied, permission_permanent, engine, background, error.
  static void startFailed(String cause) => _log('start_failed', {'cause': cause});

  static void presetSelect(String name) => _log('preset_select', {'name': name});
  static void recordStart() => _log('record_start', {});
  /// [mr]: the MR played at some point of the take (its mix is in the file).
  static void recordStop(String reason, int durationMs, {bool mr = false}) =>
      _log('record_stop', {
        'reason': reason,
        'duration_s': durationMs ~/ 1000,
        'mr': mr ? 1 : 0,
      });
  /// A save that did not work out. [source]: record | file_echo; [reason]:
  /// no_space | other (see [saveFailReason]). iOS does not send a full disk at
  /// all: an event under another reason would still tell of it (see [_log]).
  static void saveFail(String source, String reason) {
    if (reason == 'no_space' && defaultTargetPlatform == TargetPlatform.iOS) {
      return;
    }
    _log('save_fail', {'source': source, 'reason': reason});
  }

  /// The `save_fail` reason for a native code: `no_space` stays (Android), the
  /// rest is `other`.
  static String saveFailReason(String? code) => code == 'no_space' ? 'no_space' : 'other';

  /// [src]: pick | device | share | open; [result]: ok | cancel | unreadable |
  /// drm | no_space | denied; [ext]: file extension, 'unknown' when not known.
  static void mrImport(String src, String result, String ext) => _log(
      'mr_import', {'mr_src': src, 'mr_result': result, 'ext': ext});

  /// Once per echo session, the first time the MR is played.
  static void mrPlay(String output) => _log('mr_play', {'output': output});

  static void recordingPlay() => _log('recording_play', {});

  /// [from]: 'list' | 'post_record'; [result]: ShareResultStatus.name;
  /// [target]: app picked in the share sheet (see shareTarget).
  static void recordingShare(String from, String result, String target) => _log(
      'recording_share',
      {'share_from': from, 'share_result': result, 'share_target': target});
  /// "Add echo to a file" outcome. [result]: done | cancel | error |
  /// unreadable; [lenBucket]: see fileEchoLenBucket; [premium]: the render ran
  /// with the Premium length limit.
  static void fileEcho(String result, String lenBucket, bool premium) =>
      _log('file_echo', {
        'file_echo_result': result,
        'len_bucket': lenBucket,
        'premium': premium ? 1 : 0,
      });
  static void recordingRename() => _log('recording_rename', {});
  static void recordingDelete() => _log('recording_delete', {});
  static void adInterstitialShown() => _log('ad_interstitial_shown', {});

  /// [feature]: what the user wanted when the rewarded offer was shown.
  static void rewardedOffer(String feature) =>
      _log('rewarded_offer', {'feature': feature});
  static void rewardedShown() => _log('rewarded_shown', {});
  static void rewardedEarned() => _log('rewarded_earned', {});
  static void rewardedFail(String code) =>
      _log('rewarded_fail', {'error_code': code});

  /// [feature]: the locked feature that opened the Premium sheet.
  static void premiumGate(String feature) =>
      _log('premium_gate', {'feature': feature});

  static void iapShown() => _log('iap_shown', {});
  static void iapStart() => _log('iap_start', {});
  static void iapSuccess() => _log('iap_success', {});
  static void iapCancel() => _log('iap_cancel', {});
  static void iapFail(String code) => _log('iap_fail', {'error_code': code});

  /// [result]: 'restored' | 'none' | 'error'; [trigger]: 'button' | 'launch'.
  static void iapRestore(String result, String trigger) =>
      _log('iap_restore', {'restore_result': result, 'restore_trigger': trigger});

  /// requestReview() gives no feedback on whether the OS displayed the prompt.
  static void reviewPromptShown(String trigger) =>
      _log('review_prompt_shown', {'review_trigger': trigger});

  static void reminderScheduled() => _log('reminder_scheduled', {});
  static void reminderOpen() => _log('reminder_open', {});

  static void autotuneHold(int holdMs) =>
      _log('autotune_hold', {'hold_ms': holdMs});

  static String pitchScoreBucket(int score) => score < 50
      ? '0-49'
      : score < 70
          ? '50-69'
          : score < 85
              ? '70-84'
              : '85-100';

  /// [best]: this score is the new personal best.
  static void pitchScore(int score, {required bool best}) => _log('pitch_score',
      {'score_bucket': pitchScoreBucket(score), 'best': best ? 1 : 0});
}
