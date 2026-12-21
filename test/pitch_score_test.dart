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
    // Ramps of 12 semitones with a 150 ms breath between, 35 s. 74029dc
    // scored them 95, 90 and 65 (0.05, 0.1, 0.2 st/frame) as if every
    // semitone passed through were a held note; the trend of a run now counts
    // against it. Measured: 19, 18, 17, 15, the same raw and through the
    // smoother.
    for (final v in [0.05, 0.1, 0.2, 0.3]) {
      test('glide at $v st/frame scores low, raw and through the smoother', () {
        for (final r in [scoreRaw(glide(v)), scoreSung(glide(v))]) {
          expect(r == null || r.total <= 30, isTrue,
              reason: 'total ${r?.total}');
        }
      });

      // A voice does not slide in a straight line. Measured over 4 seeds with
      // +-5 and +-10 cents of wobble: 19, 19, 17-18, 16-17 (c347183: 19-29,
      // 23-33, 17-20, 17-26).
      test('glide at $v st/frame with a wobble on it scores low', () {
        for (final j in [5.0, 10.0]) {
          final t = overSeeds((s) => glide(v, jitterCents: j, seed: s));
          expect(highest(t), lessThanOrEqualTo(30), reason: '+-$j cents: $t');
        }
      });
    }

    // The smoother's median of 3 turns vibrato or a heavy wobble on a slide
    // into plateaus. c347183 took the trend from a median of pairwise slopes
    // over each half of a run, which is 0 on plateaus, and scored these 42-96;
    // the least-squares slope sees through them. 20 seeds each, measured
    // 18-20 except where noted.
    for (final v in [0.05, 0.1, 0.2]) {
      test('glide at $v st/frame with vibrato on it scores low', () {
        for (final c in [30.0, 40.0, 60.0]) {
          for (final hz in [4.5, 5.5]) {
            final t = overSeeds(
                (s) => glide(v, vibratoCents: c, vibratoHz: hz, seed: s),
                seeds: kSeeds20);
            // 0.1 st/frame under +-60 c at 4.5 Hz leaves the smoother as
            // steps of a semitone, 450 ms each with a wide vibrato on them:
            // frame for frame a chromatic scale. 34..36..58 (c347183 76-85).
            final scale = v == 0.1 && c == 60 && hz == 4.5;
            expect(highest(t), lessThanOrEqualTo(scale ? 60 : 30),
                reason: '+-$c cents at $hz Hz: $t');
          }
        }
      });

      test('glide at $v st/frame with a heavy wobble on it scores low', () {
        for (final j in [15.0, 20.0, 25.0]) {
          final t = overSeeds((s) => glide(v, jitterCents: j, seed: s),
              seeds: kSeeds20);
          expect(highest(t), lessThanOrEqualTo(30), reason: 'sd $j cents: $t');
        }
        final both = overSeeds(
            (s) => glide(v, vibratoCents: 40, jitterCents: 15, seed: s),
            seeds: kSeeds20);
        expect(highest(both), lessThanOrEqualTo(30), reason: '$both');
      });

      test('siren at $v st/frame with vibrato or a wobble on it scores low',
          () {
        for (final c in [30.0, 50.0, 60.0]) {
          final t = overSeeds((s) => siren(v, vibratoCents: c, seed: s),
              seeds: kSeeds20);
          // At 0.1 st/frame and +-50 or +-60 c one seed in 20 reads 37-40:
          // the turn at the top, held up by the vibrato, counts as a note.
          expect(highest(t), lessThanOrEqualTo(v == 0.1 && c >= 50 ? 45 : 30),
              reason: '+-$c cents: $t');
        }
        final t = overSeeds((s) => siren(v, jitterCents: 20, seed: s),
            seeds: kSeeds20);
        expect(highest(t), lessThanOrEqualTo(30), reason: '$t');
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
        final r = scoreSung(chromatic(n)); // measured null at each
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
      // 74029dc 96-97, 1fb07b3 96-97, now 97-98.
      expect(lowest(overSeeds(plainSong)), greaterThanOrEqualTo(96));
    });

    test('a 100 cent scoop over the first 150 ms costs no more than before',
        () {
      // 74029dc 95-96, 1fb07b3 85-92, now 97-97.
      expect(lowest(overSeeds(scoop100)), greaterThanOrEqualTo(94));
    });

    test('a 150 cent scoop over 200 ms on 300-600 ms notes costs no more', () {
      // 74029dc 92-93, 1fb07b3 90-93, now 93-93.
      expect(lowest(overSeeds(scoop150Short)), greaterThanOrEqualTo(90));
    });

    test('+-100 cents at 5.5 Hz on 300-450 ms notes costs no more', () {
      // Less than two cycles a note. 74029dc 74-75, 1fb07b3 60-64, now 75-75.
      expect(lowest(overSeeds(wideVibratoShort)), greaterThanOrEqualTo(75));
    });

    test('a fall over the last 150-200 ms is not the note either', () {
      // 100 c over 150 ms on 300 ms-1.5 s notes, lowest of 20 seeds: 74029dc
      // 93, c347183 90, now 96. 150 c over 200 ms on 300-600 ms notes: 85,
      // 85, now 92.
      expect(lowest(overSeeds(fall100, seeds: kSeeds20)),
          greaterThanOrEqualTo(95));
      expect(lowest(overSeeds(fall150Short, seeds: kSeeds20)),
          greaterThanOrEqualTo(90));
    });

    test('a scoop and a fall on one 300-600 ms note cost no more than before',
        () {
      // 100 c each way over 150 ms leaves under 300 ms on the note, often
      // none of it: the smoother's median of 3 eats the frames between. Mean
      // of 20 seeds: 74029dc 63, 1fb07b3 38, c347183 50, now 51 (47-54).
      expect(lowest(overSeeds(scoopAndFall, seeds: kSeeds20)),
          greaterThanOrEqualTo(44));
    });

    test('notes of 300-550 ms pay nothing for drift', () {
      // Lowest of 20 seeds at +-0, 30 and 50 c of vibrato: 74029dc 100, 92,
      // 86, now 100, 94, 88.
      for (final (cents, floor) in [(0.0, 100), (30.0, 92), (50.0, 86)]) {
        final t = overSeeds((s) => shortNotes(s, vibratoCents: cents),
            seeds: kSeeds20);
        expect(lowest(t), greaterThanOrEqualTo(floor),
            reason: '+-$cents cents: $t');
      }
    });

    // A slow vibrato leaves a fraction of a cycle on a note this short, and
    // the smoother holds its last pitch for 2 frames past the end: together a
    // slope of up to twice the vibrato's amplitude over 300-600 ms. Accuracy,
    // lowest of 20 seeds, 1fb07b3 -> before this fix (b5cdfb4) -> now:
    // 4 Hz +-50 c, 6 frames 59 -> 0 -> 85; 4 Hz +-60 c, 11 frames 65 -> 6 -> 79;
    // 4.5 Hz +-50 c, 6 frames 52 -> 79 -> 86 (only the 4 Hz ones were charged).
    test(
        'notes of 300-550 ms with a slow vibrato score no lower than at 1fb07b3',
        () {
      for (final (hz, cents, lo, hi, floor) in [
        (4.0, 40.0, 6, 6, 68),
        (4.0, 50.0, 6, 6, 59),
        (4.0, 50.0, 6, 11, 61),
        (4.0, 60.0, 6, 6, 51),
        (4.0, 60.0, 10, 10, 65),
        (4.0, 60.0, 11, 11, 65),
        (4.5, 50.0, 6, 6, 52),
        (4.5, 50.0, 6, 11, 64),
        (4.5, 60.0, 6, 6, 42),
      ]) {
        final t = accuracyOverSeeds(
            (s) => shortNotes(s,
                vibratoCents: cents,
                vibratoHz: hz,
                minFrames: lo,
                maxFrames: hi),
            seeds: kSeeds20);
        expect(lowest(t), greaterThanOrEqualTo(floor),
            reason: '+-$cents cents at $hz Hz, $lo-$hi frames: $t');
      }
    });

    test('a slope of the same size between neighbours is still a glide', () {
      // The note above, but continuous with the next one: the runs are cut by
      // steps, not bounded by silence, so the trend still counts.
      final t = overSeeds(
          (s) => glide(0.2, vibratoCents: 50, vibratoHz: 4.0, seed: s),
          seeds: kSeeds20);
      expect(highest(t), lessThanOrEqualTo(30), reason: '$t');
    });

    test('the way people sing scores within 4 of what it did', () {
      // singer(), seeds 1-20, as 74029dc scored them. Now 87 86 88 89 88 92
      // 87 88 89 88 91 87 90 90 90 93 90 88 90 87.
      const before = [
        89, 87, 90, 87, 86, 91, 86, 88, 87, 87, //
        90, 88, 89, 85, 88, 92, 90, 89, 89, 87, //
      ];
      final now = overSeeds((s) => singer(seed: s), seeds: kSeeds20);
      for (var k = 0; k < before.length; k++) {
        expect(now[k], greaterThanOrEqualTo(before[k] - 4),
            reason: 'seed ${kSeeds20[k]}');
      }
    });
  });

  group('a long note may sag', () {
    // A straight line from sharp to flat through the note, 10 notes. An
    // absolute slack of 40 cents charged these as glides: c347183 scored 36,
    // 83, 81 and 34 (1fb07b3 51, 99, 99, 50; 74029dc 99). Now the slack
    // grows by 50 cents a second and they score 99-100.
    for (final (seconds, cents) in [(8.0, 40.0), (4.0, 25.0), (2.0, 25.0)]) {
      test('$seconds s notes sliding from +$cents to -$cents cents', () {
        for (final vibrato in [0.0, 30.0]) {
          final r = scoreSung(driftingNotes(
              seconds: seconds,
              fromCents: cents,
              toCents: -cents,
              vibratoCents: vibrato));
          expect(r?.total, greaterThanOrEqualTo(95),
              reason: '+-$vibrato cents of vibrato');
        }
      });
    }
  });

  group('two notes under 300 ms are not one held note', () {
    test('a melisma between the held notes does not cost them', () {
      // Seven 150 ms steps up the scale after every note. The steps a
      // semitone apart (E-F, B-C) stay inside one window of the mean and
      // c347183 counted each pair as a note 50 cents off: 92..94..97 over 20
      // seeds, now 97..98..98.
      expect(lowest(overSeeds(melisma, seeds: kSeeds20)),
          greaterThanOrEqualTo(96));
    });

    for (final frames in [3, 4, 5]) {
      test('$frames + $frames frames a semitone apart, scorer alone', () {
        final pairs = PitchScorer();
        final mixed = PitchScorer();
        for (var k = 0; k < 100; k++) {
          for (var i = 0; i < 2 * frames; i++) {
            pairs.add(i < frames ? 64.0 : 65.0);
            mixed.add(i < frames ? 64.0 : 65.0);
          }
          pairs.add(null);
          mixed.add(null);
          for (var i = 0; i < 8; i++) {
            mixed.add(60.0);
          }
          mixed.add(null);
        }
        expect(pairs.result(), isNull);
        final r = mixed.result()!;
        expect(r.heldNotes, 100);
        expect(r.total, 100);
        expect(r.high.display, contains('C4'));
      });
    }
  });

  group('someone off pitch is told by how much', () {
    // Accuracy is 100 - 2 x cents off. The smaller of two estimates of where
    // a note sits leant towards the grid: c347183 read someone 30 cents flat
    // as 40-43, now 39-40.
    for (final off in [10.0, 20.0, 30.0, 40.0]) {
      test('${off.round()} cents flat', () {
        final plain = accuracyOverSeeds((s) => song(seed: s, offsetCents: -off),
            seeds: kSeeds20);
        for (final a in plain) {
          expect(a, closeTo(100 - 2 * off, 2), reason: '$plain');
        }
        // With scoops, falls, a wobble and 10 cents of spread from note to
        // note: medians 77, 59, 40, 23.
        final people = accuracyOverSeeds(
            (s) => singer(seed: s, offsetCents: -off),
            seeds: kSeeds20);
        expect(middle(people), closeTo(100 - 2 * off, 4), reason: '$people');
      });
    }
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
        // 4.0 Hz is 5 frames a cycle: at half the phases the median of 3
        // leaves 3 frames at +31 c and 2 at -81 c, and the note reads 25 c
        // off. Lowest 60 (c347183 83, from the luckier of its two estimates).
        3.0: (62, 92), 3.5: (71, 96), 4.0: (50, 91), 4.5: (75, 100),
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
      // lowest/median: +-50 c 74029dc 51/98, 1fb07b3 51/95, now 95/100;
      // +-100 c 74029dc 31/90, 1fb07b3 31/64, now 90/100.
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

    test(
        '+-200 and +-250 cents are scored wherever the smoother lets a note '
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
