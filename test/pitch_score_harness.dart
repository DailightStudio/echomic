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
/// starts the note [scoopCents] flat and reaches it after [scoopFrames]; a
/// fall leaves it over the last [fallFrames] and ends [fallCents] flat.
/// [offsetCents] is how far off the whole song is sung and [jitterCents] the
/// standard deviation of a wobble on every frame. With [melismaNotes], that
/// many steps up the scale follow each note, [melismaFrames] each.
///
/// [rest] has to be 3 or more for a breath to reach the scorer: the smoother
/// holds the last pitch through 2 unvoiced frames.
List<double?> song({
  required int seed,
  int minFrames = 6,
  int maxFrames = 30,
  double vibratoCents = 30,
  double vibratoHz = 5.5,
  double scoopCents = 0,
  int scoopFrames = 0,
  double fallCents = 0,
  int fallFrames = 0,
  double offsetCents = 0,
  double jitterCents = 0,
  int melismaNotes = 0,
  int melismaFrames = 3,
  int rest = 3,
  int frames = 1600,
}) {
  final rnd = math.Random(seed);
  final wobble = math.Random(seed + 7919);
  final out = <double?>[];
  while (out.length < frames) {
    final degree = rnd.nextInt(kScale.length);
    final note = kScale[degree];
    final len = minFrames + rnd.nextInt(maxFrames - minFrames + 1);
    final phase = rnd.nextDouble() * 2 * math.pi;
    for (var i = 0; i < len; i++) {
      final scoop = i < scoopFrames ? -scoopCents * (1 - i / scoopFrames) : 0.0;
      final left = len - 1 - i;
      final fall =
          left < fallFrames ? -fallCents * (1 - left / fallFrames) : 0.0;
      final vib =
          vibratoCents * math.sin(2 * math.pi * vibratoHz * i * 0.05 + phase);
      final jitter = jitterCents == 0 ? 0.0 : jitterCents * _gauss(wobble);
      out.add(note + (offsetCents + scoop + fall + vib + jitter) / 100);
    }
    for (var k = 1; k <= melismaNotes; k++) {
      final step = degree + k;
      final run = kScale[step % 7] + 12 * (step ~/ 7) + offsetCents / 100;
      for (var i = 0; i < melismaFrames; i++) {
        out.add(run);
      }
    }
    for (var i = 0; i < rest; i++) {
      out.add(null);
    }
  }
  return out;
}

/// Someone singing the way people do: notes of 300 ms to 2 s, each a little
/// off ([offsetCents] and a spread of [spreadCents] from note to note), half
/// of them scooped into, a third let fall at the end, vibrato that sets in
/// after 200 ms on the longer ones, a wobble on every frame, and a breath or
/// a legato step between.
List<double?> singer({
  required int seed,
  double offsetCents = 0,
  double spreadCents = 10,
  int frames = 1600,
}) {
  final rnd = math.Random(seed);
  final out = <double?>[];
  while (out.length < frames) {
    final note = kScale[rnd.nextInt(kScale.length)];
    final len = 6 + rnd.nextInt(35);
    final off = offsetCents + spreadCents * _gauss(rnd);
    final scoopFrames = 2 + rnd.nextInt(2);
    final scoopCents = rnd.nextBool() ? 40 + 60 * rnd.nextDouble() : 0.0;
    final fallFrames = 2 + rnd.nextInt(2);
    final fallCents = rnd.nextInt(3) == 0 ? 30 + 50 * rnd.nextDouble() : 0.0;
    final vibCents = len >= 12 ? 15 + 30 * rnd.nextDouble() : 0.0;
    final vibHz = 5 + 1.2 * rnd.nextDouble();
    final phase = rnd.nextDouble() * 2 * math.pi;
    for (var i = 0; i < len; i++) {
      final scoop = i < scoopFrames ? -scoopCents * (1 - i / scoopFrames) : 0.0;
      final left = len - 1 - i;
      final fall =
          left < fallFrames ? -fallCents * (1 - left / fallFrames) : 0.0;
      final vib = i < 4
          ? 0.0
          : vibCents * math.sin(2 * math.pi * vibHz * i * 0.05 + phase);
      out.add(note + (off + scoop + fall + vib + 6 * _gauss(rnd)) / 100);
    }
    final rest = rnd.nextInt(10) < 3 ? 0 : 3 + rnd.nextInt(8);
    for (var i = 0; i < rest; i++) {
      out.add(null);
    }
  }
  return out;
}

