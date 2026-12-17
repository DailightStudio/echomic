import 'dart:math' as math;

import 'package:echomic/pitch.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('noteFromHz', () {
    test('440 Hz is A4 / 라 with 0 cents', () {
      final n = noteFromHz(440)!;
      expect(n.midi, 69);
      expect(n.letter, 'A');
      expect(n.korean, '라');
      expect(n.octave, 4);
      expect(n.cents.abs(), lessThan(1e-9));
      expect(n.display, '라 · A4');
    });

    test('C4 and C#4', () {
      final c = noteFromHz(261.63)!;
      expect([c.midi, c.letter, c.korean, c.octave], [60, 'C', '도', 4]);
      expect(c.cents.abs(), lessThan(1));
      final cs = noteFromHz(277.18)!;
      expect([cs.letter, cs.korean, cs.octave], ['C#', '도#', 4]);
    });

    test('452 Hz is A4 about +46 cents', () {
      final n = noteFromHz(452)!;
      expect(n.letter, 'A');
      expect(n.cents, closeTo(46.4, 0.5));
    });

    test('all 12 names step 도레미파솔라시', () {
      const base = 261.6256;
      final names = [
        for (var i = 0; i < 12; i++)
          noteFromHz(base * math.pow(2, i / 12))!.korean,
      ];
      expect(names,
          ['도', '도#', '레', '레#', '미', '파', '파#', '솔', '솔#', '라', '라#', '시']);
    });

    test('out of range or invalid is null', () {
      for (final hz in [0.0, double.nan, -1.0, 30.0, 5000.0, double.infinity]) {
        expect(noteFromHz(hz), isNull, reason: '$hz');
      }
    });
  });

  group('PitchSmoother', () {
    test('single voiced frame is hidden, second shows value', () {
      final s = PitchSmoother();
      expect(s.add(440), isNull);
      expect(s.add(440), closeTo(69, 1e-9));
    });

    test('octave spike inside steady run is rejected by median', () {
      final s = PitchSmoother();
      for (var i = 0; i < 4; i++) {
        s.add(440);
      }
      expect(s.add(880), closeTo(69, 1e-9));
      expect(s.add(440), closeTo(69, 1e-9));
    });

    test('holds 2 unvoiced frames, 3rd returns null', () {
      final s = PitchSmoother();
      s.add(440);
      s.add(440);
      expect(s.add(0), closeTo(69, 1e-9));
      expect(s.add(0), closeTo(69, 1e-9));
      expect(s.add(0), isNull);
      // After a full drop the onset debounce applies again.
      expect(s.add(440), isNull);
      expect(s.add(440), closeTo(69, 1e-9));
    });

    test('reset clears state', () {
      final s = PitchSmoother()
        ..add(440)
        ..add(440)
        ..reset();
      expect(s.add(440), isNull);
    });
  });

  group('PitchHistory', () {
    test('keeps order before wrapping', () {
      final h = PitchHistory(4)
        ..add(1)
        ..add(null)
        ..add(3);
      expect(h.values, [1, null, 3]);
    });

    test('wraps at capacity keeping oldest->newest', () {
      final h = PitchHistory(3);
      for (var i = 1; i <= 5; i++) {
        h.add(i.toDouble());
      }
      expect(h.length, 3);
      expect(h.values, [3, 4, 5]);
    });

    test('default capacity is 100 and clear empties', () {
      final h = PitchHistory();
      for (var i = 0; i < 250; i++) {
        h.add(i.toDouble());
      }
      expect(h.values.length, 100);
      expect(h.values.first, 150);
      expect(h.values.last, 249);
      h.clear();
      expect(h.values, isEmpty);
    });
  });
}
