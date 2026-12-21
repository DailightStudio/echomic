import 'package:echomic/analytics.dart';
import 'package:echomic/audio_engine.dart';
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
}