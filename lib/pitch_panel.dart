import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'pitch.dart';
import 'ui_colors.dart';

/// Number of semitones shown above and below the graph centre.
const double kPitchGraphSpan = 12;

/// Y centre of the graph: median of the voiced values, or null if none.
double? pitchGraphCenter(List<double?> values) {
  final voiced = values.whereType<double>().where((v) => v.isFinite).toList()
    ..sort();
  if (voiced.isEmpty) return null;
  return voiced[voiced.length ~/ 2];
}

/// Polyline segments in pixel space for [values] (oldest first); an unvoiced
/// (null) sample ends the current segment so the line has a gap there.
/// The newest sample sits at the right edge, so a part-filled history grows in
/// from the right.
List<List<Offset>> pitchGraphSegments(
    List<double?> values, int capacity, Size size) {
  assert(capacity > 1);
  final center = pitchGraphCenter(values);
  if (center == null) return const [];
  final segments = <List<Offset>>[];
  var current = <Offset>[];
  final offset = capacity - values.length;
  for (var i = 0; i < values.length; i++) {
    final v = values[i];
    if (v == null || !v.isFinite) {
      if (current.isNotEmpty) segments.add(current);
      current = <Offset>[];
      continue;
    }
    final x = (offset + i) / (capacity - 1) * size.width;
    final t = ((v - center) / kPitchGraphSpan).clamp(-1.0, 1.0);
    current.add(Offset(x, size.height / 2 - t * size.height / 2));
  }
  if (current.isNotEmpty) segments.add(current);
  return segments;
}

/// Current sung note (도레미 + letter) and a graph of the last few seconds.
class PitchPanel extends StatefulWidget {
  const PitchPanel({
    super.key,
    required this.current,
    required this.history,
    required this.tick,
  });

  /// Smoothed fractional MIDI note, null when nothing is being sung.
  final ValueListenable<double?> current;
  final PitchHistory history;

  /// Notifies when [history] changed.
  final Listenable tick;

  @override
  State<PitchPanel> createState() => _PitchPanelState();
}

class _PitchPanelState extends State<PitchPanel> {
  // The idle hint teaches what the panel does; it goes with the first note of the session and does not
  // come back on every silent frame between phrases.
  bool _heard = false;

  ValueListenable<double?> get current => widget.current;
  PitchHistory get history => widget.history;
  Listenable get tick => widget.tick;

  @override
  void initState() {
    super.initState();
    _heard = current.value != null;
    if (!_heard) current.addListener(_onPitch);
  }

  @override
  void didUpdateWidget(PitchPanel old) {
    super.didUpdateWidget(old);
    if (old.current != current) {
      old.current.removeListener(_onPitch);
      _heard = current.value != null;
      if (!_heard) current.addListener(_onPitch);
    }
  }

  void _onPitch() {
    if (current.value == null) return;
    current.removeListener(_onPitch);
    setState(() => _heard = true);
  }

  @override
  void dispose() {
    current.removeListener(_onPitch);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    final koreanStyle = tt.headlineLarge?.copyWith(fontWeight: FontWeight.w700);
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Semantics(
                    header: true, child: Text('음정', style: tt.titleMedium)),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _heard ? ' ' : '노래하면 음이 표시돼요',
                    key: const Key('pitchIdleHint'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                SizedBox(
                  width: 88,
                  child: ValueListenableBuilder<double?>(
                    valueListenable: current,
                    builder: (_, midi, __) {
                      final note = noteFromMidi(midi);
                      return Semantics(
                        label: note == null ? '음정 없음' : '현재 음 ${note.display}',
                        excludeSemantics: true,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // Scaled to fit the column; the invisible "도#" fixes
                            // the scale so the card height does not change per
                            // note at large text sizes.
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  Opacity(
                                      opacity: 0,
                                      child: Text('도#',
                                          maxLines: 1,
                                          softWrap: false,
                                          style: koreanStyle)),
                                  Text(note?.korean ?? '–',
                                      key: const Key('pitchKorean'),
                                      maxLines: 1,
                                      softWrap: false,
                                      style: koreanStyle),
                                ],
                              ),
                            ),
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                  note == null
                                      ? ' '
                                      : '${note.letter}${note.octave}',
                                  key: const Key('pitchLetter'),
                                  maxLines: 1,
                                  softWrap: false,
                                  style: tt.bodyMedium),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
                Expanded(
                  child: SizedBox(
                    height: 72,
                    child: ExcludeSemantics(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          key: const Key('pitchGraph'),
                          painter: PitchGraphPainter(history, repaint: tick),
                          size: Size.infinite,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

@visibleForTesting
class PitchGraphPainter extends CustomPainter {
  PitchGraphPainter(this.history, {required Listenable repaint})
      : super(repaint: repaint);

  final PitchHistory history;

  @override
  void paint(Canvas canvas, Size size) {
    final values = history.values;
    final center = pitchGraphCenter(values);
    final grid = Paint()
      ..color = Colors.white.withValues(alpha: 0.08)
      ..strokeWidth = 1;
    final cGrid = Paint()
      ..color = Colors.white.withValues(alpha: 0.22)
      ..strokeWidth = 1;
    if (center == null) {
      canvas.drawLine(Offset(0, size.height / 2),
          Offset(size.width, size.height / 2), grid);
      return;
    }
    final perSemitone = size.height / 2 / kPitchGraphSpan;
    final first = (center - kPitchGraphSpan).ceil();
    final last = (center + kPitchGraphSpan).floor();
    for (var m = first; m <= last; m++) {
      final y = size.height / 2 - (m - center) * perSemitone;
      canvas.drawLine(
          Offset(0, y), Offset(size.width, y), m % 12 == 0 ? cGrid : grid);
    }
    final line = Paint()
      ..color = kNeonA
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    for (final seg in pitchGraphSegments(values, history.capacity, size)) {
      if (seg.length == 1) {
        canvas.drawCircle(seg.first, 1.5, line..style = PaintingStyle.fill);
        line.style = PaintingStyle.stroke;
        continue;
      }
      final path = Path()..moveTo(seg.first.dx, seg.first.dy);
      for (final p in seg.skip(1)) {
        path.lineTo(p.dx, p.dy);
      }
      canvas.drawPath(path, line);
    }
  }

  @override
  bool shouldRepaint(PitchGraphPainter old) => old.history != history;
}
