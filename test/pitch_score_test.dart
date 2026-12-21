import 'dart:math' as math;

import 'package:echomic/pitch.dart';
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

  test('wide vibrato (+-100 cents, 4-7 Hz) still forms held notes', () {
    for (final hz in [4.0, 5.0, 6.0, 7.0]) {
      final r = _sing(vibratoCents: 100, vibratoHz: hz);
      expect(r, isNotNull, reason: '$hz Hz');
      expect(r!.heldNotes, greaterThanOrEqualTo(12), reason: '$hz Hz');
    }
  });

  test('400 ms notes alternating by 2, 5 and 12 semitones all count as held',
      () {
    for (final jump in [2, 5, 12]) {
      final s = PitchScorer();
      // 50 notes of 8 frames (400 ms), no rests: 20 s voiced.
      for (var f = 0; f < 400; f++) {
        s.add(60.0 + ((f ~/ 8).isEven ? 0 : jump));
      }
      final r = s.result();
      expect(r, isNotNull, reason: 'jump $jump');
      expect(r!.heldNotes, 50, reason: 'jump $jump');
      expect(r.total, greaterThanOrEqualTo(95), reason: 'jump $jump');
    }
  });

  test('500 ms notes with vibrato and 2-semitone steps keep every note', () {
    final s = PitchScorer();
    for (var f = 0; f < 400; f++) {
      final note = 60.0 + 2 * ((f ~/ 10) % 2);
      s.add(note + 0.6 * math.sin(2 * math.pi * 6 * f * 0.05));
    }
    expect(s.result()!.heldNotes, 40);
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

  group('glides and chromatic runs are not held notes', () {
    // Ramps of 12 semitones with a 100 ms breath between, 35 s. Totals
    // before the step-aware start of 74029dc (a7aba47) for the same input:
    // 79 and 58; at 0.2 it found no held note at all (null), so the cap there
    // is simply "low".
    final cap = {0.05: 79, 0.1: 58, 0.2: 30, 0.3: 30};
    for (final e in cap.entries) {
      test('glide at ${e.key} st/frame scores no higher than before', () {
        final s = PitchScorer();
        var p = 60.0;
        for (var f = 0; f < 700; f++) {
          if (p > 72) {
            s.add(null);
            s.add(null);
            p = 60;
          } else {
            s.add(p);
            p += e.key;
          }
        }
        final r = s.result();
        expect(r == null || r.total <= e.value, isTrue,
            reason: 'total ${r?.total}, cap ${e.value}');
      });
    }

    test('a chromatic run at 150 ms per semitone is null or low', () {
      final s = PitchScorer();
      for (var f = 0; f < 600; f++) {
        s.add(60.0 + (f ~/ 3) % 24);
      }
      final r = s.result();
      expect(r == null || r.total <= 40, isTrue, reason: 'total ${r?.total}');
    });

    test('legato steps of 300-450 ms and 2-12 semitones still score', () {
      for (final frames in [6, 7, 9]) {
        for (final jump in [2, 5, 12]) {
          final s = PitchScorer();
          for (var f = 0; f < 480; f++) {
            s.add(60.0 + ((f ~/ frames).isEven ? 0 : jump));
          }
          final r = s.result();
          expect(r, isNotNull, reason: '$frames frames, jump $jump');
          expect(r!.total, greaterThanOrEqualTo(95),
              reason: '$frames frames, jump $jump');
        }
      }
    });
  });

  test('wide vibrato at random phase, through the smoother, stays scored', () {
    // The smoother (median of 3) turns +-250 cents at 4-6 Hz (4-5 frames per
    // cycle) into a +-1.7 semitone square wave that never passes its onset
    // check, so those never reach the scorer; the rest must all be scored.
    final rnd = math.Random(109);
    for (final c in [
      (100.0, [3.0, 3.5, 4.0, 5.0, 6.0, 6.5]),
      (250.0, [3.0, 3.5, 6.5]),
    ]) {
      for (final hz in c.$2) {
        for (var trial = 0; trial < 20; trial++) {
          final phase = rnd.nextDouble() * 2 * math.pi;
          final smoother = PitchSmoother();
          final s = PitchScorer();
          const melody = [60, 62, 64, 65, 67, 69, 71, 72];
          for (var f = 0; f < 800; f++) {
            final midi = melody[(f ~/ 40) % melody.length] +
                c.$1 / 100 * math.sin(2 * math.pi * hz * f * 0.05 + phase);
            s.add(smoother.add(440 * math.pow(2, (midi - 69) / 12).toDouble()));
          }
          expect(s.result(), isNotNull,
              reason: '+-${c.$1} cents, $hz Hz, phase $phase');
        }
      }
    }
  });

  test('a 160 s drone is split into bounded runs and still scores as held', () {
    final s = PitchScorer();
    for (var f = 0; f < 3200; f++) {
      s.add(60.0 + 0.2 * math.sin(f * 0.7));
    }
    final r = s.result()!;
    expect(r.heldNotes, 8); // 400-frame runs
    expect(r.total, greaterThanOrEqualTo(80));
  });
}
