// Reproducible measurements of PitchScorer: synthetic singing as Hz, through
// PitchSmoother, into the scorer. Everything is seeded or evenly stepped, so a
// number printed here is the same on every run.
//
// pitch_score_test.dart asserts thresholds on the key cases. To see all of
// them: `dart test/pitch_score_harness.dart`. To compare with another
// revision, swap the scorer and rerun:
// `git show <rev>:lib/pitch_score.dart > lib/pitch_score.dart`.
import 'dart:math' as math;

import 'package:echomic/pitch.dart';
import 'package:echomic/pitch_score.dart';

const List<int> kScale = [60, 62, 64, 65, 67, 69, 71, 72];

double hzOf(double midi) => 440 * math.pow(2, (midi - 69) / 12).toDouble();

/// Scores fractional MIDI frames (null = breath) the way the app does.
PitchScore? scoreSung(Iterable<double?> frames) {
  final smoother = PitchSmoother();
  final scorer = PitchScorer();
  for (final m in frames) {
    scorer.add(smoother.add(m == null ? 0 : hzOf(m)));
  }
  return scorer.result();
}

/// Percent of [frames] the smoother passes on to the scorer as voiced.
int reaching(Iterable<double?> frames) {
  final smoother = PitchSmoother();
  var all = 0, voiced = 0;
  for (final m in frames) {
    all++;
    if (smoother.add(m == null ? 0 : hzOf(m)) != null) voiced++;
  }
  return (100 * voiced / all).round();
}

/// Scores frames that are already smoothed (the scorer alone).
PitchScore? scoreRaw(Iterable<double?> frames) {
  final scorer = PitchScorer();
  frames.forEach(scorer.add);
  return scorer.result();
}

/// Random notes of the C major scale, each [minFrames]..[maxFrames] long with
/// vibrato at a random phase and [rest] frames of breath after it. A scoop
/// starts the note [scoopCents] flat and reaches it after [scoopFrames].
List<double?> song({
  required int seed,
  int minFrames = 6,
  int maxFrames = 30,
  double vibratoCents = 30,
  double vibratoHz = 5.5,
  double scoopCents = 0,
  int scoopFrames = 0,
  int rest = 2,
  int frames = 1600,
}) {
  final rnd = math.Random(seed);
  final out = <double?>[];
  while (out.length < frames) {
    final note = kScale[rnd.nextInt(kScale.length)];
    final len = minFrames + rnd.nextInt(maxFrames - minFrames + 1);
    final phase = rnd.nextDouble() * 2 * math.pi;
    for (var i = 0; i < len; i++) {
      final scoop =
          i < scoopFrames ? -scoopCents * (1 - i / scoopFrames) : 0.0;
      final vib = vibratoCents *
          math.sin(2 * math.pi * vibratoHz * i * 0.05 + phase);
      out.add(note + (scoop + vib) / 100);
    }
    for (var i = 0; i < rest; i++) {
      out.add(null);
    }
  }
  return out;
}

/// The scale in 2 s notes, legato, with one vibrato running through it.
List<double?> heldScale({
  required double vibratoCents,
  required double vibratoHz,
  double phase = 0,
  int frames = 800,
}) =>
    [
      for (var f = 0; f < frames; f++)
        kScale[(f ~/ 40) % kScale.length] +
            vibratoCents /
                100 *
                math.sin(2 * math.pi * vibratoHz * f * 0.05 + phase),
    ];

/// Ramps of 12 semitones at [stPerFrame], a 100 ms breath between. A real
/// voice does not slide in a straight line: [jitterCents] is the standard
/// deviation of the wobble added to each frame.
List<double?> glide(double stPerFrame,
    {int frames = 700, double jitterCents = 0, int seed = 1}) {
  final rnd = math.Random(seed);
  final out = <double?>[];
  var p = 60.0;
  while (out.length < frames) {
    if (p > 72) {
      out
        ..add(null)
        ..add(null);
      p = 60;
    } else {
      out.add(p + jitterCents / 100 * _gauss(rnd));
      p += stPerFrame;
    }
  }
  return out;
}

double _gauss(math.Random rnd) =>
    math.sqrt(-2 * math.log(1 - rnd.nextDouble())) *
    math.cos(2 * math.pi * rnd.nextDouble());

/// A siren: a triangle sweep over [semitones], [stPerFrame] each way.
List<double?> siren(double stPerFrame,
    {double semitones = 12, int frames = 800}) {
  final period = 2 * semitones / stPerFrame;
  return [
    for (var f = 0; f < frames; f++)
      60 + semitones * (1 - (2 * ((f % period) / period) - 1).abs()),
  ];
}

