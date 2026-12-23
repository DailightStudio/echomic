import 'dart:async';
import 'dart:io';

import 'package:echomic/ads.dart';
import 'package:echomic/analytics.dart';
import 'package:echomic/file_echo.dart';
import 'package:echomic/premium.dart';
import 'package:echomic/recordings_screen.dart';
import 'package:echomic/ui_colors.dart';
import 'package:echomic/waveform.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'contrast.dart';

const _echoChannel = MethodChannel('com.dailightstudio.echomic/file_echo');
const _echoEvents = EventChannel('com.dailightstudio.echomic/file_echo_events');
const _importChannel = MethodChannel('com.dailightstudio.echomic/mr_import');
const _audioChannel = MethodChannel('com.dailightstudio.echomic/audio');
const _peaksChannel = MethodChannel('com.dailightstudio.echomic/peaks');

const _players = [
  MethodChannel('xyz.luan/audioplayers'),
  MethodChannel('xyz.luan/audioplayers.global'),
];
const _playerEvents = EventChannel('xyz.luan/audioplayers.global/events');

const _presets = [
  FileEchoPreset('노래방', 120, 0.35, 0.25),
  FileEchoPreset('빈티지', 300, 0.45, 0.25, tone: 0.7, premium: true),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  group('helpers', () {
    test('maxSeconds follows premium', () {
      expect(fileEchoMaxSeconds(false), 60);
      expect(fileEchoMaxSeconds(true), 600);
    });

    test('tooLong needs a known length over the limit', () {
      expect(fileEchoTooLong(180000, 60), isTrue);
      expect(fileEchoTooLong(60000, 60), isFalse);
      expect(fileEchoTooLong(null, 60), isFalse);
      expect(fileEchoTooLong(700000, 600), isTrue);
    });

    group('FileEchoLength, the one length of the flow', () {
      Peaks peaks(int ms, {bool complete = true}) =>
          Peaks(Uint8List(160), ms, complete: complete);

      test('without peaks it is the metadata, or unknown', () {
        expect(FileEchoLength(58000, null).ms, 58000);
        expect(FileEchoLength(58000, null).span, isNull);
        expect(FileEchoLength(null, null).ms, isNull);
        expect(FileEchoLength(null, null).tooLong(60), isFalse);
        expect(FileEchoLength(null, null).covered(60), 1);
        expect(FileEchoLength(null, null).bucket, 'unknown');
        // peaks without a length say nothing
        expect(FileEchoLength(58000, peaks(0)).ms, 58000);
        expect(FileEchoLength(58000, peaks(0)).span, isNull);
      });

      // Waveform round 6, items 4 and 5: the render is told the length only when a whole decode counted it.
      test('only a whole decode is a decoded length', () {
        expect(FileEchoLength(58000, peaks(66000)).decodedMs, 66000);
        expect(FileEchoLength(null, peaks(66000)).decodedMs, 66000);
        expect(FileEchoLength(58000, null).decodedMs, isNull);
        expect(FileEchoLength(58000, peaks(0)).decodedMs, isNull);
        expect(FileEchoLength(58000, peaks(50000, complete: false)).decodedMs,
            isNull);
        expect(FileEchoLength(40000, peaks(50000, complete: false)).decodedMs,
            isNull);
      });

      test('a whole decode is the length, whatever the metadata says', () {
        for (final meta in [58000, 66000, 700000, 0, null]) {
          final l = FileEchoLength(meta, peaks(66000));
          expect(l.ms, 66000, reason: '$meta');
          expect(l.span, 1, reason: '$meta: the bar is the whole decoded file');
          expect(l.tooLong(60), isTrue, reason: '$meta');
          expect(l.covered(60), closeTo(60 / 66, 1e-12), reason: '$meta');
          expect(l.bucket, '1-3m', reason: '$meta');
        }
        final short = FileEchoLength(62000, peaks(58000));
        expect(short.tooLong(60), isFalse);
        expect(short.covered(60), 1);
        expect(short.bucket, '<1m');
      });

      // every rule agrees with the render: it cuts at maxSeconds of decoded audio
      test('the cap decision is the render cut, to the millisecond', () {
        expect(FileEchoLength(null, peaks(60000)).tooLong(60), isFalse);
        expect(FileEchoLength(null, peaks(60001)).tooLong(60), isTrue);
        expect(FileEchoLength(null, peaks(600001)).tooLong(600), isTrue);
      });

      test('a partial decode only raises the metadata, and fills its share',
          () {
        final l = FileEchoLength(200000, peaks(50000, complete: false));
        expect(l.ms, 200000);
        expect(l.span, closeTo(0.25, 1e-12));
        // decoded further than the metadata claims: at least that long, bars to the end
        final over = FileEchoLength(40000, peaks(50000, complete: false));
        expect(over.ms, 50000);
        expect(over.span, 1);
        // too little of the file to draw, or no length to set it against: no waveform
        expect(
            FileEchoLength(600000, peaks(1000, complete: false)).span, isNull);
        expect(FileEchoLength(600000, peaks(1000, complete: false)).ms, 600000);
        final unknown = FileEchoLength(null, peaks(50000, complete: false));
        expect(unknown.ms, isNull);
        expect(unknown.span, isNull);
      });
    });

    test('len bucket boundaries', () {
      String b(int? s) => fileEchoLenBucket(s == null ? null : s * 1000);
      expect(b(null), 'unknown');
      expect(b(59), '<1m');
      expect(b(60), '1-3m');
      expect(b(179), '1-3m');
      expect(b(180), '3-6m');
      expect(b(359), '3-6m');
      expect(b(360), '6-10m');
      expect(b(599), '6-10m');
      expect(b(600), '10m+');
    });

    test('output title shows the source name', () {
      expect(fileEchoTitle('echo_My Song'), 'My Song (에코)');
      expect(fileEchoTitle('echo_My Song_2'), 'My Song_2 (에코)');
      expect(fileEchoTitle('echo_'), isNull);
      expect(fileEchoTitle('20260101_101010'), isNull);
      expect(fileEchoTitle('my echo_x'), isNull);
    });

    test('a typed name cannot take the render prefix', () {
      // Renames are refused when this is true, so `echo_*` stays ours.
      expect(fileEchoNameReserved('echo_mine'), isTrue);
      expect(fileEchoNameReserved('echo_'), isTrue);
      expect(fileEchoNameReserved('my echo_x'), isFalse);
      expect(fileEchoNameReserved('echo'), isFalse);
    });

    test('clock', () => expect(fileEchoClock(185000), '3:05'));
  });

  group('FileEchoSheet partial decode', () {
    const ch = MethodChannel('test/file_echo_partial');
    tearDown(() => messenger.setMockMethodCallHandler(ch, null));

    testWidgets('the bars fill only the decoded share of the metadata length',
        (t) async {
      Premium.reset();
      messenger.setMockMethodCallHandler(ch, (c) async {
        if (c.method != 'peaks') return null;
        return {
          'peaks': Uint8List.fromList(List.filled(160, 200)),
          'durationMs': 51000,
          'cached': false,
          'complete': false,
        };
      });
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: FileEchoSheet(
            name: 'cut.mp3',
            durationMs: 204000,
            presets: _presets,
            selected: 0,
            uri: 'file:///cut.mp3',
            peaks: PeaksClient(channel: ch),
          ),
        ),
      ));
      await t.pump();
      final p = t
          .widget<CustomPaint>(find.byWidgetPredicate(
              (w) => w is CustomPaint && w.painter is WaveformPainter))
          .painter! as WaveformPainter;
      expect(p.span, closeTo(0.25, 1e-9));
      expect(p.progress, closeTo(60000 / 204000, 1e-9));
      expect(find.text('3:24'), findsOneWidget);
    });
  });

  group('FileEcho client', () {
    tearDown(() {
      messenger.setMockMethodCallHandler(_echoChannel, null);
      Analytics.logTap = null;
    });

    test('supported is false without the native plugin', () async {
      expect(await FileEcho.instance.supported, isFalse);
      messenger.setMockMethodCallHandler(
          _echoChannel, (c) async => throw PlatformException(code: 'x'));
      expect(await FileEcho.instance.supported, isFalse);
      messenger.setMockMethodCallHandler(_echoChannel, (c) async => true);
      expect(await FileEcho.instance.supported, isTrue);
    });

    test('render sends the preset and maps a refusal to its code', () async {
      MethodCall? seen;
      messenger.setMockMethodCallHandler(_echoChannel, (c) async {
        seen = c;
        return true;
      });
      expect(
          await FileEcho.instance.render(
              uri: 'content://a/1', maxSeconds: 60, preset: _presets[1]),
          isNull);
      expect(seen!.method, 'render');
      expect(seen!.arguments, {
        'uri': 'content://a/1',
        'maxSeconds': 60,
        'delayMs': 300.0,
        'feedback': 0.45,
        'tone': 0.7,
        'reverbMix': 0.25,
      });
      await FileEcho.instance.render(
          uri: 'content://a/1',
          maxSeconds: 60,
          preset: _presets[1],
          decodedMs: 66000);
      expect(seen!.arguments['decodedMs'], 66000);
      messenger.setMockMethodCallHandler(
          _echoChannel, (c) async => throw PlatformException(code: 'busy'));
      expect(
          await FileEcho.instance.render(
              uri: 'content://a/1', maxSeconds: 60, preset: _presets[0]),
          'busy');
    });

    test('discardPicked sends the uri and never throws', () async {
      MethodCall? seen;
      messenger.setMockMethodCallHandler(_echoChannel, (c) async {
        seen = c;
        return true;
      });
      await FileEcho.instance.discardPicked('file:///tmp/a.wav');
      expect(seen!.method, 'discardPicked');
      expect(seen!.arguments, {'uri': 'file:///tmp/a.wav'});
      messenger.setMockMethodCallHandler(
          _echoChannel, (c) async => throw PlatformException(code: 'x'));
      await FileEcho.instance.discardPicked('file:///tmp/a.wav');
      messenger.setMockMethodCallHandler(_echoChannel, null);
      await FileEcho.instance.discardPicked('file:///tmp/a.wav');
    });

    test('analytics event carries result, bucket and premium flag', () {
      final logged = <String, Map<String, Object>>{};
      Analytics.logTap = (n, p) => logged[n] = p;
      Analytics.fileEcho('done', '1-3m', true);
      expect(logged['file_echo'],
          {'file_echo_result': 'done', 'len_bucket': '1-3m', 'premium': 1});
    });
  });

  group('recordings screen entry', () {
    late Directory dir;
    final calls = <MethodCall>[];

    setUp(() {
      Premium.reset();
      calls.clear();
      dir = Directory.systemTemp.createTempSync('file_echo_test');
      messenger.setMockMethodCallHandler(_audioChannel, (c) async {
        if (c.method == 'recordingsDir') return dir.path;
        return null;
      });
      // The list owns an audioplayers player; the plugin is not there in tests.
      for (final c in _players) {
        messenger.setMockMethodCallHandler(c, (_) async => null);
      }
      messenger.setMockStreamHandler(
          _playerEvents, MockStreamHandler.inline(onListen: (_, __) {}));
    });

    tearDown(() {
      for (final ch in [
        _echoChannel,
        _importChannel,
        _audioChannel,
        ..._players,
      ]) {
        messenger.setMockMethodCallHandler(ch, null);
      }
      messenger.setMockStreamHandler(_echoEvents, null);
      messenger.setMockStreamHandler(_playerEvents, null);
      Analytics.logTap = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows: the duration probe may still hold the file.
      }
    });

    // Real IO (the directory listing) needs wall-clock time inside testWidgets.
    Future<void> settle(WidgetTester t) async {
      for (var i = 0; i < 40; i++) {
        if (i >= 3 &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty) {
          break;
        }
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 60)));
        await t.pump(const Duration(milliseconds: 50));
        // The player's own event channel has no host here: expected noise.
        while (t.takeException() != null) {}
      }
      await t
          .pump(const Duration(milliseconds: 400)); // route / sheet animation
    }

    Future<void> mount(WidgetTester t,
        {bool supported = true,
        int durationMs = 180000,
        int otherFiles = 0,
        Completer<void>? renderGate,
        bool pushed = false,
        bool autoAdd = false}) async {
      for (var i = 0; i < otherFiles; i++) {
        // Sorts above `echo_Song`, so the new file ends up at the bottom.
        File('${dir.path}/zz_${i.toString().padLeft(3, '0')}.wav')
            .writeAsBytesSync(List.filled(64, 0));
      }
      messenger.setMockMethodCallHandler(_echoChannel, (c) async {
        calls.add(c);
        switch (c.method) {
          case 'supported':
            if (!supported) throw MissingPluginException();
            return true;
          case 'render':
            if (renderGate != null) {
              await renderGate.future;
              return true;
            }
            // The result lands in the recordings directory, then `done`.
            File('${dir.path}/echo_Song.wav')
                .writeAsBytesSync(List.filled(64, 0));
            Future<void>.delayed(const Duration(milliseconds: 20), () {
              messenger.handlePlatformMessage(
                  _echoEvents.name,
                  const StandardMethodCodec().encodeSuccessEnvelope(
                      {'type': 'done', 'path': '${dir.path}/echo_Song.wav'}),
                  (_) {});
            });
            return true;
        }
        return null;
      });
      messenger.setMockMethodCallHandler(_importChannel, (c) async {
        if (c.method == 'pickUri') {
          return {
            'uri': 'content://x/1',
            'name': 'Song.mp3',
            'durationMs': durationMs,
          };
        }
        return null;
      });
      messenger.setMockStreamHandler(
          _echoEvents, MockStreamHandler.inline(onListen: (a, sink) {}));
      final screen = RecordingsScreen(
          echoPresets: _presets, echoSelected: 0, autoAddEcho: autoAdd);
      await t.pumpWidget(MaterialApp(
          home: pushed
              ? Builder(
                  builder: (c) => TextButton(
                      onPressed: () => Navigator.of(c).push(
                          MaterialPageRoute<void>(builder: (_) => screen)),
                      child: const Text('open')))
              : screen));
      if (pushed) await t.tap(find.text('open'));
      await settle(t);
    }

    testWidgets('hidden when the native side does not answer', (t) async {
      await mount(t, supported: false);
      expect(find.text('파일에 에코 넣기'), findsNothing);
    });

    testWidgets('empty state offers the entry', (t) async {
      await mount(t);
      expect(find.text('저장된 녹음이 없습니다.'), findsOneWidget);
      expect(find.text('파일에 에코 넣기'), findsOneWidget);
    });

    testWidgets('autoAddEcho opens the picker flow once, without a tap',
        (t) async {
      await mount(t, autoAdd: true);
      expect(find.text('처음 1분만 만들기'), findsOneWidget);
    });

    testWidgets('free user with a 3-minute file gets the 1-minute choice',
        (t) async {
      final logged = <String, Map<String, Object>>{};
      Analytics.logTap = (n, p) => logged[n] = p;
      await mount(t);
      await t.tap(find.text('파일에 에코 넣기'));
      await settle(t);
      expect(find.text('처음 1분만 만들기'), findsOneWidget);
      expect(find.text('프리미엄으로 전체 만들기'), findsOneWidget);
      expect(find.text('만들기'), findsNothing);
      expect(find.textContaining('3:00'), findsOneWidget);
      // The range bar's labels: start, the free cut-off, the whole file.
      expect(find.text('0:00'), findsOneWidget);
      expect(find.text('1:00'), findsOneWidget);

      await t.tap(find.text('처음 1분만 만들기'));
      for (var i = 0;
          i < 20 && find.text('Song (에코)').evaluate().isEmpty;
          i++) {
        await settle(t);
      }
      final render = calls.firstWhere((c) => c.method == 'render');
      expect(render.arguments['maxSeconds'], 60);
      expect(render.arguments['uri'], 'content://x/1');
      expect((render.arguments as Map).containsKey('decodedMs'), isFalse,
          reason: 'only the metadata is known: no decoded length to tell');
      expect(logged['file_echo'],
          {'file_echo_result': 'done', 'len_bucket': '3-6m', 'premium': 0});
      // Reloaded: the new file is listed under its source name.
      expect(find.text('Song (에코)'), findsOneWidget);
      expect(find.text('공유'), findsOneWidget);
      // The notice has an action and still closes by itself, after 8 s.
      final share = find.widgetWithText(SnackBarAction, '공유');
      var shown = 0;
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(seconds: 1));
        if (share.hitTestable().evaluate().isNotEmpty) shown++;
      }
      expect(shown, lessThanOrEqualTo(8), reason: 'seconds still up, of 20');
      expect(share, findsNothing);
    });

    // One length end to end: the sheet's rule and the GA bucket follow the decoded 66 s (the length the
    // native cut at maxSeconds works on), not the 58 s of the picker's metadata.
    testWidgets(
        'the decoded length, not the metadata, decides the cap and bucket',
        (t) async {
      final logged = <String, Map<String, Object>>{};
      Analytics.logTap = (n, p) => logged[n] = p;
      messenger.setMockMethodCallHandler(_peaksChannel, (c) async {
        if (c.method != 'peaks') return null;
        return {
          'peaks': Uint8List.fromList(List.filled(160, 200)),
          'durationMs': 66000,
          'cached': false,
          'complete': true,
        };
      });
      addTearDown(
          () => messenger.setMockMethodCallHandler(_peaksChannel, null));
      await mount(t, durationMs: 58000);
      await t.tap(find.text('파일에 에코 넣기'));
      await settle(t);
      expect(find.text('1:06'), findsOneWidget);
      expect(find.text('만들기'), findsNothing);
      await t.tap(find.text('처음 1분만 만들기'));
      for (var i = 0;
          i < 20 && find.text('Song (에코)').evaluate().isEmpty;
          i++) {
        await settle(t);
      }
      final render = calls.firstWhere((c) => c.method == 'render');
      expect(render.arguments['maxSeconds'], 60);
      // Round 6: the render is told the 66 s, so its progress and its space check go by them too.
      expect(render.arguments['decodedMs'], 66000);
      expect(logged['file_echo'],
          {'file_echo_result': 'done', 'len_bucket': '1-3m', 'premium': 0});
    });

    testWidgets('premium renders the whole 3-minute file up to 10 minutes',
        (t) async {
      Ads.removed.value = true;
      addTearDown(() => Ads.removed.value = false);
      await mount(t);
      await t.tap(find.text('파일에 에코 넣기'));
      await settle(t);
      expect(find.text('처음 1분만 만들기'), findsNothing);
      await t.tap(find.text('만들기'));
      await settle(t);
      final render = calls.firstWhere((c) => c.method == 'render');
      expect(render.arguments['maxSeconds'], 600);
    });

    testWidgets('dismissing the style sheet discards the picker copy',
        (t) async {
      await mount(t, durationMs: 30000);
      await t.tap(find.text('파일에 에코 넣기'));
      await settle(t);
      expect(find.text('만들기'), findsOneWidget);
      Navigator.of(t.element(find.text('만들기'))).pop();
      await settle(t);
      final discard = calls.where((c) => c.method == 'discardPicked');
      expect(discard.map((c) => c.arguments), [
        {'uri': 'content://x/1'}
      ]);
      expect(calls.any((c) => c.method == 'render'), isFalse);
    });

    testWidgets('a short file needs no choice', (t) async {
      await mount(t, durationMs: 30000);
      await t.tap(find.text('파일에 에코 넣기'));
      await settle(t);
      expect(find.text('처음 1분만 만들기'), findsNothing);
      expect(find.text('만들기'), findsOneWidget);
    });

    // Leaving the list while the native render is starting: no dialog over
    // the previous screen, the render is cancelled, the event is logged.
    for (final settled in [true, false]) {
      testWidgets(
          'leaving the list during render start cancels it '
          '(${settled ? 'unmounted' : 'still animating out'})', (t) async {
        final logged = <String, Map<String, Object>>{};
        Analytics.logTap = (n, p) => logged[n] = p;
        final gate = Completer<void>();
        await mount(t, durationMs: 30000, renderGate: gate, pushed: true);
        await t.tap(find.text('파일에 에코 넣기'));
        await settle(t);
        await t.tap(find.text('만들기'));
        await t.pump(const Duration(milliseconds: 100));
        expect(calls.any((c) => c.method == 'render'), isTrue);

        Navigator.of(t.element(find.byType(RecordingsScreen))).pop();
        await t.pump(settled
            ? const Duration(seconds: 1)
            : const Duration(milliseconds: 50));
        gate.complete();
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 60)));
        await t.pump(const Duration(milliseconds: 50));
        await t.pump(const Duration(seconds: 1));

        expect(t.takeException(), isNull);
        expect(find.text('에코 넣는 중'), findsNothing);
        expect(calls.any((c) => c.method == 'cancel'), isTrue);
        expect(logged['file_echo']?['file_echo_result'], 'cancel');
      });
    }

    testWidgets('the new file is scrolled into view when its row is not built',
        (t) async {
      await mount(t, durationMs: 30000, otherFiles: 40);
      expect(find.text('Song (에코)'), findsNothing);
      await t.tap(find.text('파일에 에코 넣기'));
      await settle(t);
      await t.tap(find.text('만들기'));
      for (var i = 0;
          i < 20 && find.text('Song (에코)').evaluate().isEmpty;
          i++) {
        await settle(t);
      }
      await t.pump(const Duration(milliseconds: 500));
      final row = find.text('Song (에코)');
      expect(row, findsOneWidget);
      final y = t.getCenter(row).dy;
      expect(y, inInclusiveRange(0, t.view.physicalSize.height));
    });

    testWidgets('disabled while echo is running', (t) async {
      messenger.setMockMethodCallHandler(_echoChannel, (c) async => true);
      await t.pumpWidget(const MaterialApp(
          home: RecordingsScreen(
              echoPresets: _presets, echoSelected: 0, echoRunning: true)));
      await settle(t);
      // Empty state hides the button while echo runs.
      expect(find.text('파일에 에코 넣기'), findsNothing);
    });
  });

  group('FileEchoSheet waveform', () {
    const peaksChannel = MethodChannel('test/file_echo_peaks');
    final calls = <MethodCall>[];
    late PeaksClient client;
    var peaksMs = 204000;

    setUp(() {
      Premium.reset();
      Ads.removed.value = false;
      calls.clear();
      peaksMs = 204000;
      client = PeaksClient(channel: peaksChannel);
      messenger.setMockMethodCallHandler(peaksChannel, (c) async {
        calls.add(c);
        if (c.method != 'peaks') return null;
        return {
          'peaks': Uint8List.fromList(List.filled(160, 200)),
          'durationMs': peaksMs,
          'cached': false,
        };
      });
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(peaksChannel, null);
      Ads.removed.value = false;
      Premium.reset();
    });

    Widget sheet({String? uri, int? metaMs = 204000}) => MaterialApp(
          home: Scaffold(
            body: FileEchoSheet(
              name: 'song.m4a',
              durationMs: metaMs,
              presets: _presets,
              selected: 0,
              uri: uri,
              peaks: client,
            ),
          ),
        );

    double? progress(WidgetTester t) {
      final f = find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is WaveformPainter);
      if (f.evaluate().isEmpty) return null;
      return ((t.widget<CustomPaint>(f).painter) as WaveformPainter).progress;
    }

    testWidgets('free: the lit range is the first minute', (t) async {
      await t.pumpWidget(sheet(uri: 'content://x'));
      await t.pump();
      expect(progress(t), closeTo(60000 / 204000, 1e-9));
      expect(calls.first.arguments['uri'], 'content://x');
    });

    testWidgets('the unplayed bars are 3:1 against the neon and the sheet',
        (t) async {
      await t.pumpWidget(sheet(uri: 'content://x'));
      await t.pump();
      final p = t
          .widget<CustomPaint>(find.byWidgetPredicate(
              (w) => w is CustomPaint && w.painter is WaveformPainter))
          .painter! as WaveformPainter;
      // The unplayed bars lie right of the playhead, where the track colour is
      // not tinted (the tint ends at the playhead).
      expectWaveformReadable(p, [kTrackOff]);
    });

    testWidgets('the tint ends exactly at the playhead of the bars', (t) async {
      for (final premium in [false, true]) {
        Ads.removed.value = premium;
        await t.pumpWidget(sheet(uri: 'content://x'));
        await t.pump();
        final wave = t.getRect(find.byWidgetPredicate(
            (w) => w is CustomPaint && w.painter is WaveformPainter));
        final tint = t.getRect(find.byKey(const Key('rangeTint')));
        final f = progress(t)!;
        expect(tint.right, closeTo(wave.left + f * wave.width, 0.01),
            reason: 'premium=$premium');
        await t.pumpWidget(const SizedBox());
      }
    });

    WaveformPainter painter(WidgetTester t) => t
        .widget<CustomPaint>(find.byWidgetPredicate(
            (w) => w is CustomPaint && w.painter is WaveformPainter))
        .painter! as WaveformPainter;

    testWidgets(
        'VBR: the bar is the whole decoded file, the lit share is of that length',
        (t) async {
      // the metadata says 204 s; the file decodes to 163.2 s, then to 255 s
      for (final ms in [163200, 255000, 204000]) {
        peaksMs = ms;
        await t.pumpWidget(sheet(uri: 'content://x$ms'));
        await t.pump();
        expect(painter(t).span, 1, reason: '$ms: never cropped or squeezed');
        expect(progress(t), closeTo(60000 / ms, 1e-9), reason: '$ms');
        expect(find.text(fileEchoClock(ms)), findsOneWidget, reason: '$ms');
        await t.pumpWidget(const SizedBox());
      }
    });

    // The native render cuts at 60 s of DECODED audio. Metadata 58 s but 66 s decoded: the file is cut,
    // so the sheet must say so (cut-off label, upsell, lit share), whatever the metadata claims.
    testWidgets(
        'free, metadata 58 s but 66 s decoded: capped at the first minute',
        (t) async {
      peaksMs = 66000;
      final gate = Completer<void>();
      messenger.setMockMethodCallHandler(peaksChannel, (c) async {
        if (c.method != 'peaks') return null;
        await gate.future;
        return {
          'peaks': Uint8List.fromList(List.filled(160, 200)),
          'durationMs': peaksMs,
          'cached': false,
        };
      });
      await t.pumpWidget(sheet(uri: 'content://x', metaMs: 58000));
      await t.pump();
      // until the file is decoded the metadata is all there is
      expect(find.text('0:58'), findsOneWidget);
      expect(find.text('만들기'), findsOneWidget);

      gate.complete();
      await t.pump();
      await t.pump();
      expect(find.text('처음 1분만 만들기'), findsOneWidget);
      expect(find.text('프리미엄으로 전체 만들기'), findsOneWidget);
      expect(find.text('만들기'), findsNothing);
      expect(find.text('1:00'), findsOneWidget);
      expect(find.text('1:06'), findsOneWidget);
      expect(find.text('0:58'), findsNothing);
      expect(progress(t), closeTo(60 / 66, 1e-9));
      expect(painter(t).span, 1);
    });

    testWidgets(
        'free, metadata 62 s but 58 s decoded: the whole file, no upsell',
        (t) async {
      peaksMs = 58000;
      await t.pumpWidget(sheet(uri: 'content://x', metaMs: 62000));
      await t.pump();
      expect(find.text('만들기'), findsOneWidget);
      expect(find.text('처음 1분만 만들기'), findsNothing);
      expect(find.text('프리미엄으로 전체 만들기'), findsNothing);
      expect(find.textContaining('무료로 처음'), findsNothing);
      expect(find.text('1:00'), findsNothing);
      expect(find.text('1:02'), findsNothing);
      expect(find.text('0:58'), findsOneWidget);
      expect(progress(t), 1.0);
      expect(painter(t).span, 1);
    });

    testWidgets(
        'no metadata length: the decoded one gives the bar and the rule',
        (t) async {
      peaksMs = 66000;
      await t.pumpWidget(sheet(uri: 'content://x', metaMs: null));
      await t.pump();
      expect(find.text('1:06'), findsOneWidget);
      expect(find.text('처음 1분만 만들기'), findsOneWidget);
      expect(progress(t), closeTo(60 / 66, 1e-9));
    });

    test('the tint is never negative, however narrow the bar', () {
      for (final w in [0.0, 4.0, 15.9, 16.0, 300.0]) {
        for (final f in [0.0, 0.3, 1.0]) {
          expect(rangeTintWidth(f, w), greaterThanOrEqualTo(0),
              reason: 'w=$w f=$f');
        }
      }
      expect(rangeTintWidth(1, 0), 0);
      expect(rangeTintWidth(0.5, 316), 8 + 150);
    });

    testWidgets('premium: the whole file is lit', (t) async {
      Ads.removed.value = true;
      await t.pumpWidget(sheet(uri: 'content://x'));
      await t.pump();
      expect(progress(t), closeTo(1.0, 1e-9));
    });

    testWidgets('without a uri the gradient bar stays', (t) async {
      await t.pumpWidget(sheet());
      await t.pump();
      expect(progress(t), isNull);
      expect(calls, isEmpty);
      expect(find.byType(DecoratedBox), findsWidgets);
    });

    testWidgets('a failed read keeps the gradient bar', (t) async {
      messenger.setMockMethodCallHandler(
          peaksChannel, (c) async => {'error': 'unreadable'});
      await t.pumpWidget(sheet(uri: 'content://x'));
      await t.pump();
      expect(progress(t), isNull);
    });

    testWidgets('closing the sheet cancels the read', (t) async {
      await t.pumpWidget(sheet(uri: 'content://x'));
      await t.pump();
      await t.pumpWidget(const SizedBox());
      final cancel = calls.where((c) => c.method == 'cancel');
      expect(cancel.length, 1);
      expect(cancel.first.arguments, {'key': 'content://x'});
    });
  });
}
