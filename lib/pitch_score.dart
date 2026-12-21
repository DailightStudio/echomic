import 'dart:math' as math;

import 'pitch.dart';

/// Result of one singing session, see [PitchScorer.result].
class PitchScore {
  const PitchScore({
    required this.total,
    required this.accuracy,
    required this.steadiness,
    required this.low,
    required this.high,
    required this.voicedSeconds,
    required this.heldNotes,
  });

  /// 0-100, weighted mean of [accuracy] and [steadiness].
  final int total;

  /// 음정: 100 = held notes sit on the semitone grid, 0 = 50 cents off.
  final int accuracy;

  /// 흔들림: 100 = no frame-to-frame movement inside held notes.
  final int steadiness;

  /// 음역: lowest and highest held note.
  final NoteInfo low;
  final NoteInfo high;

  /// 노래한 시간.
  final double voicedSeconds;
  final int heldNotes;
}

/// Scores the stream of smoothed fractional MIDI values (null = unvoiced)
/// that feeds the pitch panel. Pure Dart, one [add] per frame.
///
/// A held note is a run of consecutive voiced frames lasting at least
/// [minHeldMs] whose pitch, averaged over a sliding [minHeldMs] window, stays
/// within +-50 cents of the run's own nearest semitone. Averaging first means
/// vibrato of any width (a 6 Hz swing of +-80 cents averages out over 300 ms)
/// does not split a note, while a real step to another semitone still does.
/// The window lags behind a step, so when one is detected the run is cut back
/// to where the step happened (least-squares changepoint over the last two
/// windows) and the new note starts from its own raw frames, not from a mean
/// that still contains the previous note. A run that keeps moving one way (a
/// glide, a siren) is not held: see [_drift]. Pitch is read from the singer's
/// input, so the score is the same with auto-tune held or not.
class PitchScorer {
  PitchScorer({this.frameMs = 50});

  final int frameMs;
  static const int minHeldMs = 300;
  static const double minVoicedSeconds = 20;
  static const int minHeldNotes = 8;
  static const double accuracyWeight = 0.8;
  static const double steadinessWeight = 0.2;

  /// A run is closed (and counted) at this length and the next frame starts a
  /// new one, so one very long note cannot grow the buffers without bound.
  static const int _maxRunFrames = 400; // 20 s

  /// How much of a full window's own scatter (standard deviation, semitones)
  /// is added to the 50 cent limit for calling a step. A wide vibrato makes
  /// the window mean wander further than a steady note's does, a step between
  /// two notes has the scatter of the step itself, so this tolerates the first
  /// and still cuts the second.
  static const double _scatterSlack = 0.2;

  /// Trend ([_drift], semitones) a held note may have before it costs
  /// accuracy. A glide's runs are about a semitone long, so this stays well
  /// under one.
  static const double _driftSlack = 0.4;

  /// The most frames at the start of a run that can be the way into the note
  /// (a scoop, the slide from the note before) rather than the note: 150 ms.
  static const int _attackFrames = 3;

  /// A trend is fitted to at most this many frames of a run, evenly thinned.
  static const int _trendFrames = 64;

  final List<double> _run = <double>[]; // raw frames of the current run
  double _runSum = 0; // sum of _run, kept so a frame is O(1)
  final List<double> _window =
      <double>[]; // last frames of the run, for the mean
  double _windowSum = 0;
  final List<double> _noteDevCents = <double>[];
  final List<double> _frameDiffCents = <double>[];
  int _low = 0;
  int _high = 0;
  int _voicedFrames = 0;

  int get _minHeldFrames => (minHeldMs / frameMs).ceil();

  void reset() {
    _run.clear();
    _runSum = 0;
    _window.clear();
    _windowSum = 0;
    _noteDevCents.clear();
    _frameDiffCents.clear();
    _low = 0;
    _high = 0;
    _voicedFrames = 0;
  }

