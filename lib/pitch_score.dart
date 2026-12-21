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
/// Pitch is read from the singer's input, so the score is the same with
/// auto-tune held or not.
class PitchScorer {
  PitchScorer({this.frameMs = 50});

  final int frameMs;
  static const int minHeldMs = 300;
  static const double minVoicedSeconds = 20;
  static const int minHeldNotes = 8;
  static const double accuracyWeight = 0.8;
  static const double steadinessWeight = 0.2;

  final List<double> _run = <double>[]; // raw frames of the current run
  double _runSmoothSum = 0; // sum of the sliding means of those frames
  final List<double> _window = <double>[]; // last voiced frames, for the mean
  double _windowSum = 0;
  final List<double> _noteDevCents = <double>[];
  final List<double> _frameDiffCents = <double>[];
  int _low = 0;
  int _high = 0;
  int _voicedFrames = 0;

  int get _minHeldFrames => (minHeldMs / frameMs).ceil();

  void reset() {
    _run.clear();
    _runSmoothSum = 0;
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
      final center = (_runSmoothSum / _run.length).roundToDouble();
      if ((smooth - center).abs() > 0.5) _closeRun();
    }
    _run.add(midi);
    _runSmoothSum += smooth;
  }

  void _closeRun() {
    if (_run.length >= _minHeldFrames) {
      final note = _median(_run).round();
      _noteDevCents.add((_median(_run) - note).abs() * 100);
      for (var i = 1; i < _run.length; i++) {
        _frameDiffCents.add((_run[i] - _run[i - 1]).abs() * 100);
      }
      if (_noteDevCents.length == 1 || note < _low) _low = note;
      if (_noteDevCents.length == 1 || note > _high) _high = note;
    }
    _run.clear();
    _runSmoothSum = 0;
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
      .._run.addAll(_run)
      .._runSmoothSum = _runSmoothSum;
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