/// Long notes of the scale, [seconds] each, that slide in a straight line
/// from [fromCents] to [toCents] off the note, with a breath between.
List<double?> driftingNotes({
  required double seconds,
  required double fromCents,
  required double toCents,
  double vibratoCents = 0,
  double vibratoHz = 5.5,
  int notes = 10,
}) {
  final len = (seconds * 20).round();
  final out = <double?>[];
  for (var k = 0; k < notes; k++) {
    for (var i = 0; i < len; i++) {
      final drift = fromCents + (toCents - fromCents) * i / (len - 1);
      final vib =
          vibratoCents * math.sin(2 * math.pi * vibratoHz * i * 0.05 + k);
      out.add(kScale[k % kScale.length] + (drift + vib) / 100);
    }
    out.addAll([null, null, null]);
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

/// Ramps of 12 semitones at [stPerFrame], a 150 ms breath between. A real
/// voice does not slide in a straight line: [jitterCents] is the standard
/// deviation of the wobble added to each frame, and [vibratoCents] a vibrato
/// that runs through the slide from a phase picked by [seed].
List<double?> glide(double stPerFrame,
    {int frames = 700,
    double jitterCents = 0,
    double vibratoCents = 0,
    double vibratoHz = 5.5,
    int seed = 1}) {
  final rnd = math.Random(seed);
  final phase = math.Random(seed + 7919).nextDouble() * 2 * math.pi;
  final out = <double?>[];
  var p = 60.0;
  while (out.length < frames) {
    if (p > 72) {
      out.addAll([null, null, null]);
      p = 60;
    } else {
      final vib = vibratoCents *
          math.sin(2 * math.pi * vibratoHz * out.length * 0.05 + phase);
      out.add(p + (vib + jitterCents * _gauss(rnd)) / 100);
      p += stPerFrame;
    }
  }
  return out;
}

double _gauss(math.Random rnd) =>
    math.sqrt(-2 * math.log(1 - rnd.nextDouble())) *
    math.cos(2 * math.pi * rnd.nextDouble());

/// A siren: a triangle sweep over [semitones], [stPerFrame] each way, with
/// the same vibrato and wobble as [glide].
List<double?> siren(double stPerFrame,
    {double semitones = 12,
    int frames = 800,
    double jitterCents = 0,
    double vibratoCents = 0,
    double vibratoHz = 5.5,
    int seed = 1}) {
  final rnd = math.Random(seed);
  final phase = math.Random(seed + 7919).nextDouble() * 2 * math.pi;
  final period = 2 * semitones / stPerFrame;
  return [
    for (var f = 0; f < frames; f++)
      60 +
          semitones * (1 - (2 * ((f % period) / period) - 1).abs()) +
          (vibratoCents * math.sin(2 * math.pi * vibratoHz * f * 0.05 + phase) +
                  jitterCents * _gauss(rnd)) /
              100,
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

int mean(List<int?> totals) =>
    (totals.map((t) => t ?? 0).reduce((a, b) => a + b) / totals.length).round();

const List<int> kSeeds20 = [
  1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, //
];

// The cases of the 1fb07b3 re-review.
List<double?> scoop100(int seed) =>
    song(seed: seed, scoopCents: 100, scoopFrames: 3);
List<double?> scoop150Short(int seed) =>
    song(seed: seed, maxFrames: 12, scoopCents: 150, scoopFrames: 4);
List<double?> wideVibratoShort(int seed) =>
    song(seed: seed, maxFrames: 9, vibratoCents: 100);
List<double?> plainSong(int seed) => song(seed: seed);

// The cases of the c347183 re-review.
List<double?> melisma(int seed) => song(seed: seed, melismaNotes: 7);
List<double?> scoopAndFall(int seed) => song(
    seed: seed,
    maxFrames: 12,
    scoopCents: 100,
    scoopFrames: 3,
    fallCents: 100,
    fallFrames: 3,
    rest: 4);
List<double?> fall100(int seed) =>
    song(seed: seed, fallCents: 100, fallFrames: 3);
List<double?> fall150Short(int seed) =>
    song(seed: seed, maxFrames: 12, fallCents: 150, fallFrames: 4);
List<double?> shortNotes(int seed,
        {double vibratoCents = 30,
        double vibratoHz = 5.5,
        int minFrames = 6,
        int maxFrames = 11}) =>
    song(
        seed: seed,
        minFrames: minFrames,
        maxFrames: maxFrames,
        vibratoCents: vibratoCents,
        vibratoHz: vibratoHz);

/// Accuracy (not the total) of [make] over [seeds].
List<int?> accuracyOverSeeds(List<double?> Function(int seed) make,
        {List<int> seeds = const [1, 2, 3, 4]}) =>
    [for (final s in seeds) scoreSung(make(s))?.accuracy];

String _range(List<int?> t) =>
    '${lowest(t)}-${highest(t)}${nulls(t) > 0 ? ' (${nulls(t)} null)' : ''}';
String _spread(List<int?> t) =>
    'min ${lowest(t)} median ${middle(t)} null ${nulls(t)}/${t.length}';
String _three(List<int?> t) => '${lowest(t)}..${middle(t)}..${highest(t)}'
    '${nulls(t) > 0 ? ' (${nulls(t)} null)' : ''}';

void main() {
  void row(String name, Object? value) =>
      // ignore: avoid_print
      print('${name.padRight(48)} $value');

  row('plain song 6-30 fr, +-30 c (4 seeds)', _range(overSeeds(plainSong)));
  row('scoop 100 c / 150 ms, 6-30 fr', _range(overSeeds(scoop100)));
  row('scoop 150 c / 200 ms, 6-12 fr', _range(overSeeds(scoop150Short)));
  row('+-100 c 5.5 Hz, 6-9 fr', _range(overSeeds(wideVibratoShort)));
  for (final c in [50.0, 100.0, 200.0, 250.0]) {
    for (final hz in [3.0, 3.5, 4.0, 4.5, 5.0, 5.5, 6.0, 6.5]) {
      final reach = reachingOverPhases(c, hz);
      row(
          '+-${c.round()} c $hz Hz, 2 s notes, 20 phases',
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

  // Seeds 1-20, lowest..median..highest.
  for (final v in [0.05, 0.1, 0.2]) {
    for (final c in [30.0, 40.0, 60.0]) {
      for (final hz in [4.5, 5.5]) {
        row(
            'glide $v, +-${c.round()} c $hz Hz vibrato (20 seeds)',
            _three(overSeeds(
                (s) => glide(v, vibratoCents: c, vibratoHz: hz, seed: s),
                seeds: kSeeds20)));
      }
    }
    for (final j in [15.0, 20.0, 25.0]) {
      row(
          'glide $v, jitter sd ${j.round()} c (20 seeds)',
          _three(overSeeds((s) => glide(v, jitterCents: j, seed: s),
              seeds: kSeeds20)));
    }
    row(
        'glide $v, +-40 c 5.5 Hz, jitter 15 c (20 seeds)',
        _three(overSeeds(
            (s) => glide(v, vibratoCents: 40, jitterCents: 15, seed: s),
            seeds: kSeeds20)));
  }
  for (final v in [0.05, 0.1, 0.2]) {
    for (final c in [30.0, 50.0, 60.0]) {
      row(
          'siren $v, +-${c.round()} c 5.5 Hz vibrato (20 seeds)',
          _three(overSeeds((s) => siren(v, vibratoCents: c, seed: s),
              seeds: kSeeds20)));
    }
    row(
        'siren $v, jitter sd 20 c (20 seeds)',
        _three(overSeeds((s) => siren(v, jitterCents: 20, seed: s),
            seeds: kSeeds20)));
  }

  for (final (sec, c) in [(8.0, 40.0), (4.0, 25.0), (2.0, 25.0), (4.0, 40.0)]) {
    for (final vib in [0.0, 30.0]) {
      row(
          '$sec s notes, +${c.round()} -> -${c.round()} c, '
          '+-${vib.round()} c vibrato',
          scoreSung(driftingNotes(
                  seconds: sec, fromCents: c, toCents: -c, vibratoCents: vib))
              ?.total);
    }
  }

  row(
      'melisma: 7 x 150 ms after each note (20 seeds)',
      '${_three(overSeeds(melisma, seeds: kSeeds20))} '
          'mean ${mean(overSeeds(melisma, seeds: kSeeds20))}');
  for (final off in [0.0, -10.0, -20.0, -30.0, -40.0]) {
    row(
        'accuracy, sung ${off.round()} c off (20 seeds)',
        _three(accuracyOverSeeds((s) => song(seed: s, offsetCents: off),
            seeds: kSeeds20)));
    row(
        'accuracy, singer ${off.round()} c off (20 seeds)',
        _three(accuracyOverSeeds((s) => singer(seed: s, offsetCents: off),
            seeds: kSeeds20)));
  }
  row('fall 100 c / 150 ms, 6-30 fr (20 seeds)',
      _three(overSeeds(fall100, seeds: kSeeds20)));
  row('fall 150 c / 200 ms, 6-12 fr (20 seeds)',
      _three(overSeeds(fall150Short, seeds: kSeeds20)));
  row(
      'scoop + fall 100 c, 6-12 fr, breaths (20 seeds)',
      '${_three(overSeeds(scoopAndFall, seeds: kSeeds20))} '
          'mean ${mean(overSeeds(scoopAndFall, seeds: kSeeds20))}');
  for (final c in [0.0, 30.0, 50.0]) {
    row(
        '6-11 fr notes, +-${c.round()} c (20 seeds)',
        _three(
            overSeeds((s) => shortNotes(s, vibratoCents: c), seeds: kSeeds20)));
  }
  // A slow vibrato leaves a fraction of a cycle on a short note, which reads
  // as a slope: accuracy, lowest..median..highest of 20 seeds.
  for (final hz in [4.0, 4.5]) {
    for (final (c, lo, hi) in [(50.0, 6, 6), (60.0, 6, 6), (60.0, 11, 11)]) {
      row(
          '${lo == hi ? '$lo' : '$lo-$hi'} fr notes, +-${c.round()} c at $hz Hz '
          '(accuracy, 20 seeds)',
          _three(accuracyOverSeeds(
              (s) => shortNotes(s,
                  vibratoCents: c, vibratoHz: hz, minFrames: lo, maxFrames: hi),
              seeds: kSeeds20)));
    }
  }
  final people = overSeeds((s) => singer(seed: s), seeds: kSeeds20);
  row('singer (20 seeds)', '${_three(people)} mean ${mean(people)}');
  row('singer, each seed', people.join(' '));
}