  void add(double? midi) {
    if (midi == null || !midi.isFinite) {
      _closeRun();
      _window.clear();
      _windowSum = 0;
      return;
    }
    _voicedFrames++;
    _window.add(midi);
    _windowSum += midi;
    if (_window.length > _minHeldFrames) _windowSum -= _window.removeAt(0);
    final smooth = _windowSum / _window.length;
    if (_run.isNotEmpty) {
      // Raw mean of the run, not a mean of means: a few early window means of a
      // wide vibrato are off by the swing and would drag the centre with them.
      final center = (_runSum / _run.length).roundToDouble();
      // A mean over only a few frames of a wide vibrato is still off by up to
      // the swing, so a young window needs a full semitone to call a step.
      // Its scatter says nothing yet; a full window's does.
      var limit = 1.0;
      if (_window.length == _minHeldFrames) {
        var ss = 0.0;
        for (final w in _window) {
          ss += (w - smooth) * (w - smooth);
        }
        limit = 0.5 + _scatterSlack * math.sqrt(ss / _window.length);
      }
      if ((smooth - center).abs() > limit) {
        // The newest [moved] frames (the last is [midi]) belong to the new
        // note; the mean only crossed after a few of them. Cut them off the
        // run and start the new run, and its window, from them alone.
        final moved = _movedFrames();
        final fresh = _window.sublist(_window.length - moved);
        for (var i = 0; i < moved - 1; i++) {
          _runSum -= _run.removeLast();
        }
        _closeRun();
        _window
          ..clear()
          ..addAll(fresh);
        _windowSum = fresh.fold(0.0, (a, b) => a + b);
        _run.addAll(fresh);
        _runSum = _windowSum;
        return;
      }
    }
    _run.add(midi);
    _runSum += midi;
    if (_run.length >= _maxRunFrames) _closeRun();
  }

  /// How many of the window's newest frames belong to the new note: the
  /// split that leaves the least squared error around the two part means.
  /// Only frames of the window can move, but the split is judged over twice
  /// its length: the frames before it pin down the level of the old note,
  /// which six frames of a wide vibrato do not, and a half cycle of that
  /// vibrato is then not taken for the step.
  int _movedFrames() {
    // The window is the end of the run plus the frame being added.
    final before = math.min(_minHeldFrames, _run.length - _window.length + 1);
    final tail = [
      ..._run.sublist(_run.length - _window.length + 1 - before),
      _window.last,
    ];
    var moved = 1;
    var bestCost = double.infinity;
    for (var k = math.max(1, before); k < tail.length; k++) {
      final cost = _sse(tail, 0, k) + _sse(tail, k, tail.length);
      if (cost < bestCost - 1e-9) {
        bestCost = cost;
        moved = tail.length - k;
      }
    }
    return moved;
  }

  static double _sse(List<double> v, int from, int to) {
    var sum = 0.0;
    for (var i = from; i < to; i++) {
      sum += v[i];
    }
    final mean = sum / (to - from);
    var e = 0.0;
    for (var i = from; i < to; i++) {
      e += (v[i] - mean) * (v[i] - mean);
    }
    return e;
  }

  /// Semitones the run moved the way a glide does: the slope of the whole
  /// run, as far as both of its halves carry it, times its length.
  ///
  /// A glide keeps going, so the halves slope like the whole. A scoop into
  /// the note is only in the first half and a fall at its end only in the
  /// second; a vibrato cycle cut short, or one beating against the frame rate,
  /// tilts one fit and not the others. A half that slopes the other way, or
  /// not at all, means no trend; one with less than half the slope caps it.
  double _drift() {
    final n = _run.length;
    final step = (n - 1) ~/ _trendFrames + 1;
    final v = [for (var i = 0; i < n; i += step) _run[i]];
    final half = (v.length + 1) ~/ 2;
    final all = _slope(v, 0, v.length);
    final head = _slope(v, 0, half);
    final tail = _slope(v, v.length - half, v.length);
    if (head * all <= 0 || tail * all <= 0) return 0;
    return math.min(all.abs(), 2 * math.min(head.abs(), tail.abs())) *
        (v.length - 1);
  }

