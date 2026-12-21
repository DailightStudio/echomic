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
/// glide, a siren) is not held and pays for it, and a run that is two short
/// notes is not counted: see [_closeRun]. Pitch is read from the singer's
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

  /// Trend (semitones over the run) a held note may have before it costs
  /// accuracy. A glide's runs are about a semitone long, so this stays well
  /// under one.
  static const double _driftSlack = 0.4;

  /// A long note may also move this many semitones a second: a singer sagging
  /// 80 cents over 8 s is holding the note, a glide covers the same in under
  /// a second. The slack is whichever of the two is more.
  static const double _driftPerSecond = 0.5;

  /// The most frames at either end of a run that can be the way into the note
  /// or out of it (a scoop, a fall, the slide from or to the next note)
  /// rather than the note: 150 ms.
  static const int _edgeFrames = 3;

  /// Two levels this far apart (semitones) inside one short run are two
  /// notes, not one.
  static const double _stepSemitones = 0.75;

  /// A run of at most this many frames (600 ms: 300-550 ms of voice plus the
  /// frames the smoother holds at its end) with silence on both sides is one
  /// short note, not a stretch of a glide.
  static const int _shortNoteFrames = 12;

  final List<double> _run = <double>[]; // raw frames of the current run
  double _runSum = 0; // sum of _run, kept so a frame is O(1)
  final List<double> _window =
      <double>[]; // last frames of the run, for the mean
  double _windowSum = 0;
  final List<double> _noteDevCents = <double>[];
  final List<int> _noteFrames = <int>[]; // how long each of them was
  final List<double> _frameDiffCents = <double>[];
  int _low = 0;
  int _high = 0;
  int _voicedFrames = 0;
  // Whether the run began after silence (or at the start) rather than being
  // the part of continuous voicing left after a step or the length cap.
  bool _afterSilence = true;

  int get _minHeldFrames => (minHeldMs / frameMs).ceil();

  void reset() {
    _run.clear();
    _runSum = 0;
    _window.clear();
    _windowSum = 0;
    _noteDevCents.clear();
    _noteFrames.clear();
    _frameDiffCents.clear();
    _low = 0;
    _high = 0;
    _voicedFrames = 0;
    _afterSilence = true;
  }

  void add(double? midi) {
    if (midi == null || !midi.isFinite) {
      _closeRun(silenceAfter: true);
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

  static double _mean(List<double> v, int from, int to) {
    var sum = 0.0;
    for (var i = from; i < to; i++) {
      sum += v[i];
    }
    return sum / (to - from);
  }

  static double _sse(List<double> v, int from, int to) {
    final mean = _mean(v, from, to);
    var e = 0.0;
    for (var i = from; i < to; i++) {
      e += (v[i] - mean) * (v[i] - mean);
    }
    return e;
  }

  /// Least-squares line through [v]: its slope per frame and the squared
  /// error left around it.
  ///
  /// Least squares, not a median of pairwise slopes: the smoother's median of
  /// 3 turns vibrato on a glide into plateaus, most pairs of frames then sit
  /// on the same plateau, and their median slope is 0.
  static (double, double) _line(List<double> v) {
    final xm = (v.length - 1) / 2;
    final ym = _mean(v, 0, v.length);
    var sxy = 0.0, sxx = 0.0, syy = 0.0;
    for (var i = 0; i < v.length; i++) {
      sxy += (i - xm) * (v[i] - ym);
      sxx += (i - xm) * (i - xm);
      syy += (v[i] - ym) * (v[i] - ym);
    }
    final slope = sxy / sxx;
    return (slope, math.max(0.0, syy - slope * sxy));
  }

  /// Whether [v] is two notes, each too short to be held, rather than one:
  /// cut in two at the best place, the parts are [_stepSemitones] apart and
  /// two levels fit the frames better than a slope does ([lineError]). The
  /// windowed mean in [add] cannot see such a step: with 150 ms on each side
  /// it never leaves the semitone between them.
  bool _isTwoNotes(List<double> v, double lineError) {
    var best = double.infinity;
    var gap = 0.0;
    final most = _minHeldFrames - 1; // frames a part may have
    for (var k = math.max(2, v.length - most);
        k <= math.min(v.length - 2, most);
        k++) {
      final cost = _sse(v, 0, k) + _sse(v, k, v.length);
      if (cost < best) {
        best = cost;
        gap = (_mean(v, k, v.length) - _mean(v, 0, k)).abs();
      }
    }
    return gap >= _stepSemitones && best < lineError;
  }

  /// Whether [value] is outside everything in frames [from]..[to] of the run.
  bool _outside(double value, int from, int to) {
    var lo = double.infinity, hi = double.negativeInfinity;
    for (var i = from; i < to; i++) {
      lo = math.min(lo, _run[i]);
      hi = math.max(hi, _run[i]);
    }
    return value < lo || value > hi;
  }

  /// Ends the run. [silenceAfter]: it ended because voicing stopped, not
  /// because a step or the length cap cut it.
  void _closeRun({bool silenceAfter = false}) {
    final n = _run.length;
    if (n >= _minHeldFrames) {
      // The way into a note and out of it are not the note: a frame at either
      // end is left out while it lies outside everything in the rest of the
      // run (everything after the first [_edgeFrames] for the attack, before
      // the last for the release), down to [_minHeldFrames]. Measured against
      // the whole rest, not only the middle, or vibrato at 3 frames a cycle
      // loses one of its two levels at one end and reads off-centre.
      final edge = math.min(_edgeFrames, n - _minHeldFrames);
      var from = 0;
      while (from < edge && _outside(_run[from], edge, n)) {
        from++;
      }
      var to = n;
      while (n - to < edge &&
          to - from > _minHeldFrames &&
          _outside(_run[to - 1], 0, n - edge)) {
        to--;
      }
      final body = _run.sublist(from, to);
      final (slope, lineError) = _line(body);
      final (whole, _) = _line(_run);
      if (_isTwoNotes(body, lineError)) {
        _run.clear();
        _runSum = 0;
        return;
      }
      final center = _center(body);
      final note = center.round();
      // A glide or a siren crosses the grid: its centre can land on a
      // semitone, yet the singer was not holding it. The trend is the slope
      // carried over the run, and only what the body and the whole run agree
      // on: a scoop or a fall tilts the whole run but not the body, a vibrato
      // cycle cut short at an end tilts the body but not the whole run, a
      // glide tilts both the same way. Within the slack the note is held and
      // the trend costs nothing; beyond it the run is a glide and all of the
      // trend counts as off-pitch.
      final slack =
          math.max(_driftSlack, _driftPerSecond * (n - 1) * frameMs / 1000);
      final both = slope * whole > 0 ? math.min(slope.abs(), whole.abs()) : 0.0;
      final trend = both * (n - 1);
      // A short note with silence on both sides has no neighbours to glide
      // from or to. A vibrato cycle cut short and the frames the smoother
      // holds at the end look just like a slow slope over 300-600 ms (up to
      // about twice the vibrato's amplitude), and a run of such length from
      // an actual glide is cut by its steps, not bounded by silence.
      final short = _afterSilence && silenceAfter && n <= _shortNoteFrames;
      final drift = trend > slack && !short ? trend : 0.0;
      _noteDevCents.add(math.max((center - note).abs(), drift) * 100);
      _noteFrames.add(n);
      for (var i = 1; i < n; i++) {
        _frameDiffCents.add((_run[i] - _run[i - 1]).abs() * 100);
      }
      if (_noteDevCents.length == 1 || note < _low) _low = note;
      if (_noteDevCents.length == 1 || note > _high) _high = note;
    }
    _run.clear();
    _runSum = 0;
    _afterSilence = silenceAfter;
  }

  /// Null until there is enough singing to judge (20 s voiced, 8 held notes).
  /// Includes the note in progress, without ending it.
  PitchScore? result() {
    final seconds = _voicedFrames * frameMs / 1000;
    if (seconds < minVoicedSeconds) return null;
    final snap = PitchScorer(frameMs: frameMs)
      .._noteDevCents.addAll(_noteDevCents)
      .._noteFrames.addAll(_noteFrames)
      .._frameDiffCents.addAll(_frameDiffCents)
      .._low = _low
      .._high = _high
      .._voicedFrames = _voicedFrames
      .._afterSilence = _afterSilence
      .._run.addAll(_run);
    snap._closeRun();
    if (snap._noteDevCents.length < minHeldNotes) return null;

    // Every held frame counts the same: a note of 2 s weighs as much as five
    // of 400 ms.
    final accuracy =
        (100 - _weightedMedian(snap._noteDevCents, snap._noteFrames) * 2)
            .clamp(0, 100)
            .round();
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

/// Where a note sits: the median of the means of every pair of its frames
/// (Hodges-Lehmann), over at most 64 evenly spaced frames.
///
/// One estimate, so a singer 30 cents flat reads 30 cents flat (the smaller
/// of two estimates leans towards the grid). Not the median: vibrato at 4
/// frames a cycle leaves the frames in two clumps and a median on one of
/// them, where the pair means sit halfway. Not a mean: what is left of a
/// scoop or a fall pulls a mean, and moves this only when it is half the note.
double _center(List<double> v) {
  final step = (v.length / 64).ceil();
  return _median([
    for (var i = 0; i < v.length; i += step)
      for (var j = i; j < v.length; j += step) (v[i] + v[j]) / 2,
  ]);
}

/// Median of [v] with each value counted [weight] times.
double _weightedMedian(List<double> v, List<int> weight) {
  final order = [for (var i = 0; i < v.length; i++) i]
    ..sort((a, b) => v[a].compareTo(v[b]));
  var half = 0.0;
  for (final w in weight) {
    half += w / 2;
  }
  var below = 0.0;
  for (var k = 0; k < order.length; k++) {
    below += weight[order[k]];
    if (below > half) return v[order[k]];
    if (below == half) return (v[order[k]] + v[order[k + 1]]) / 2;
  }
  return 0;
}

double _median(List<double> v) {
  if (v.isEmpty) return 0;
  final s = [...v]..sort();
  final m = s.length ~/ 2;
  return s.length.isOdd ? s[m] : (s[m - 1] + s[m]) / 2;
}
