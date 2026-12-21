import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'ui_colors.dart';

/// How many peak buckets native returns per song. Enough for a 300 dp wide card at 3 dp bars.
const int kPeakCount = 160;

/// Peaks kept in memory (songs or picked files).
const int _kPeaksMemory = 8;

/// The loudness outline of one audio file: [values] are [kPeakCount] bytes, the loudest bucket is 255.
class Peaks {
  const Peaks(this.values, this.durationMs, {this.complete = true});
  final Uint8List values;

  /// Length of the audio that was decoded for [values].
  final int durationMs;

  /// False when the decode stopped on a read error before the end of the file: [values] and [durationMs]
  /// describe only its first part, so the result is shown but never kept, and is not the file's length.
  final bool complete;
}

/// Asks native for [Peaks] (`com.dailightstudio.echomic/peaks`). Never throws: a missing plugin, a platform
/// error or an error reply all give null, and the UI keeps its plain slider / bar. Answers are kept in an
/// LRU (whole decodes only) and a request already running for the same key is shared.
class PeaksClient {
  PeaksClient({MethodChannel? channel})
      : _channel =
            channel ?? const MethodChannel('com.dailightstudio.echomic/peaks');

  static final PeaksClient instance = PeaksClient();

  final MethodChannel _channel;
  final LinkedHashMap<String, Peaks> _memory = LinkedHashMap();
  final Map<String, Future<Peaks?>> _inFlight = {};

  /// An MR file inside the app's MR folder (cached on disk by native).
  Future<Peaks?> forFile(String path) => _get(path, {'path': path});

  /// A file echo pick (`content://` or a temp `file://` copy); never cached on disk or in memory.
  Future<Peaks?> forUri(String uri) => _get(uri, {'uri': uri}, remember: false);

  /// Stops the request for [key] (the path or uri it was made with) and drops it from the shared requests.
  Future<void> cancel(String key) async {
    _inFlight.remove(key);
    try {
      await _channel.invokeMethod<void>('cancel', {'key': key});
    } on Object {
      // nothing is running natively, or there is no plugin
    }
  }

  /// Drops the memory copy of [key] (its file is gone or changed).
  void forget(String key) {
    _memory.remove(key);
    _inFlight.remove(key);
  }

  Future<Peaks?> _get(String key, Map<String, Object> args,
      {bool remember = true}) {
    final hit = remember ? _memory.remove(key) : null;
    if (hit != null) {
      _memory[key] = hit;
      return Future.value(hit);
    }
    final running = _inFlight[key];
    if (running != null) return running;
    late final Future<Peaks?> f;
    f = _ask({...args, 'count': kPeakCount}).then((p) {
      // forget / cancel while this ran: the answer is stale
      if (identical(_inFlight[key], f)) {
        _inFlight.remove(key);
        // a partial decode is not kept: the next ask gets another try at the whole file
        if (p != null && p.complete && remember) {
          _memory[key] = p;
          while (_memory.length > _kPeaksMemory) {
            _memory.remove(_memory.keys.first);
          }
        }
      }
      return p;
    });
    _inFlight[key] = f;
    return f;
  }

  Future<Peaks?> _ask(Map<String, Object> args) async {
    try {
      final r =
          await _channel.invokeMethod<Map<Object?, Object?>>('peaks', args);
      if (r == null || r['error'] != null) return null;
      final values = r['peaks'];
      final ms = r['durationMs'];
      if (values is! Uint8List || values.isEmpty || ms is! int) return null;
      // native says `complete: false` for a partial decode; a reply without the key is a whole one
      return Peaks(values, ms, complete: r['complete'] != false);
    } on Object {
      return null;
    }
  }
}

/// How long audio of [peaksMs] is next to a track [trackMs] long (1.0 when the lengths agree within 1%, or
/// either is unknown). The player's position is real decoded time, so a VBR file whose container estimate
/// ([trackMs]) differs from the decoded length ([peaksMs]) needs its bars scaled, or the playhead drifts:
/// below 1 the bars fill that share of the width, above 1 only the first `1 / span` of the peaks is drawn.
///
/// Null when the ratio is outside [kMinSpan]..[kMaxSpan]: the lengths disagree so much that the peaks do not
/// describe this track, and any bars would be mapped to the wrong time. The caller then shows no waveform (its
/// plain slider or bar); the ratio is never clamped into range.
double? peaksSpan(int trackMs, int peaksMs) {
  if (trackMs <= 0 || peaksMs <= 0) return 1;
  final s = peaksMs / trackMs;
  if ((s - 1).abs() < 0.01) return 1;
  return spanDrawable(s) ? s : null;
}

/// Bounds of [peaksSpan] and of [WaveformPainter.span].
const double kMinSpan = 0.05;
const double kMaxSpan = 20;

/// True for a span the painter can map to the right time (false for NaN too).
bool spanDrawable(double span) => span >= kMinSpan && span <= kMaxSpan;

