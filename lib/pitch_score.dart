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
/// to where the step happened (least-squares changepoint over the window) and
/// the new note starts from its own raw frames, not from a mean that still
/// contains the previous note. Pitch is read from the singer's input, so the
/// score is the same with auto-tune held or not.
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

  /// How much of the window's own scatter (standard deviation, semitones) is
  /// added to the 50 cent limit for calling a step. A wide vibrato makes the
  /// window mean wander further than a steady note's does, a step between two
  /// notes has the scatter of the step itself, so this tolerates the first
  /// and still cuts the second.
  static const double _scatterSlack = 0.2;

  /// Trend (least-squares change over a run, semitones) a held note may have
  /// before it costs accuracy: wide vibrato cut mid-cycle leaves a little.
  static const double _driftSlack = 0.5;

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
      var limit = _window.length < _minHeldFrames ? 1.0 : 0.5;
      var ss = 0.0;
      for (final w in _window) {
        ss += (w - smooth) * (w - smooth);
      }
      limit += _scatterSlack * math.sqrt(ss / _window.length);
      if ((smooth - center).abs() > limit) {
        // The newest [moved] frames (the last is [midi]) belong to the new
        // note; the mean only crossed after a few of them. Cut them off the
        // run and start the new run, and its window, from them alone.
        final moved =
            math.min(_window.length - _changeIndex(), _run.length + 1);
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

  /// Index in [_window] of the first frame of the newest note: the split that
  /// leaves the least squared error around the two part means.
  int _changeIndex() {
    var best = _window.length - 1;
    var bestCost = double.infinity;
    for (var k = 1; k < _window.length; k++) {
      final cost = _sse(0, k) + _sse(k, _window.length);
      if (cost < bestCost - 1e-9) {
        bestCost = cost;
        best = k;
      }
    }
    return best;
  }

  double _sse(int from, int to) {
    var sum = 0.0;
    for (var i = from; i < to; i++) {
      sum += _window[i];
    }
    final mean = sum / (to - from);
    var e = 0.0;
    for (var i = from; i < to; i++) {
      e += (_window[i] - mean) * (_window[i] - mean);
    }
    return e;
  }

  /// Least-squares change over the run in semitones (slope x length): about 0
  /// for a note with vibrato, the whole excursion for a glide.
  double _drift() {
    final n = _run.length;
    final xm = (n - 1) / 2;
    var ym = 0.0;
    for (final y in _run) {
      ym += y;
    }
    ym /= n;
    var sxy = 0.0, sxx = 0.0;
    for (var i = 0; i < n; i++) {
      sxy += (i - xm) * (_run[i] - ym);
      sxx += (i - xm) * (i - xm);
    }
    return sxx == 0 ? 0 : sxy / sxx * (n - 1);
  }

  void _closeRun() {
    if (_run.length >= _minHeldFrames) {
      final note = _median(_run).round();
      // A glide or a chromatic run crosses the grid: its median can land on a
      // semitone, yet the singer was not holding it. Whatever trend a note has
      // beyond [_driftSlack] counts as off-pitch.
      final dev = math.max((_median(_run) - note).abs() * 100,
          (_drift().abs() - _driftSlack) * 100);
      _noteDevCents.add(dev);
      for (var i = 1; i < _run.length; i++) {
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

double _median(List<double> v) {
  if (v.isEmpty) return 0;
  final s = [...v]..sort();
  final m = s.length ~/ 2;
  return s.length.isOdd ? s[m] : (s[m - 1] + s[m]) / 2;
}
