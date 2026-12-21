import 'dart:math' as math;

import 'package:echomic/pitch_score.dart';
import 'package:flutter_test/flutter_test.dart';

/// 12 notes of 2 s (40 frames) each, repeated until [seconds] of singing.
PitchScore? _sing({
  double offsetCents = 0,
  double vibratoCents = 0,
  double vibratoHz = 5,
  double seconds = 30,
  double? Function(int frame)? override,
}) {
  final s = PitchScorer();
  const melody = [60, 62, 64, 65, 67, 69, 71, 72, 71, 69, 67, 65];
  final frames = (seconds * 20).round();
  for (var f = 0; f < frames; f++) {
    final note = melody[(f ~/ 40) % melody.length];
    final vib = vibratoCents * math.sin(2 * math.pi * vibratoHz * f * 0.05);
    s.add(override != null ? override(f) : note + (offsetCents + vib) / 100);
  }
  return s.result();
}

void main() {
  test('perfectly tuned melody scores >= 95 with range and time', () {
    final r = _sing()!;
    expect(r.total, greaterThanOrEqualTo(95));
    expect(r.low.display, contains('C4'));
    expect(r.high.display, contains('C5'));
    expect(r.voicedSeconds, closeTo(30, 0.01));
  });

  test('melody 40 cents off scores <= 40', () {
    expect(_sing(offsetCents: 40)!.total, lessThanOrEqualTo(40));
  });

  test('vibrato costs at most 10 points versus straight', () {
    final straight = _sing()!.total;
    final vib = _sing(vibratoCents: 25)!.total;
    expect(straight - vib, lessThanOrEqualTo(10));
  });

  test('wide vibrato (+-60 and +-80 cents at 6 Hz) still forms held notes', () {
    final straight = _sing()!;
    for (final width in [60.0, 80.0]) {
      final r = _sing(vibratoCents: width, vibratoHz: 6);
      expect(r, isNotNull, reason: 'vibrato +-$width');
      expect(r!.heldNotes, greaterThanOrEqualTo(12));
      expect(r.low.display, contains('C4'));
      expect(r.high.display, contains('C5'));
      // The centre of the swing is on pitch; only steadiness pays for it.
      expect(r.accuracy, greaterThanOrEqualTo(straight.accuracy - 5));
    }
  });

  test('a step to the next semitone still ends the note', () {
    final s = PitchScorer();
    // 16 notes, each a semitone above the last, 1.5 s long, no rests.
    for (var f = 0; f < 16 * 30; f++) {
      s.add(60.0 + f ~/ 30);
    }
    expect(s.result()!.heldNotes, 16);
  });

  test('silence, too short and too few notes return null', () {
    expect(_sing(override: (_) => null), isNull);
    expect(_sing(seconds: 10), isNull);
    // 60 s voiced, but only 250 ms blips: nothing is held.
    expect(
        _sing(
            override: (f) => (f ~/ 5).isEven ? 60.0 + (f ~/ 5) % 12 : null,
            seconds: 60),
        isNull);
  });

  test('notes shorter than 300 ms are not held notes', () {
    final s = PitchScorer();
    for (var i = 0; i < 400; i++) {
      s.add(i % 6 < 5 ? 60.0 + (i ~/ 6) % 12 : null); // 250 ms runs
    }
    expect(s.result(), isNull);
  });

  test('reset clears the session', () {
    final s = PitchScorer();
    for (var f = 0; f < 600; f++) {
      s.add(60.0 + (f ~/ 40) % 12);
    }
    expect(s.result(), isNotNull);
    s.reset();
    expect(s.result(), isNull);
  });
}