/// A chromatic run, [framesPerNote] per semitone, two octaves up and again.
List<double?> chromatic(int framesPerNote, {int frames = 600}) =>
    [for (var f = 0; f < frames; f++) 60.0 + (f ~/ framesPerNote) % 24];

/// Totals of [make] over [seeds]; null when a seed is not scored.
List<int?> overSeeds(List<double?> Function(int seed) make,
        {List<int> seeds = const [1, 2, 3, 4]}) =>
    [for (final s in seeds) scoreSung(make(s))?.total];

/// Totals of [heldScale] at [phases] evenly spaced vibrato phases.
List<int?> overPhases(double vibratoCents, double vibratoHz,
        {int phases = 20}) =>
    [
      for (var k = 0; k < phases; k++)
        scoreSung(heldScale(
                vibratoCents: vibratoCents,
                vibratoHz: vibratoHz,
                phase: 2 * math.pi * k / phases))
            ?.total,
    ];

/// [reaching] of [heldScale] at the same phases as [overPhases].
List<int> reachingOverPhases(double vibratoCents, double vibratoHz,
        {int phases = 20}) =>
    [
      for (var k = 0; k < phases; k++)
        reaching(heldScale(
            vibratoCents: vibratoCents,
            vibratoHz: vibratoHz,
            phase: 2 * math.pi * k / phases)),
    ];

int nulls(List<int?> totals) => totals.where((t) => t == null).length;

/// Lowest total; a run that was not scored counts as 0.
int lowest(List<int?> totals) => totals.map((t) => t ?? 0).reduce(math.min);

int highest(List<int?> totals) => totals.map((t) => t ?? 0).reduce(math.max);

int middle(List<int?> totals) {
  final s = totals.map((t) => t ?? 0).toList()..sort();
  return s[s.length ~/ 2];
}

// The cases of the 1fb07b3 re-review.
List<double?> scoop100(int seed) =>
    song(seed: seed, scoopCents: 100, scoopFrames: 3);
List<double?> scoop150Short(int seed) =>
    song(seed: seed, maxFrames: 12, scoopCents: 150, scoopFrames: 4);
List<double?> wideVibratoShort(int seed) =>
    song(seed: seed, maxFrames: 9, vibratoCents: 100);
List<double?> plainSong(int seed) => song(seed: seed);

String _range(List<int?> t) =>
    '${lowest(t)}-${highest(t)}${nulls(t) > 0 ? ' (${nulls(t)} null)' : ''}';
String _spread(List<int?> t) =>
    'min ${lowest(t)} median ${middle(t)} null ${nulls(t)}/${t.length}';

void main() {
  void row(String name, Object? value) =>
      // ignore: avoid_print
      print('${name.padRight(44)} $value');

  row('plain song 6-30 fr, +-30 c (4 seeds)', _range(overSeeds(plainSong)));
  row('scoop 100 c / 150 ms, 6-30 fr', _range(overSeeds(scoop100)));
  row('scoop 150 c / 200 ms, 6-12 fr', _range(overSeeds(scoop150Short)));
  row('+-100 c 5.5 Hz, 6-9 fr', _range(overSeeds(wideVibratoShort)));
  for (final c in [50.0, 100.0, 200.0, 250.0]) {
    for (final hz in [3.0, 3.5, 4.0, 4.5, 5.0, 5.5, 6.0, 6.5]) {
      final reach = reachingOverPhases(c, hz);
      row('+-${c.round()} c $hz Hz, 2 s notes, 20 phases',
          '${_spread(overPhases(c, hz))}, '
              '${reach.reduce(math.min)}-${reach.reduce(math.max)}% reach it');
    }
  }
  for (final v in [0.05, 0.1, 0.2, 0.3]) {
    row('glide $v st/frame (scorer alone)', scoreRaw(glide(v))?.total);
    row('glide $v st/frame', scoreSung(glide(v))?.total);
    for (final j in [5.0, 10.0]) {
      row('glide $v st/frame, +-${j.round()} c jitter (4 seeds)',
          _range(overSeeds((s) => glide(v, jitterCents: j, seed: s))));
    }
  }
  for (final v in [0.05, 0.1, 0.2]) {
    row('siren $v st/frame', scoreSung(siren(v))?.total);
  }
  for (final n in [2, 3, 4, 5]) {
    row('chromatic ${n * 50} ms/semitone', scoreSung(chromatic(n))?.total);
  }
}
