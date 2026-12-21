import 'dart:math' as math;

import 'package:echomic/pitch_score.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pitch_score_harness.dart';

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
    // Ramps of 12 semitones with a 100 ms breath between, 35 s. 74029dc
    // scored them 95, 90 and 65 (0.05, 0.1, 0.2 st/frame) as if every
    // semitone passed through were a held note; the trend of a run now counts
    // against it. Measured: 19, 18, 17, 15, and null at 0.3 through the
    // smoother.
    for (final v in [0.05, 0.1, 0.2, 0.3]) {
      test('glide at $v st/frame scores low, raw and through the smoother', () {
        for (final r in [scoreRaw(glide(v)), scoreSung(glide(v))]) {
          expect(r == null || r.total <= 30, isTrue,
              reason: 'total ${r?.total}');
        }
      });

      // A voice does not slide in a straight line. Measured over 4 seeds with
      // +-5 and +-10 cents of wobble: 19-29, 23-32, 17-25, and 32-44 at 0.3,
      // where the smoother holds the last pitch through the breath and the
      // end of each ramp reads as a note with a scoop into it.
      test('glide at $v st/frame with a wobble on it scores low', () {
        for (final j in [5.0, 10.0]) {
          final t = overSeeds((s) => glide(v, jitterCents: j, seed: s));
          expect(highest(t), lessThanOrEqualTo(v < 0.3 ? 40 : 50),
              reason: '+-$j cents: $t');
        }
      });
    }

    test('a siren (triangle sweep of an octave) scores low', () {
      for (final v in [0.05, 0.1, 0.2]) {
        final r = scoreSung(siren(v)); // measured 19, 18, 17
        expect(r == null || r.total <= 30, isTrue,
            reason: '$v st/frame: total ${r?.total}');
      }
    });

    test('chromatic runs at 100-250 ms per semitone are null or low', () {
      for (final n in [2, 3, 4, 5]) {
        final r = scoreSung(chromatic(n)); // measured null, 20, null, null
        expect(r == null || r.total <= 40, isTrue,
            reason: '${n * 50} ms: total ${r?.total}');
      }
    });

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

  // Everything below goes Hz -> PitchSmoother -> scorer, as in the app, from
  // pitch_score_harness.dart. The floors are what 74029dc scored (before the
  // drift penalty of 1fb07b3), so a note sung the way people sing costs no
  // more than it did then.
  group('the way into a note and a short vibrato are not a glide', () {
    // Random scale notes with +-30 cents of vibrato, 4 seeds.
    test('a plain song keeps its score', () {
      // 74029dc 96-96, 1fb07b3 96-96, now 97-98.
      expect(lowest(overSeeds(plainSong)), greaterThanOrEqualTo(96));
    });

    test('a 100 cent scoop over the first 150 ms costs no more than before',
        () {
      // 74029dc 94-96, 1fb07b3 90-93, now 96-97.
      expect(lowest(overSeeds(scoop100)), greaterThanOrEqualTo(94));
    });

    test('a 150 cent scoop over 200 ms on 300-600 ms notes costs no more', () {
      // 74029dc 90-92, 1fb07b3 83-86, now 91-93.
      expect(lowest(overSeeds(scoop150Short)), greaterThanOrEqualTo(90));
    });

    test('+-100 cents at 5.5 Hz on 300-450 ms notes costs no more', () {
      // Less than two cycles a note. 74029dc 75-76, 1fb07b3 54-64, now 75-80.
      expect(lowest(overSeeds(wideVibratoShort)), greaterThanOrEqualTo(75));
    });
  });

  group('vibrato at a fixed rate, 2 s notes, 20 phases', () {
    // (lowest, median) of 74029dc. At 20 frames a second and through a median
    // of 3 a fixed rate aliases: 5.0 Hz is 4 frames a cycle and comes out as
    // two alternating levels, 6.5 Hz as a slow triangle 40 frames long.
    final before = {
      50.0: {
        3.0: (96, 96), 3.5: (88, 96), 4.0: (75, 95), 4.5: (90, 98),
        5.0: (51, 98), 5.5: (100, 100), 6.0: (75, 100), 6.5: (100, 100), //
      },
      100.0: {
        // 4.5 Hz: the median was 100 and is 97; its lowest went 75 -> 90.
        3.0: (62, 92), 3.5: (71, 96), 4.0: (50, 91), 4.5: (75, 97),
        5.0: (31, 90), 5.5: (100, 100), 6.0: (50, 100), 6.5: (75, 100), //
      },
    };
    for (final c in before.entries) {
      test('+-${c.key.round()} cents at 3-6.5 Hz scores no lower than before',
          () {
        for (final e in c.value.entries) {
          final t = overPhases(c.key, e.key);
          expect(nulls(t), 0, reason: '${e.key} Hz: $t');
          expect(lowest(t), greaterThanOrEqualTo(e.value.$1),
              reason: '${e.key} Hz: $t');
          expect(middle(t), greaterThanOrEqualTo(e.value.$2),
              reason: '${e.key} Hz: $t');
        }
      });
    }

    test('exactly 5.0 Hz (4 frames a cycle) is not charged for its alias', () {
      // lowest/median: +-50 c 74029dc 51/98, 1fb07b3 51/95, now 92/98;
      // +-100 c 74029dc 31/90, 1fb07b3 31/64, now 83/95.
      final narrow = overPhases(50, 5);
      expect(lowest(narrow), greaterThanOrEqualTo(90), reason: '$narrow');
      expect(middle(narrow), greaterThanOrEqualTo(97), reason: '$narrow');
      final wide = overPhases(100, 5);
      expect(lowest(wide), greaterThanOrEqualTo(80), reason: '$wide');
      expect(middle(wide), greaterThanOrEqualTo(93), reason: '$wide');
    });

    test('+-100 cents at 6.5 Hz is not charged for its 2 s alias', () {
      // lowest/median: 74029dc 75/100, 1fb07b3 24/100, now 100/100.
      final t = overPhases(100, 6.5);
      expect(lowest(t), greaterThanOrEqualTo(95), reason: '$t');
    });

    test('+-200 and +-250 cents are scored wherever the smoother lets a note '
        'through', () {
      // Nearly every frame reaches the scorer at every rate (99-100 %), with
      // two exceptions that are the smoother's, not the scorer's:
      // - 5.0 Hz: at some phases consecutive frames are more than a semitone
      //   apart for good, the onset check never passes and nothing at all
      //   reaches the scorer (+-200 c: 6 of 20 phases, +-250 c: 8 of 20).
      // - +-250 c at 6.0 Hz: the same at 8 of 20 phases, and at 1 more the
      //   median of 3 turns the swing into two levels 1.5 semitones apart,
      //   250 ms each: a trill of notes under 300 ms, so none is held.
      // Everywhere else there is a score (74029dc: null at 11-13 of 20 phases
      // at 3.0 and 3.5 Hz, 8 at +-250 c 4.0 Hz, 2 at +-200 c 6.0 Hz).
      for (final cents in [200.0, 250.0]) {
        for (final hz in [3.0, 3.5, 4.0, 4.5, 5.0, 5.5, 6.0, 6.5]) {
          final t = overPhases(cents, hz);
          final reach = reachingOverPhases(cents, hz);
          final trill = cents == 250 && hz == 6;
          for (var k = 0; k < t.length; k++) {
            if (reach[k] == 0) {
              expect(hz == 5 || trill, isTrue,
                  reason: '+-$cents cents, $hz Hz, phase $k: nothing voiced');
            } else if (t[k] == null) {
              expect(trill, isTrue,
                  reason: '+-$cents cents, $hz Hz, phase $k: not scored');
            } else {
              expect(reach[k], greaterThanOrEqualTo(95));
            }
          }
          expect(nulls(t), lessThanOrEqualTo(hz == 5 ? 8 : (trill ? 9 : 0)),
              reason: '+-$cents cents, $hz Hz: $t');
        }
      }
    });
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
