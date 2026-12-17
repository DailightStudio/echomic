import 'dart:math' as math;

const double kMinPitchHz = 60;
const double kMaxPitchHz = 1200;

const List<String> _letters = [
  'C',
  'C#',
  'D',
  'D#',
  'E',
  'F',
  'F#',
  'G',
  'G#',
  'A',
  'A#',
  'B',
];
const List<String> _korean = [
  '도',
  '도#',
  '레',
  '레#',
  '미',
  '파',
  '파#',
  '솔',
  '솔#',
  '라',
  '라#',
  '시',
];

/// Fractional MIDI number for [hz], or null when outside the vocal range.
double? midiFromHz(double hz) {
  if (!hz.isFinite || hz <= 0 || hz < kMinPitchHz || hz > kMaxPitchHz) {
    return null;
  }
  return 69 + 12 * (math.log(hz / 440) / math.ln2);
}

class NoteInfo {
  const NoteInfo(this.midi, this.cents);

  /// Nearest integer MIDI note (A4 = 69, C4 = 60).
  final int midi;

  /// Offset from [midi] in cents, within +-50.
  final double cents;

  String get letter => _letters[midi % 12];
  String get korean => _korean[midi % 12];
  int get octave => (midi / 12).floor() - 1;

  /// e.g. `라 · A4`.
  String get display => '$korean · $letter$octave';
}

NoteInfo? noteFromHz(double hz) => noteFromMidi(midiFromHz(hz));

NoteInfo? noteFromMidi(double? midi) {
  if (midi == null || !midi.isFinite) return null;
  final n = midi.round();
  return NoteInfo(n, (midi - n) * 100);
}

/// Smooths raw per-event Hz into a fractional MIDI value.
///
/// Onset needs 2 consecutive voiced frames that agree within a semitone (any
/// unvoiced frame restarts the count). Once a note is shown, it is the median
/// of the last 3 voiced values and up to 2 unvoiced frames are held before
/// reporting null.
class PitchSmoother {
  static const int _window = 3;
  static const int _onsetFrames = 2;
  static const int _holdFrames = 2;
  static const double _onsetAgreeSemitones = 1;

  final List<double> _recent = <double>[];
  int _voicedRun = 0;
  int _unvoicedRun = 0;
  double? _last;

  double? add(double hz) {
    final midi = midiFromHz(hz);
    if (midi == null) {
      _voicedRun = 0;
      if (_last == null) {
        _recent.clear();
        return null;
      }
      if (++_unvoicedRun > _holdFrames) {
        _recent.clear();
        _unvoicedRun = 0;
        _last = null;
      }
      return _last;
    }
    _unvoicedRun = 0;
    _voicedRun++;
    if (_recent.length == _window) _recent.removeAt(0);
    _recent.add(midi);
    if (_last == null) {
      if (_voicedRun < _onsetFrames) return null;
      final n = _recent.length;
      if ((_recent[n - 1] - _recent[n - 2]).abs() > _onsetAgreeSemitones) {
        return null;
      }
    }
    final sorted = List<double>.of(_recent)..sort();
    final m = sorted.length ~/ 2;
    // Even count (only at onset, where both values agree): mean of the middle.
    return _last =
        sorted.length.isOdd ? sorted[m] : (sorted[m - 1] + sorted[m]) / 2;
  }

  void reset() {
    _recent.clear();
    _voicedRun = 0;
    _unvoicedRun = 0;
    _last = null;
  }
}

/// Fixed-size ring of the most recent smoothed MIDI values (null = unvoiced).
class PitchHistory {
  PitchHistory([this.capacity = 100])
      : assert(capacity > 0),
        _buf = List<double?>.filled(capacity, null);

  final int capacity;
  final List<double?> _buf;
  int _head = 0; // next write index
  int _count = 0;

  void add(double? midi) {
    _buf[_head] = midi;
    _head = (_head + 1) % capacity;
    if (_count < capacity) _count++;
  }

  int get length => _count;

  /// Oldest to newest.
  List<double?> get values {
    final start = (_head - _count + capacity) % capacity;
    return List<double?>.generate(_count, (i) => _buf[(start + i) % capacity]);
  }

  void clear() {
    _buf.fillRange(0, capacity, null);
    _head = 0;
    _count = 0;
  }
}