/// Smallest bar height (of 1.0): a silent stretch still shows a dot.
const double kBarFloor = 0.08;

/// [peaks] resampled to [bars] heights in 0..1: the max of each range (or the nearest bucket when there are
/// fewer buckets than bars), scaled so the loudest bar is 1.0, never below [kBarFloor].
List<double> barsFor(Uint8List peaks, int bars) {
  if (bars <= 0 || peaks.isEmpty) return const [];
  final n = peaks.length;
  final raw = List<int>.filled(bars, 0);
  var top = 0;
  for (var i = 0; i < bars; i++) {
    final start = i * n ~/ bars;
    final end = (i + 1) * n ~/ bars;
    var m = peaks[start];
    for (var j = start + 1; j < end; j++) {
      if (peaks[j] > m) m = peaks[j];
    }
    raw[i] = m;
    if (m > top) top = m;
  }
  return [
    for (final v in raw) top == 0 ? kBarFloor : (v / top).clamp(kBarFloor, 1.0),
  ];
}

/// Draws [peaks] as rounded vertical bars centred on the middle line. Bars left of [progress] (0..1) take the
/// [played] gradient, the rest [unplayed]; a full-height [playhead] line sits at [progress]. The bars cover the
/// first [span] of the width when [span] is below 1 (the share of the track the audio the peaks were taken from
/// fills); above 1 the audio is longer than the track, so only the first `1 / span` of [peaks] is drawn.
/// [span] comes from [peaksSpan]; one that is not [spanDrawable] paints nothing rather than a wrong mapping.
class WaveformPainter extends CustomPainter {
  const WaveformPainter({
    required this.peaks,
    required this.progress,
    required this.unplayed,
    this.unplayedEdge,
    required this.playhead,
    this.played = kNeonGradient,
    this.barWidth = 3,
    this.gap = 2,
    this.span = 1,
  });

  final Uint8List peaks;
  final double progress;
  final List<Color> played;
  final Color unplayed;

  /// Hairline drawn around each unplayed bar, when set. A single flat colour cannot be 3:1
  /// against both the neon played bars and the dark background, so the bar is a dark body
  /// ([unplayed], 3:1 against the neon) with a light outline (3:1 against the background).
  final Color? unplayedEdge;
  final Color playhead;
  final double barWidth;
  final double gap;
  final double span;

  static const _edgeWidth = 0.8;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final sp = span;
    if (!spanDrawable(sp)) return;
    final bw = sp < 1 ? w * sp : w;
    // audio longer than the track: the track ends where the peaks have only got `1 / sp` of the way
    final shown = sp > 1 ? (peaks.length / sp).ceil().clamp(1, peaks.length) : peaks.length;
    final count = ((bw + gap) / (barWidth + gap)).floor();
    if (count <= 0 || h <= 0) return;
    final p = progress.isNaN ? 0.0 : progress.clamp(0.0, 1.0);
    final x = p * w;
    final bars = barsFor(Uint8List.sublistView(peaks, 0, shown), count);
    // the bars may not fill the width exactly: centre them
    final left = (bw - (count * barWidth + (count - 1) * gap)) / 2;
    final playedPaint = Paint()
      ..shader = LinearGradient(colors: played)
          .createShader(Rect.fromLTWH(0, 0, x < 1 ? 1 : x, h));
    final unplayedPaint = Paint()..color = unplayed;
    final edge = unplayedEdge;
    final edgePaint = edge == null
        ? null
        : (Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = _edgeWidth
          ..color = edge);
    final r = Radius.circular(barWidth / 2);
    for (var i = 0; i < bars.length; i++) {
      final bx = left + i * (barWidth + gap);
      final bh = (h * bars[i]).clamp(barWidth < h ? barWidth : h, h).toDouble();
      final rect = Rect.fromLTWH(bx, (h - bh) / 2, barWidth, bh);
      final isPlayed = bx + barWidth / 2 <= x;
      canvas.drawRRect(RRect.fromRectAndRadius(rect, r),
          isPlayed ? playedPaint : unplayedPaint);
      if (!isPlayed && edgePaint != null) {
        // Inset by half the stroke so the outline stays inside the bar's footprint.
        canvas.drawRRect(
            RRect.fromRectAndRadius(rect.deflate(_edgeWidth / 2), r),
            edgePaint);
      }
    }
    final lx = x.clamp(1.0, w - 1 < 1 ? 1.0 : w - 1);
    canvas.drawLine(
        Offset(lx, 0),
        Offset(lx, h),
        Paint()
          ..color = playhead
          ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(WaveformPainter old) =>
      !identical(old.peaks, peaks) ||
      old.progress != progress ||
      old.unplayed != unplayed ||
      old.unplayedEdge != unplayedEdge ||
      old.playhead != playhead ||
      !listEquals(old.played, played) ||
      old.barWidth != barWidth ||
      old.gap != gap ||
      old.span != span;
}