  /// Theil-Sen slope of [v] from [from] up to [to], per element: the median
  /// slope over every pair. Unlike a least-squares fit it is not tilted by
  /// the frame or two at either end that belong to the slide from or to the
  /// neighbouring note.
  static double _slope(List<double> v, int from, int to) => _median([
        for (var i = from; i < to; i++)
          for (var j = i + 1; j < to; j++) (v[j] - v[i]) / (j - i),
      ]);

  void _closeRun() {
    final n = _run.length;
    if (n >= _minHeldFrames) {
      // The way into a note is not the note: leading frames outside
      // everything that follows them are left out of its centre, as long as
      // [_minHeldFrames] remain.
      final spare = math.min(_attackFrames, n - _minHeldFrames);
      var lo = double.infinity, hi = double.negativeInfinity;
      for (var i = spare; i < n; i++) {
        lo = math.min(lo, _run[i]);
        hi = math.max(hi, _run[i]);
      }
      var attack = 0;
      while (attack < spare && (_run[attack] < lo || _run[attack] > hi)) {
        attack++;
      }
      final body = _run.sublist(attack);
      // Where the note sits: the median, or the mean of the middle half when
      // that is nearer the grid. Vibrato at 4 frames a cycle leaves the frames
      // in two clumps and the median on one of them; the middle-half mean
      // lands between.
      var center = _median(body);
      final mid = _midMean(body);
      if ((mid - mid.round()).abs() < (center - center.round()).abs()) {
        center = mid;
      }
      final note = center.round();
      // A glide or a siren crosses the grid: its centre can land on a
      // semitone, yet the singer was not holding it. Whatever trend a note has
      // beyond [_driftSlack] counts as off-pitch.
      final dev = math.max(
          (center - note).abs() * 100, (_drift() - _driftSlack) * 100);
      _noteDevCents.add(dev);
      for (var i = 1; i < n; i++) {
        _frameDiffCents.add((_run[i] - _run[i - 1]).abs() * 100);
      }
      if (_noteDevCents.length == 1 || note < _low) _low = note;
      if (_noteDevCents.length == 1 || note > _high) _high = note;
    }
    _run.clear();
    _runSum = 0;
  }

  /// Null until there is enough singing to judge (20 s voiced, 8 held notes).
  /// Includes the note in progress, without ending it.
  PitchScore? result() {
    final seconds = _voicedFrames * frameMs / 1000;
    if (seconds < minVoicedSeconds) return null;
    final snap = PitchScorer(frameMs: frameMs)
      .._noteDevCents.addAll(_noteDevCents)
      .._frameDiffCents.addAll(_frameDiffCents)
      .._low = _low
      .._high = _high
      .._voicedFrames = _voicedFrames
      .._run.addAll(_run);
    snap._closeRun();
    if (snap._noteDevCents.length < minHeldNotes) return null;

    final accuracy =
        (100 - _median(snap._noteDevCents) * 2).clamp(0, 100).round();
    final steadiness =
        (100 - _median(snap._frameDiffCents) * 0.8).clamp(0, 100).round();
    final total =
        (accuracy * accuracyWeight + steadiness * steadinessWeight).round();
    return PitchScore(
      total: total,
      accuracy: accuracy,
      steadiness: steadiness,
      low: noteFromMidi(snap._low.toDouble())!,
      high: noteFromMidi(snap._high.toDouble())!,
      voicedSeconds: seconds,
      heldNotes: snap._noteDevCents.length,
    );
  }
}

/// Mean of the middle half of [v] (interquartile mean).
double _midMean(List<double> v) {
  final s = [...v]..sort();
  final cut = s.length ~/ 4;
  var sum = 0.0;
  for (var i = cut; i < s.length - cut; i++) {
    sum += s[i];
  }
  return sum / (s.length - 2 * cut);
}

double _median(List<double> v) {
  if (v.isEmpty) return 0;
  final s = [...v]..sort();
  final m = s.length ~/ 2;
  return s.length.isOdd ? s[m] : (s[m - 1] + s[m]) / 2;
}
