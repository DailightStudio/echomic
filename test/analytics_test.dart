import 'dart:io';

import 'package:echomic/analytics.dart';
import 'package:echomic/audio_engine.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Analytics.durationBucket', () {
    test('invalid for null and negative', () {
      expect(Analytics.durationBucket(null), 'invalid');
      expect(Analytics.durationBucket(const Duration(seconds: -1)), 'invalid');
    });

    test('boundaries', () {
      String b(int s) => Analytics.durationBucket(Duration(seconds: s));
      expect(b(0), '<30s');
      expect(b(29), '<30s');
      expect(b(30), '30s-2m');
      expect(b(119), '30s-2m');
      expect(b(120), '2-5m');
      expect(b(299), '2-5m');
      expect(b(300), '5-15m');
      expect(b(899), '5-15m');
      expect(b(900), '15m+');
    });
  });

  group('Analytics.echoStart', () {
    tearDown(() {
      Analytics.logTap = null;
      Analytics.propTap = null;
    });

    test('sets last_output user property and still logs echo_start', () {
      final events = <String>[];
      final props = <String, String>{};
      Analytics.logTap = (name, params) => events.add(name);
      Analytics.propTap = (name, value) => props[name] = value;
      Analytics.echoStart(AudioOutput.speaker, true);
      expect(props['last_output'], 'speaker');
      expect(events, contains('echo_start'));
    });

    test('routeSettled moves last_output without logging an event', () {
      final events = <String>[];
      final props = <String, String>{};
      Analytics.logTap = (name, params) => events.add(name);
      Analytics.propTap = (name, value) => props[name] = value;
      Analytics.echoStart(AudioOutput.wired, false);
      Analytics.routeSettled(AudioOutput.speaker);
      expect(props['last_output'], 'speaker');
      expect(events, ['echo_start']);
    });
  });

  group('bluetooth monitor parameters', () {
    Map<String, Object> params = {};
    setUp(() => Analytics.logTap = (_, p) => params = p);
    tearDown(() => Analytics.logTap = null);

    test('echo_latency has the raw readings and the switch on bluetooth', () {
      Analytics.echoLatency(AudioOutput.bluetooth, false, 188.6,
          outMs: 160.4, btMonitor: true);
      expect(params['lat_ms'], 189);
      expect(params['out_ms'], 160);
      expect(params['bt_monitor'], 'on');
      expect(params['latency_bucket'], '100-200');
    });

    test('echo_latency drops unusable readings and other routes', () {
      Analytics.echoLatency(AudioOutput.bluetooth, false, double.nan);
      for (final key in ['lat_ms', 'out_ms', 'bt_monitor']) {
        expect(params.containsKey(key), isFalse, reason: key);
      }
      Analytics.echoLatency(AudioOutput.wired, false, 30,
          outMs: 10, btDelayMeasured: true);
      for (final key in ['lat_ms', 'out_ms', 'bt_monitor', 'lat_src']) {
        expect(params.containsKey(key), isFalse, reason: key);
      }
    });

    test('echo_latency says where the bluetooth latency came from', () {
      Analytics.echoLatency(AudioOutput.bluetooth, false, 190);
      expect(params['lat_src'], 'reported');
      Analytics.echoLatency(AudioOutput.bluetooth, false, 250,
          btDelayMeasured: true);
      expect(params['lat_src'], 'measured');
    });

    test('echo_latency has the monitor report on bluetooth only', () {
      void log(AudioOutput output) => Analytics.echoLatency(output, false, 190,
          btState: BtMonitorState.missing, btMisses: 7, btProbe: 'failed');
      log(AudioOutput.bluetooth);
      expect(params['bt_state'], 'missing');
      expect(params['bt_misses'], 7);
      expect(params['bt_probe'], 'failed');
      log(AudioOutput.wired);
      for (final key in ['bt_state', 'bt_misses', 'bt_probe']) {
        expect(params.containsKey(key), isFalse, reason: key);
      }
      // A platform that reports none of it (Android).
      Analytics.echoLatency(AudioOutput.bluetooth, false, 190);
      for (final key in ['bt_state', 'bt_misses', 'bt_probe']) {
        expect(params.containsKey(key), isFalse, reason: key);
      }
    });

    test('bt_delay_measure has the readings on ok only', () {
      Analytics.btDelayMeasure('ok', measuredMs: 251.6, extraMs: -10.4);
      expect(params, {'result': 'ok', 'measured_ms': 252, 'extra_ms': -10});
      Analytics.btDelayMeasure('notHeard', measuredMs: -1, extraMs: -1);
      expect(params, {'result': 'notHeard'});
    });

    test('echo_stop has bt_monitor only when it is passed', () {
      void stop(bool? btMonitor) => Analytics.echoStop(
          'user', null, AudioOutput.bluetooth, false,
          freqShift: true, btMonitor: btMonitor);
      stop(false);
      expect(params['bt_monitor'], 'off');
      stop(true);
      expect(params['bt_monitor'], 'on');
      stop(null);
      expect(params.containsKey('bt_monitor'), isFalse);
    });
  });

  // Apple's E174.1 (ios/Runner/PrivacyInfo.xcprivacy): disk space, and what is
  // derived from it, does not leave an iPhone.
  group('a full disk', () {
    final sent = <String, Object?>{};
    setUp(() {
      sent.clear();
      Analytics.logTap = (name, p) => sent['$name ${p['source'] ?? ''}'.trim()] =
          p['reason'] ?? p['mr_result'];
    });
    tearDown(() {
      Analytics.logTap = null;
      debugDefaultTargetPlatformOverride = null;
    });

    void logEveryPath() {
      Analytics.saveFail('record', 'no_space');
      Analytics.saveFail('file_echo', Analytics.saveFailReason('no_space'));
      Analytics.recordStop('no_space', 3000);
      Analytics.mrImport('pick', 'no_space', 'unknown');
    }

    test('is not a save_fail on iOS, and generic in the other events', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      logEveryPath();
      expect(sent, {
        'record_stop': 'error',
        'mr_import': 'unreadable',
      });
    });

    test('a save that failed otherwise is still sent from iOS', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      Analytics.saveFail('record', Analytics.saveFailReason('error'));
      expect(sent, {'save_fail record': 'other'});
    });

    test('is still named on Android', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      logEveryPath();
      expect(sent.values, everyElement('no_space'));
      expect(sent, hasLength(4));
    });
  });

  test('the privacy manifest gives both file timestamp reasons', () {
    final manifest =
        File('ios/Runner/PrivacyInfo.xcprivacy').readAsStringSync();
    final entry = RegExp(r'CategoryFileTimestamp</string>.*?</array>',
            dotAll: true)
        .firstMatch(manifest)![0]!;
    expect(entry, contains('<string>C617.1</string>'));
    expect(entry, contains('<string>DDA9.1</string>'));
  });

  group('Analytics.saveFail', () {
    tearDown(() => Analytics.logTap = null);

    test('reason is no_space only for the no_space code', () {
      expect(Analytics.saveFailReason('no_space'), 'no_space');
      expect(Analytics.saveFailReason('write_failed'), 'other');
      expect(Analytics.saveFailReason('error'), 'other');
      expect(Analytics.saveFailReason(null), 'other');
    });

    test('logs save_fail with source and reason', () {
      String? name;
      Map<String, Object>? params;
      Analytics.logTap = (n, p) {
        name = n;
        params = p;
      };
      Analytics.saveFail('file_echo', 'no_space');
      expect(name, 'save_fail');
      expect(params, {'source': 'file_echo', 'reason': 'no_space'});
    });
  });
}
