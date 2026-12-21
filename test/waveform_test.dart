import 'dart:async';
import 'dart:math' as math;

import 'package:echomic/waveform.dart';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _ch = MethodChannel('com.dailightstudio.echomic/peaks');

Uint8List _u(List<int> v) => Uint8List.fromList(v);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  group('barsFor', () {
    test('downsampling keeps the max of each range', () {
      final bars = barsFor(_u([10, 50, 20, 100, 0, 0, 30, 10]), 4);
      expect(bars, [0.5, 1.0, kBarFloor, 0.3]);
    });

    test('upsampling repeats the nearest bucket', () {
      expect(barsFor(_u([100, 50]), 4), [1.0, 1.0, 0.5, 0.5]);
    });

    test('the loudest bar is 1.0 whatever the input level', () {
      expect(barsFor(_u([20, 10]), 2), [1.0, 0.5]);
      expect(barsFor(_u([255, 255, 255]), 3), [1.0, 1.0, 1.0]);
    });

    test('quiet and silent parts keep a floor', () {
      expect(barsFor(_u([255, 1, 0]), 3), [1.0, kBarFloor, kBarFloor]);
      expect(barsFor(_u([0, 0]), 2), [kBarFloor, kBarFloor]);
    });

    test('empty input or no bars give an empty list', () {
      expect(barsFor(Uint8List(0), 5), isEmpty);
      expect(barsFor(_u([1, 2]), 0), isEmpty);
      expect(barsFor(_u([1, 2]), -3), isEmpty);
    });

    test('every bar is in the floor..1 range for real sizes', () {
      final p = Uint8List.fromList([for (var i = 0; i < kPeakCount; i++) i]);
      for (final n in [1, 7, 53, 70, 160, 400]) {
        final bars = barsFor(p, n);
        expect(bars, hasLength(n));
        expect(bars.every((b) => b >= kBarFloor && b <= 1.0), isTrue);
      }
    });
  });

  group('PeaksClient', () {
    late List<MethodCall> calls;
    late Future<Object?> Function(MethodCall) reply;

    Map<String, Object> ok([int v = 100]) => {
          'peaks': Uint8List.fromList(List.filled(kPeakCount, v)),
          'durationMs': 5000,
          'cached': false,
        };

    setUp(() {
      calls = [];
      reply = (_) async => ok();
      messenger.setMockMethodCallHandler(_ch, (c) {
        calls.add(c);
        return reply(c);
      });
    });
    tearDown(() => messenger.setMockMethodCallHandler(_ch, null));

    List<MethodCall> peaksCalls() =>
        calls.where((c) => c.method == 'peaks').toList();

    test('a second call is served from memory', () async {
      final c = PeaksClient(channel: _ch);
      final a = await c.forFile('/mr/a.mp3');
      final b = await c.forFile('/mr/a.mp3');
      expect(a, isNotNull);
      expect(identical(a, b), isTrue);
      expect(a!.durationMs, 5000);
      expect(a.complete, isTrue, reason: 'a reply without the key is whole');
      expect(a.values, hasLength(kPeakCount));
      expect(peaksCalls(), hasLength(1));
      expect(peaksCalls().single.arguments,
          {'path': '/mr/a.mp3', 'count': kPeakCount});
    });

    test('a uri goes out as uri', () async {
      final c = PeaksClient(channel: _ch);
      await c.forUri('content://x');
      expect(peaksCalls().single.arguments,
          {'uri': 'content://x', 'count': kPeakCount});
    });

    test('a uri is asked again every time (its file can change)', () async {
      final c = PeaksClient(channel: _ch);
      await c.forUri('file:///inbox/pick.m4a');
      await c.forUri('file:///inbox/pick.m4a');
      expect(peaksCalls(), hasLength(2));
    });

    test('peaksSpan: 1 when the lengths agree or are unknown, else the share',
        () {
      expect(peaksSpan(90000, 90000), 1);
      expect(peaksSpan(90000, 89500), 1);
      expect(peaksSpan(90000, 72000), closeTo(0.8, 1e-9));
      // audio longer than the track: above 1, the painter draws only the first 1 / span of the peaks
      expect(peaksSpan(90000, 108000), closeTo(1.2, 1e-9));
      expect(peaksSpan(200000, 240000), closeTo(1.2, 1e-9));
      expect(peaksSpan(0, 72000), 1);
      expect(peaksSpan(90000, 0), 1);
    });

    test('peaksSpan: no span outside the bounds (never clamped into them)',
        () {
      expect(peaksSpan(100000, 2000000), kMaxSpan);
      expect(peaksSpan(100000, 2000001), isNull);
      expect(peaksSpan(1000, 90000000), isNull);
      expect(peaksSpan(100000, 5000), kMinSpan);
      expect(peaksSpan(100000, 4999), isNull);
    });

    test('a partial decode is handed out but not kept in memory', () async {
      reply = (_) async => {...ok(), 'complete': false};
      final c = PeaksClient(channel: _ch);
      final a = await c.forFile('/mr/cut.mp3');
      expect(a!.complete, isFalse);
      // the next ask gets the whole file
      reply = (_) async => {...ok(7), 'complete': true, 'durationMs': 9000};
      final b = await c.forFile('/mr/cut.mp3');
      expect(peaksCalls(), hasLength(2));
      expect(b!.durationMs, 9000);
      expect(b.complete, isTrue);
      await c.forFile('/mr/cut.mp3');
      expect(peaksCalls(), hasLength(2), reason: 'a whole decode is kept');
    });

    test('concurrent calls share one native call', () async {
      final c = PeaksClient(channel: _ch);
      final r = await Future.wait([c.forFile('/m'), c.forFile('/m')]);
      expect(identical(r[0], r[1]), isTrue);
      expect(peaksCalls(), hasLength(1));
    });

    test('forget forces a new native call', () async {
      final c = PeaksClient(channel: _ch);
      await c.forFile('/m');
      c.forget('/m');
      await c.forFile('/m');
      expect(peaksCalls(), hasLength(2));
    });

    test('an answer that lands after forget is not kept', () async {
      final slow = Completer<Object?>();
      reply = (_) => slow.future;
      final c = PeaksClient(channel: _ch);
      final f = c.forFile('/m');
      await Future<void>.delayed(Duration.zero);
      c.forget('/m');
      slow.complete(ok());
      expect(await f, isNotNull);
      reply = (_) async => ok();
      await c.forFile('/m');
      expect(peaksCalls(), hasLength(2));
    });

    test('an error map gives null and is not cached', () async {
      reply = (_) async => {'error': 'unreadable'};
      final c = PeaksClient(channel: _ch);
      expect(await c.forFile('/m'), isNull);
      reply = (_) async => ok();
      expect(await c.forFile('/m'), isNotNull);
      expect(peaksCalls(), hasLength(2));
    });

    test('a platform error, a bad reply or no plugin all give null', () async {
      final c = PeaksClient(channel: _ch);
      reply = (_) async => throw PlatformException(code: 'x');
      expect(await c.forFile('/a'), isNull);
      reply = (_) async => {'peaks': 'nope', 'durationMs': 1};
      expect(await c.forFile('/b'), isNull);
      reply = (_) async => null;
      expect(await c.forFile('/c'), isNull);

      messenger.setMockMethodCallHandler(_ch, null);
      expect(await c.forFile('/d'), isNull); // MissingPluginException
      await c.cancel('/d'); // does not throw either
    });

    test('cancel sends the key and drops the running request', () async {
      final slow = Completer<Object?>();
      reply = (c) => c.method == 'peaks' ? slow.future : Future.value(null);
      final c = PeaksClient(channel: _ch);
      final f = c.forFile('/m');
      await Future<void>.delayed(Duration.zero);
      await c.cancel('/m');
      expect(calls.last.method, 'cancel');
      expect(calls.last.arguments, {'key': '/m'});
      slow.complete({'error': 'cancelled'});
      expect(await f, isNull);
    });

    test('memory keeps the 8 most recent entries', () async {
      final c = PeaksClient(channel: _ch);
      for (var i = 0; i < 9; i++) {
        await c.forFile('/$i');
      }
      calls.clear();
      await c.forFile('/8');
      expect(peaksCalls(), isEmpty);
      await c.forFile('/0'); // evicted
      expect(peaksCalls(), hasLength(1));
    });
  });

  group('WaveformPainter', () {
    // span > 1 (decoded audio longer than the track): the first half of the peaks is loud, the second silent;
    // the track ends where the audio is half way, so only loud bars may be drawn.
    test('span above 1 draws only the first 1 / span of the peaks', () {
      final p = _u([
        ...List.filled(kPeakCount ~/ 2, 255),
        ...List.filled(kPeakCount ~/ 2, 10),
      ]);
      List<double> heights(double span) {
        final rec = _BarRecorder();
        WaveformPainter(
          peaks: p,
          progress: 0.5,
          span: span,
          unplayed: Colors.grey,
          playhead: Colors.white,
        ).paint(rec, const Size(300, 56));
        return rec.heights;
      }

      final whole = heights(1);
      expect(whole.reduce(math.min), lessThan(56 * 0.5),
          reason: 'span 1 shows the quiet half too');
      final cut = heights(2);
      expect(cut, isNotEmpty);
      expect(cut.every((h) => h == 56), isTrue,
          reason: 'only the loud first half is drawn');
      // the bars still fill the width
      expect(cut.length, whole.length);
    });

    test('a span outside the bounds paints nothing, not a wrong mapping', () {
      for (final span in [kMaxSpan + 1, 400.0, kMinSpan / 2, 0.0, double.nan]) {
        final rec = _BarRecorder();
        WaveformPainter(
          peaks: _u(List.filled(kPeakCount, 200)),
          progress: 0.5,
          span: span,
          unplayed: Colors.grey,
          playhead: Colors.white,
        ).paint(rec, const Size(300, 56));
        expect(rec.heights, isEmpty, reason: 'span $span');
        expect(rec.lines, 0, reason: 'span $span');
      }
    });

    final peaks = _u(List.generate(kPeakCount, (i) => i % 256));
    WaveformPainter make({
      Uint8List? p,
      double progress = 0.5,
      Color unplayed = Colors.grey,
    }) =>
        WaveformPainter(
            peaks: p ?? peaks,
            progress: progress,
            unplayed: unplayed,
            playhead: Colors.white);

    test('shouldRepaint follows peaks identity, progress and colours', () {
      final a = make();
      expect(a.shouldRepaint(make()), isFalse);
      expect(a.shouldRepaint(make(progress: 0.6)), isTrue);
      expect(a.shouldRepaint(make(unplayed: Colors.red)), isTrue);
      expect(a.shouldRepaint(make(p: _u(List.of(peaks)))), isTrue);
    });

    test('paints at 300x56, at the edges and at a zero width, without throwing',
        () {
      for (final size in const [Size(300, 56), Size(0, 56), Size(4, 56)]) {
        for (final progress in [0.0, 0.5, 1.0, double.nan]) {
          final rec = ui.PictureRecorder();
          make(progress: progress).paint(Canvas(rec), size);
          rec.endRecording().dispose();
        }
      }
    });
  });
}

/// Records the height of every bar a painter draws (everything else is ignored).
class _BarRecorder implements Canvas {
  final heights = <double>[];
  var lines = 0;

  @override
  void drawRRect(RRect rrect, Paint paint) => heights.add(rrect.height);

  @override
  void drawLine(Offset p1, Offset p2, Paint paint) => lines++;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
