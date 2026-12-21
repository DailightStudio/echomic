import 'package:echomic/audio_engine.dart';
import 'package:echomic/latency.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('usable rejects null, NaN, zero, negative and absurd readings', () {
    for (final bad in [
      null,
      double.nan,
      double.infinity,
      0.0,
      0.5,
      -1.0,
      2001.0
    ]) {
      expect(LatencyMemory.usable(bad), isFalse, reason: '$bad');
    }
    expect(LatencyMemory.usable(1), isTrue);
    expect(LatencyMemory.usable(2000), isTrue);
  });

  test('the label grades the delay: under 60 fast, under 120 ok, else slow',
      () {
    final m = LatencyMemory();
    expect(m.label(AudioOutput.wired, 59), '지연 약 59ms · 빠름');
    expect(m.label(AudioOutput.wired, 60), '지연 약 60ms · 보통');
    expect(m.label(AudioOutput.wired, 119), '지연 약 119ms · 보통');
    expect(m.label(AudioOutput.bluetooth, 120), '지연 약 120ms · 느림');
    expect(m.label(AudioOutput.bluetooth, 240), '지연 약 240ms · 느림');
  });

  test('label prefers the live reading, falls back to the remembered one',
      () async {
    final m = LatencyMemory();
    expect(m.label(AudioOutput.wired, null), isNull);
    expect(m.label(AudioOutput.wired, 41.6), '지연 약 42ms · 빠름');
    expect(await m.record(AudioOutput.wired, 41.6), isTrue);
    expect(m.label(AudioOutput.wired, null), '지연 약 42ms · 빠름');
    expect(m.label(AudioOutput.wired, double.nan), '지연 약 42ms · 빠름');
    expect(m.label(AudioOutput.bluetooth, null), isNull);
    expect(m.label(AudioOutput.wired, 55), '지연 약 55ms · 빠름');
  });

  test('record skips unusable and repeated values, one value per output',
      () async {
    final m = LatencyMemory();
    expect(await m.record(AudioOutput.speaker, null), isFalse);
    expect(await m.record(AudioOutput.speaker, -3), isFalse);
    expect(await m.record(AudioOutput.speaker, 60.2), isTrue);
    expect(await m.record(AudioOutput.speaker, 60.4), isFalse);
    expect(await m.record(AudioOutput.bluetooth, 210), isTrue);
    expect(m.of(AudioOutput.speaker), 60);
    expect(m.of(AudioOutput.bluetooth), 210);
  });

  test('load restores what record stored and drops corrupt values', () async {
    SharedPreferences.setMockInitialValues({
      'latencyMs.wired': 35,
      'latencyMs.bluetooth': 99999,
      'latencyMs.other': -4,
    });
    final m = LatencyMemory();
    await m.load();
    expect(m.of(AudioOutput.wired), 35);
    expect(m.of(AudioOutput.bluetooth), isNull);
    expect(m.of(AudioOutput.other), isNull);

    final first = LatencyMemory();
    await first.record(AudioOutput.speaker, 77);
    final second = LatencyMemory();
    await second.load();
    expect(second.of(AudioOutput.speaker), 77);
  });

  test('speaker raw and speaker AEC are separate entries', () async {
    final m = LatencyMemory();
    expect(await m.record(AudioOutput.speaker, 45), isTrue);
    expect(await m.record(AudioOutput.speaker, 95, aec: true), isTrue);
    expect(m.of(AudioOutput.speaker), 45);
    expect(m.of(AudioOutput.speaker, aec: true), 95);
    expect(m.label(AudioOutput.speaker, null, aec: true), '지연 약 95ms · 보통');
    expect(m.label(AudioOutput.wired, null, aec: true), isNull);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('latencyMs.speaker'), 45);
    expect(prefs.getInt('latencyMs.speaker.aec'), 95);
    final again = LatencyMemory();
    await again.load();
    expect(again.of(AudioOutput.speaker, aec: true), 95);
    expect(again.of(AudioOutput.speaker), 45);
  });
}
