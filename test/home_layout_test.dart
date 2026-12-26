import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:echomic/analytics.dart';
import 'package:echomic/file_echo.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/recordings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'consent_mock.dart';

const _audio = MethodChannel('com.dailightstudio.echomic/audio');
const _events = EventChannel('com.dailightstudio.echomic/events');
const _permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
const _wakelock =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';

/// A 16-bit mono 16 kHz PCM WAV header (32000 bytes/s) with [dataSize] declared.
Uint8List _wavHead(int dataSize) {
  final b = ByteData(44);
  void tag(int o, String s) {
    for (var i = 0; i < 4; i++) {
      b.setUint8(o + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  b.setUint32(4, 36 + dataSize, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, 1, Endian.little);
  b.setUint32(24, 16000, Endian.little);
  b.setUint32(28, 32000, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  b.setUint32(40, dataSize, Endian.little);
  return b.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  MockStreamHandlerEventSink? sink;
  var nativeRoute = <String, Object?>{};
  final calls = <MethodCall>[];
  var noBtMonitor = false; // the platform has no setBtMonitor (Android)
  Completer<Object?>? measure; // the answer of measureBtDelay, held back

  setUp(() {
    mockConsent();
    nativeRoute = {};
    calls.clear();
    noBtMonitor = false;
    measure = null;
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      calls.add(call);
      if (call.method == 'setBtMonitor' && noBtMonitor) {
        throw MissingPluginException();
      }
      if (call.method == 'routeInfo') return nativeRoute;
      if (call.method == 'measureBtDelay') {
        return (measure = Completer<Object?>()).future;
      }
      if (call.method == 'start' || call.method == 'startRecording') {
        return true;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_permissions, (call) async {
      if (call.method == 'requestPermissions') {
        return {for (final id in call.arguments as List) id: 1};
      }
      return null;
    });
    messenger.setMockMessageHandler(_wakelock,
        (_) async => const StandardMessageCodec().encodeMessage(<Object?>[]));
    messenger.setMockStreamHandler(
      _events,
      MockStreamHandler.inline(onListen: (args, events) {
        sink = events;
      }),
    );
  });

  tearDown(() {
    unmockConsent();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, null);
    messenger.setMockMethodCallHandler(_permissions, null);
    messenger.setMockMessageHandler(_wakelock, null);
    messenger.setMockStreamHandler(_events, null);
  });

  Future<void> emit(WidgetTester tester, Map<String, Object?> e) async {
    sink!.success(e);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }

  Future<void> route(WidgetTester tester, String output, String mode,
      {double? latencyMs,
      bool btMonitorSupported = false,
      bool? btDelayMeasured,
      Object? btState,
      int? btMisses,
      String? btProbe}) async {
    nativeRoute = {
      'output': output,
      'mode': mode,
      if (latencyMs != null) 'latencyMs': latencyMs,
      if (btMonitorSupported) 'btMonitorSupported': true,
      if (btDelayMeasured != null) 'btDelayMeasured': btDelayMeasured,
      if (btState != null) 'btMonitorState': btState,
      if (btMisses != null) 'btMonitorMisses': btMisses,
      if (btProbe != null) 'btMonitorProbe': btProbe,
    };
    await emit(tester, {'type': 'route', ...nativeRoute});
    await tester.pump(const Duration(milliseconds: 800));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 100));
  }

  // What the platform pushes when only the monitor's state changes.
  Future<void> push(WidgetTester tester, String state) async {
    nativeRoute = {...nativeRoute, 'btMonitorState': state};
    await emit(tester, {'type': 'route', ...nativeRoute});
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 100));
  }

  // Past the 2 s settled-latency read after a route change.
  Future<void> settle(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 2100));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }

  Future<void> pumpHome(WidgetTester tester, {bool running = false}) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    if (running) await emit(tester, {'type': 'state', 'running': true});
  }

  group('home while the mic is on', () {
    testWidgets('idle shows the big header, no live stage, no pinned mix',
        (tester) async {
      await pumpHome(tester);
      expect(find.byKey(const Key('liveStage')), findsNothing);
      expect(find.byKey(const Key('micLivePill')), findsNothing);
      expect(find.byKey(const Key('pinnedMix')), findsNothing);
      expect(find.text('에코 반복'), findsOneWidget);
      expect(find.text('볼륨'), findsOneWidget);
    });

    testWidgets('idle hero asks if you are ready, then asks again after a song',
        (tester) async {
      await pumpHome(tester);
      expect(find.text('노래할 준비 됐나요?'), findsOneWidget);
      expect(find.text('다시 불러 볼까요?'), findsNothing);
      await emit(tester, {'type': 'state', 'running': true});
      await emit(tester, {'type': 'state', 'running': false});
      expect(find.text('다시 불러 볼까요?'), findsOneWidget);
      expect(find.text('노래할 준비 됐나요?'), findsNothing);
    });

    testWidgets('the live pill stays pinned above the scroll view',
        (tester) async {
      await pumpHome(tester, running: true);
      final pill = find.byKey(const Key('micLivePill'));
      expect(pill, findsOneWidget);
      expect(find.text('마이크 사용 중'), findsOneWidget);
      expect(find.text('녹음 버튼을 누를 때만 저장됩니다'), findsOneWidget);
      expect(
          find.descendant(
              of: find.byKey(const Key('homeScroll')), matching: pill),
          findsNothing,
          reason: 'it must stay visible however far the page is scrolled');
      // Compact: the whole stage is a strip, not a poster.
      expect(tester.getSize(find.byKey(const Key('liveStage'))).height,
          lessThan(160));
      await tester.drag(
          find.byKey(const Key('homeScroll')), const Offset(0, -2000));
      await tester.pump();
      expect(pill, findsOneWidget);
    });

    testWidgets('echo and volume move into a pinned row, once', (tester) async {
      await pumpHome(tester, running: true);
      final pinned = find.byKey(const Key('pinnedMix'));
      expect(pinned, findsOneWidget);
      expect(find.descendant(of: pinned, matching: find.byType(Slider)),
          findsNWidgets(2));
      expect(find.descendant(of: pinned, matching: find.text('에코')),
          findsOneWidget);
      expect(find.descendant(of: pinned, matching: find.text('볼륨')),
          findsOneWidget);
      // The card tiles are gone, not duplicated.
      expect(find.text('에코 반복'), findsNothing);
      expect(find.text('볼륨'), findsOneWidget);
      expect(
          find.descendant(
              of: find.byKey(const Key('homeScroll')),
              matching:
                  find.byWidgetPredicate((w) => w is Slider && w.max == 0.8)),
          findsNothing);
    });

    testWidgets('stopping brings the tiles back', (tester) async {
      await pumpHome(tester, running: true);
      await emit(tester, {'type': 'state', 'running': false});
      expect(find.byKey(const Key('pinnedMix')), findsNothing);
      expect(find.byKey(const Key('liveStage')), findsNothing);
      expect(find.byKey(const Key('micLivePill')), findsNothing);
    });

    testWidgets('speaker and earphone advice is one line, never a snackbar',
        (tester) async {
      await pumpHome(tester, running: true);
      final tip = find.byKey(const Key('speakerEarphoneTip'));
      expect(tip, findsNothing); // route unknown yet

      await route(tester, 'speaker', 'speaker_aec');
      expect(tip, findsOneWidget);
      expect(find.textContaining('이어폰을 연결하면'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      await route(tester, 'bluetooth', 'raw');
      expect(tip, findsOneWidget);
      expect(find.textContaining('블루투스 때문에'), findsOneWidget);
      expect(find.textContaining('LE 오디오'), findsNothing);
      expect(find.textContaining('이어폰을 연결하면'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);

      await route(tester, 'wired', 'raw');
      expect(tip, findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('the latency chip sits under the output and follows the route',
        (tester) async {
      await pumpHome(tester, running: true);
      final chip = find.byKey(const Key('latencyChip'));
      expect(chip, findsNothing); // nothing measured or remembered yet

      await route(tester, 'wired', 'raw', latencyMs: 31.6);
      expect(tester.widget<Text>(chip).data, '지연 약 32ms · 빠름');
      await settle(tester);
      await route(tester, 'bluetooth', 'raw', latencyMs: 188.2);
      expect(tester.widget<Text>(chip).data, '지연 약 188ms · 느림');
      await settle(tester);
      expect(find.textContaining('유선 이어폰은'), findsOneWidget);
      expect(find.textContaining('LE 오디오'), findsNothing);

      // A reading the engine could not make keeps the last one for that output.
      await route(tester, 'wired', 'raw');
      await settle(tester);
      expect(tester.widget<Text>(chip).data, '지연 약 32ms · 빠름');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('latencyMs.wired'), 32);
      expect(prefs.getInt('latencyMs.bluetooth'), 188);
      // Under the live status line, inside the pinned stage, not in 고급 설정.
      expect(
          find.descendant(
              of: find.byKey(const Key('liveStage')), matching: chip),
          findsOneWidget);
      expect(tester.getSize(find.byKey(const Key('liveStage'))).height,
          lessThan(160));
    });

    testWidgets(
        'a route event carrying the old streams latency is not remembered; '
        'the settled poll is', (tester) async {
      await pumpHome(tester, running: true);
      final chip = find.byKey(const Key('latencyChip'));
      final prefs = await SharedPreferences.getInstance();

      // Wired 30 ms was read on the old streams; the output is now the speaker.
      nativeRoute = {'output': 'speaker', 'mode': 'raw', 'latencyMs': 30.0};
      await emit(tester, {'type': 'route', ...nativeRoute});
      await tester.pump(const Duration(milliseconds: 800)); // the quick re-read
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(prefs.getInt('latencyMs.speaker'), isNull,
          reason: 'neither the event nor the 700 ms re-read may be saved');

      // Streams reopened: the poll after the debounce is the real reading.
      nativeRoute = {'output': 'speaker', 'mode': 'raw', 'latencyMs': 62.0};
      await settle(tester);
      expect(prefs.getInt('latencyMs.speaker'), 62);
      expect(tester.widget<Text>(chip).data, '지연 약 62ms · 보통');
    });

    testWidgets('a new route event re-arms the settled read', (tester) async {
      await pumpHome(tester, running: true);
      final prefs = await SharedPreferences.getInstance();
      nativeRoute = {'output': 'wired', 'mode': 'raw', 'latencyMs': 28.0};
      await emit(tester, {'type': 'route', ...nativeRoute});
      await tester.pump(const Duration(milliseconds: 1500));
      // Second route change before the first settled read: only the last one counts.
      nativeRoute = {'output': 'bluetooth', 'mode': 'raw', 'latencyMs': 180.0};
      await emit(tester, {'type': 'route', ...nativeRoute});
      await tester.pump(const Duration(milliseconds: 1500));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(prefs.getInt('latencyMs.wired'), isNull);
      await settle(tester);
      expect(prefs.getInt('latencyMs.bluetooth'), 180);
      expect(prefs.getInt('latencyMs.wired'), isNull);
    });

    testWidgets('speaker raw and speaker AEC are remembered apart',
        (tester) async {
      await pumpHome(tester, running: true);
      final chip = find.byKey(const Key('latencyChip'));
      final prefs = await SharedPreferences.getInstance();
      nativeRoute = {'output': 'speaker', 'mode': 'raw', 'latencyMs': 45.0};
      await emit(tester, {'type': 'route', 'output': 'speaker', 'mode': 'raw'});
      await settle(tester);
      nativeRoute = {
        'output': 'speaker',
        'mode': 'speaker_aec',
        'latencyMs': 95.0
      };
      await emit(tester,
          {'type': 'route', 'output': 'speaker', 'mode': 'speaker_aec'});
      await settle(tester);
      expect(prefs.getInt('latencyMs.speaker'), 45);
      expect(prefs.getInt('latencyMs.speaker.aec'), 95);

      // No live reading: the chip shows the one for the mode in use.
      nativeRoute = {'output': 'speaker', 'mode': 'raw'};
      await emit(tester, {'type': 'route', ...nativeRoute});
      await settle(tester);
      expect(tester.widget<Text>(chip).data, '지연 약 45ms · 빠름');
    });

    testWidgets('echo_latency marks an estimated input latency (lat_est)',
        (tester) async {
      final logged = <Map<String, Object>>[];
      Analytics.logTap = (name, p) {
        if (name == 'echo_latency') logged.add(p);
      };
      addTearDown(() => Analytics.logTap = null);
      await pumpHome(tester, running: true);
      nativeRoute = {
        'output': 'wired',
        'mode': 'raw',
        'latencyMs': 50.0,
        'latencyEstimated': true,
      };
      await emit(tester, {'type': 'route', 'output': 'wired', 'mode': 'raw'});
      await settle(tester);
      nativeRoute = {'output': 'wired', 'mode': 'raw', 'latencyMs': 40.0};
      await emit(tester, {'type': 'route', 'output': 'wired', 'mode': 'raw'});
      await settle(tester);
      expect(logged.length, 2);
      expect(logged[0]['lat_est'], 1);
      expect(logged[1].containsKey('lat_est'), isFalse);
    });

    testWidgets('the session button says 끝내기 and nothing else stops it',
        (tester) async {
      await pumpHome(tester, running: true);
      expect(find.bySemanticsLabel('끝내기'), findsOneWidget);
      expect(find.bySemanticsLabel('정지'), findsNothing);
      expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
    });
  });

  group('bluetooth echo-only monitor', () {
    final tile = find.byKey(const Key('btMonitorSwitch'));
    SwitchListTile tileOf(WidgetTester tester) =>
        tester.widget<SwitchListTile>(tile);
    List<Object?> sent(String method, String arg) => [
          for (final c in calls)
            if (c.method == method) (c.arguments as Map)[arg]
        ];

    Future<void> flip(WidgetTester tester) async {
      await tester.ensureVisible(tile);
      await tester.pump();
      await tester.tap(tile);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }

    testWidgets('the switch is there only on a supported bluetooth session',
        (tester) async {
      await pumpHome(tester);
      await route(tester, 'bluetooth', 'raw', btMonitorSupported: true);
      expect(tile, findsNothing, reason: 'stopped');

      await emit(tester, {'type': 'state', 'running': true});
      for (final output in ['speaker', 'wired', 'other']) {
        await route(tester, output, 'raw', btMonitorSupported: true);
        expect(tile, findsNothing, reason: output);
      }
      await route(tester, 'bluetooth', 'raw');
      expect(tile, findsNothing, reason: 'unsupported');

      await route(tester, 'bluetooth', 'raw', btMonitorSupported: true);
      expect(tile, findsOneWidget);
      expect(tileOf(tester).value, isFalse);
      expect(find.text('목소리 울림만 듣기'), findsOneWidget);
      expect(find.text('늦게 들리는 내 목소리를 빼고 에코와 리버브만 들려줘요'), findsOneWidget);
    });

    testWidgets('a tap tells native and persists; the tip stays, no snackbar',
        (tester) async {
      await pumpHome(tester, running: true);
      await route(tester, 'bluetooth', 'raw', btMonitorSupported: true);
      expect(find.textContaining('블루투스 때문에'), findsOneWidget);
      await flip(tester);
      expect(sent('setBtMonitor', 'on'), [true]);
      expect(tileOf(tester).value, isTrue);
      await push(tester, 'on');
      expect(find.textContaining('에코와 리버브만 들려요.'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('btMonitor'), isTrue);
      expect(find.textContaining('블루투스 때문에'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('mode on caps what is sent, never what is stored',
        (tester) async {
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, 'echoFeedback': 0.55});
      await pumpHome(tester, running: true);
      Object? last() => sent('setEchoFeedback', 'feedback').last;
      final note = find.byKey(const Key('speakerCapNote'));

      await route(tester, 'bluetooth', 'raw', btMonitorSupported: true);
      expect(note, findsNothing);
      await flip(tester);
      await push(tester, 'on');
      expect(last(), kSpeakerMaxFeedback);
      expect(tester.widget<Text>(note).data, '울림만 듣기에서는 에코 반복이 최대 35%예요');
      await flip(tester);
      await push(tester, 'off');
      expect(last(), 0.55);
      expect(note, findsNothing);
      await flip(tester);
      await push(tester, 'on');

      await route(tester, 'wired', 'raw', btMonitorSupported: true);
      expect(last(), 0.55);
      await route(tester, 'bluetooth', 'raw',
          btMonitorSupported: true, btState: 'on');
      expect(last(), kSpeakerMaxFeedback);
      calls.clear();
      await route(tester, 'speaker', 'raw', btMonitorSupported: true);
      expect(sent('setEchoFeedback', 'feedback').where((f) => f != 0.35),
          isEmpty);
      expect(tester.widget<Text>(note).data, '스피커에서는 에코 반복이 최대 35%예요');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble('echoFeedback'), 0.55);
    });

    testWidgets('no switching on during a take; switching off is allowed',
        (tester) async {
      await pumpHome(tester, running: true);
      await route(tester, 'bluetooth', 'raw', btMonitorSupported: true);
      await emit(tester, {'type': 'record', 'recording': true});
      expect(tileOf(tester).onChanged, isNull);
      await emit(tester, {'type': 'record', 'recording': false});

      await flip(tester);
      await emit(tester, {'type': 'record', 'recording': true});
      expect(tileOf(tester).onChanged, isNotNull);
      await flip(tester);
      expect(tileOf(tester).value, isFalse);
      expect(tileOf(tester).onChanged, isNull);
      expect(sent('setBtMonitor', 'on'), [true, false]);
    });

    testWidgets('the saved value is sent at start; echo_stop carries it',
        (tester) async {
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, 'btMonitor': true});
      final stops = <Map<String, Object>>[];
      Analytics.logTap = (name, p) {
        if (name == 'echo_stop') stops.add(p);
      };
      addTearDown(() => Analytics.logTap = null);
      await pumpHome(tester);
      nativeRoute = {
        'output': 'bluetooth',
        'mode': 'raw',
        'btMonitorSupported': true,
      };
      await tester.tap(find.bySemanticsLabel('시작'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await settle(tester);
      expect(sent('setBtMonitor', 'on'), [true]);
      expect(calls.indexWhere((c) => c.method == 'setBtMonitor'),
          lessThan(calls.indexWhere((c) => c.method == 'start')));
      expect(tileOf(tester).value, isTrue);
      await emit(tester, {'type': 'state', 'running': false});
      expect(stops.single['bt_monitor'], 'on');
    });

    // From a process's second start on, the output and the support are known.
    for (final (name, on, supported, output, state, before, after) in [
      ('the mode comes on', true, true, 'bluetooth', 'on', 0.35, 0.35),
      ('the mode stays off', true, true, 'bluetooth', 'off', 0.35, 0.55),
      ('switch off', false, true, 'bluetooth', 'off', 0.55, 0.55),
      ('unsupported', true, false, 'bluetooth', 'off', 0.55, 0.55),
      ('wired', true, true, 'wired', 'off', 0.55, 0.55),
    ]) {
      testWidgets('Start caps until the state is read: $name', (tester) async {
        SharedPreferences.setMockInitialValues(
            {'guideShown': true, 'btMonitor': on, 'echoFeedback': 0.55});
        await pumpHome(tester);
        await route(tester, output, 'raw',
            btMonitorSupported: supported, btState: 'off');
        calls.clear();
        nativeRoute = {...nativeRoute, 'btMonitorState': state};
        await tester.tap(find.bySemanticsLabel('시작'));
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await settle(tester);
        expect(
            calls.indexWhere((c) => c.method == 'setEchoFeedback'),
            lessThan(calls.indexWhere((c) => c.method == 'start')));
        expect(sent('setEchoFeedback', 'feedback').first, before);
        expect(sent('setEchoFeedback', 'feedback').last, after);
      });
    }

    testWidgets('a platform without setBtMonitor still starts', (tester) async {
      noBtMonitor = true;
      await pumpHome(tester);
      await tester.tap(find.bySemanticsLabel('시작'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await settle(tester);
      expect(calls.where((c) => c.method == 'start'), hasLength(1));
      expect(find.byKey(const Key('micLivePill')), findsOneWidget);
    });

    testWidgets('the switch does not overflow a small window at large text',
        (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpHome(tester, running: true);
      tester.view.physicalSize = const Size(320, 640);
      await tester.pump();
      await route(tester, 'bluetooth', 'raw',
          btMonitorSupported: true, btDelayMeasured: false);
      await flip(tester);
      expect(tileOf(tester).value, isTrue);
      for (final state in ['held', 'missing', 'tuned', 'on']) {
        await push(tester, state);
        expect(tester.takeException(), isNull, reason: state);
      }
      final button = find.byKey(const Key('btDelayButton'));
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.tap(button);
      await tester.pump(const Duration(milliseconds: 100));
      measure!.complete({'reason': 'interrupted'});
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(find.text('소리가 잠깐 끊겼어요. 다시 맞춰 주세요'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the state the platform reports drives text, cap and measure',
        (tester) async {
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, 'btMonitor': true, 'echoFeedback': 0.55});
      const promise =
          '에코와 리버브만 들려요. 녹음에는 목소리도 들어가요. 원음에서는 목소리가 그대로 들려요';
      const held = '녹음이 끝나면 적용돼요';
      const full = '지금은 원래 목소리도 같이 들려요';
      const tuned = '오토튠 중에는 내 목소리도 같이 들려요';
      await pumpHome(tester, running: true);
      await route(tester, 'bluetooth', 'raw',
          btMonitorSupported: true, btDelayMeasured: false);
      Object? last() => sent('setEchoFeedback', 'feedback').lastOrNull ?? 0.55;
      final button = find.byKey(const Key('btDelayButton'));

      // No key at all, and one this version does not know, count as off.
      void expectState(
          String? state, String subtitle, bool engaged, bool measure) {
        final why = '$state';
        expect((tileOf(tester).subtitle! as Text).data, subtitle, reason: why);
        expect(last(), engaged ? kSpeakerMaxFeedback : 0.55, reason: why);
        expect(find.byKey(const Key('speakerCapNote')),
            engaged ? findsOneWidget : findsNothing,
            reason: why);
        expect(button, measure ? findsOneWidget : findsNothing, reason: why);
      }

      expectState(null, full, false, false);
      for (final (state, subtitle, engaged, measure) in [
        ('on', promise, true, true),
        ('held', held, false, false),
        ('missing', full, true, false),
        ('tuned', tuned, true, true),
        ('off', full, false, false),
        ('on', promise, true, true),
        ('later', full, false, false),
      ]) {
        await push(tester, state);
        expectState(state, subtitle, engaged, measure);
      }
    });

    testWidgets('a stop forgets the state; the next session reports its own',
        (tester) async {
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, 'btMonitor': true});
      await pumpHome(tester, running: true);
      await route(tester, 'bluetooth', 'raw',
          btMonitorSupported: true, btState: 'on');
      await emit(tester, {'type': 'state', 'running': false});
      nativeRoute = {...nativeRoute}..remove('btMonitorState');
      await emit(tester, {'type': 'state', 'running': true});
      await tester.pump(const Duration(milliseconds: 100));
      expect((tileOf(tester).subtitle! as Text).data, '지금은 원래 목소리도 같이 들려요');
    });

    testWidgets('echo_latency carries what the monitor reports', (tester) async {
      final events = <Map<String, Object>>[];
      Analytics.logTap = (name, p) {
        if (name == 'echo_latency') events.add(p);
      };
      addTearDown(() => Analytics.logTap = null);
      await pumpHome(tester, running: true);
      await route(tester, 'bluetooth', 'raw',
          latencyMs: 200,
          btMonitorSupported: true,
          btState: 'held',
          btMisses: 3,
          btProbe: 'ok');
      await settle(tester);
      expect(events.single['bt_state'], 'held');
      expect(events.single['bt_misses'], 3);
      expect(events.single['bt_probe'], 'ok');

      // A change of state is not a new route: nothing is read or logged again.
      await push(tester, 'on');
      await settle(tester);
      expect(events, hasLength(1));
    });

    testWidgets('only an unmeasured bluetooth latency is remembered',
        (tester) async {
      await pumpHome(tester, running: true);
      final prefs = await SharedPreferences.getInstance();
      await route(tester, 'bluetooth', 'raw',
          latencyMs: 320, btDelayMeasured: true);
      await settle(tester);
      expect(prefs.getInt('latencyMs.bluetooth'), isNull);
      await route(tester, 'bluetooth', 'raw',
          latencyMs: 180, btDelayMeasured: false);
      await settle(tester);
      expect(prefs.getInt('latencyMs.bluetooth'), 180);
    });
  });

  group('bluetooth delay measurement', () {
    final button = find.byKey(const Key('btDelayButton'));
    const unmeasured = '이 기기에 맞추면 에코 박자가 더 정확해져요';
    const running = '삐 소리로 맞추는 중이에요. 잠깐 조용히 해 주세요';
    const done = '이 기기에 맞췄어요';
    const notHeard =
        '소리를 잘 못 들었어요. 볼륨을 조금 올리고 폰을 스피커 가까이 두세요. 이어폰은 한쪽을 폰 마이크에 대 주세요';
    const otherAudio = '다른 앱의 음악을 잠깐 멈추고 다시 해 주세요';
    const blocked = '녹음이나 반주를 멈춘 뒤 맞출 수 있어요';
    const tooLong =
        '이 기기의 소리 지연을 쟀어요. 지연이 0.5초를 넘어서 에코 박자는 0.5초까지만 맞춰요';

    setUp(() => SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'btMonitor': true}));
    tearDown(() => Analytics.logTap = null);

    int asked() => calls.where((c) => c.method == 'measureBtDelay').length;
    TextButton buttonOf(WidgetTester tester) =>
        tester.widget<TextButton>(button);
    String label(WidgetTester tester) =>
        ((buttonOf(tester).child) as Text).data!;

    Future<void> bt(WidgetTester tester,
            {bool? measured = false,
            double? latencyMs,
            String state = 'on'}) =>
        route(tester, 'bluetooth', 'raw',
            btMonitorSupported: true,
            btDelayMeasured: measured,
            btState: state,
            latencyMs: latencyMs);

    Future<void> tap(WidgetTester tester) async {
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.tap(button);
      await tester.pump(const Duration(milliseconds: 100));
    }

    Future<void> answer(WidgetTester tester, String reason,
        {bool other = false}) async {
      measure!.complete({
        'ok': reason == 'ok',
        'reason': reason,
        'otherAudio': other,
        if (reason == 'ok') 'measuredMs': 251.6,
        if (reason == 'ok') 'extraMs': 60.4,
      });
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }

    testWidgets('only with the switch on, singing, on a platform that says',
        (tester) async {
      SharedPreferences.setMockInitialValues({'guideShown': true});
      await pumpHome(tester);
      await bt(tester);
      expect(button, findsNothing, reason: 'stopped');
      await emit(tester, {'type': 'state', 'running': true});
      await bt(tester, state: 'off');
      expect(button, findsNothing, reason: 'switch off');

      final tile = find.byKey(const Key('btMonitorSwitch'));
      await tester.ensureVisible(tile);
      await tester.tap(tile);
      await tester.pump(const Duration(milliseconds: 100));
      await push(tester, 'on');
      expect(button, findsOneWidget);
      expect(tester.getTopLeft(button).dy,
          greaterThanOrEqualTo(tester.getBottomLeft(tile).dy));

      await bt(tester, measured: null);
      expect(button, findsNothing, reason: 'Android sends no btDelayMeasured');
      for (final output in ['speaker', 'wired', 'other']) {
        await route(tester, output, 'raw',
            btMonitorSupported: true, btDelayMeasured: false);
        expect(button, findsNothing, reason: output);
      }
      expect(asked(), 0);
    });

    testWidgets('one tap, one measurement, disabled until it answers',
        (tester) async {
      final events = <Map<String, Object>>[];
      Analytics.logTap = (name, p) {
        if (name == 'bt_delay_measure') events.add(p);
      };
      await pumpHome(tester, running: true);
      await bt(tester);
      await settle(tester);
      expect(asked(), 0, reason: 'never on its own');
      expect(find.text(unmeasured), findsOneWidget);
      expect(label(tester), '소리 박자 맞추기');

      await tap(tester);
      expect(asked(), 1);
      expect(find.text(running), findsOneWidget);
      expect(buttonOf(tester).onPressed, isNull);
      await tap(tester);
      expect(asked(), 1);

      // Native pushes the route before it answers.
      await bt(tester, measured: true, latencyMs: 251.6);
      await answer(tester, 'ok');
      expect(find.text(done), findsOneWidget);
      expect(label(tester), '다시 맞추기');
      expect(buttonOf(tester).onPressed, isNotNull);
      expect(events, [
        {'result': 'ok', 'measured_ms': 252, 'extra_ms': 60}
      ]);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a delay past what the monitor uses is not called matched',
        (tester) async {
      await pumpHome(tester, running: true);
      await bt(tester, measured: true, latencyMs: 500);
      expect(find.text(done), findsOneWidget);
      await bt(tester, measured: true, latencyMs: 570);
      expect(find.text(tooLong), findsOneWidget);
      expect(find.text(done), findsNothing);
    });

    testWidgets('not heard says why, until the route changes or a stop',
        (tester) async {
      final events = <Map<String, Object>>[];
      Analytics.logTap = (name, p) {
        if (name == 'bt_delay_measure') events.add(p);
      };
      await pumpHome(tester, running: true);
      await bt(tester);
      await tap(tester);
      await answer(tester, 'notHeard');
      expect(find.text(notHeard), findsOneWidget);
      expect(label(tester), '다시 맞추기');
      expect(events, [
        {'result': 'notHeard'}
      ]);

      await bt(tester, latencyMs: 180);
      expect(find.text(notHeard), findsNothing, reason: 'route change');
      expect(find.text(unmeasured), findsOneWidget);

      await tap(tester);
      await answer(tester, 'notHeard', other: true);
      expect(find.text(otherAudio), findsOneWidget);

      await emit(tester, {'type': 'state', 'running': false});
      expect(button, findsNothing);
      await emit(tester, {'type': 'state', 'running': true});
      await bt(tester);
      expect(find.text(otherAudio), findsNothing, reason: 'stop');
      expect(find.text(unmeasured), findsOneWidget);
    });

    testWidgets('lost chirps are not blamed on the volume', (tester) async {
      final events = <Map<String, Object>>[];
      Analytics.logTap = (name, p) {
        if (name == 'bt_delay_measure') events.add(p);
      };
      const interrupted = '소리가 잠깐 끊겼어요. 다시 맞춰 주세요';
      await pumpHome(tester, running: true);
      await bt(tester);
      await tap(tester);
      // The lost blocks can flip the state before the answer, and after it.
      await push(tester, 'missing');
      await answer(tester, 'interrupted');
      expect(button, findsNothing, reason: 'hidden while missing');
      await push(tester, 'on');
      expect(find.text(interrupted), findsOneWidget);
      expect(find.text(notHeard), findsNothing);
      expect(label(tester), '다시 맞추기');
      expect(events, [
        {'result': 'interrupted'}
      ]);

      await bt(tester, latencyMs: 180);
      expect(find.text(interrupted), findsNothing, reason: 'route change');
    });

    testWidgets('an event with nothing new is not a route change',
        (tester) async {
      await pumpHome(tester, running: true);
      await bt(tester, latencyMs: 180);
      await tap(tester);
      await answer(tester, 'notHeard');
      await settle(tester);
      calls.clear();
      await bt(tester, latencyMs: 180);
      await settle(tester);
      expect(find.text(notHeard), findsOneWidget);
      expect(calls.where((c) => c.method == 'routeInfo'), isEmpty,
          reason: 'no re-read, no new latency sample');
    });

    testWidgets('a cancel or a refusal leaves no error text', (tester) async {
      await pumpHome(tester, running: true);
      await bt(tester, measured: true);
      for (final reason in ['cancelled', 'busy', 'recording', 'notRunning']) {
        await tap(tester);
        await answer(tester, reason);
        expect(find.text(done), findsOneWidget, reason: reason);
        expect(buttonOf(tester).onPressed, isNotNull, reason: reason);
      }
    });

    testWidgets('a stop, a lost speaker or a late answer while measuring',
        (tester) async {
      await pumpHome(tester, running: true);
      await bt(tester);
      await tap(tester);
      await emit(tester, {'type': 'state', 'running': false});
      await answer(tester, 'notHeard');
      expect(tester.takeException(), isNull);
      await emit(tester, {'type': 'state', 'running': true});
      await bt(tester);
      expect(find.text(notHeard), findsNothing, reason: 'another session');
      expect(buttonOf(tester).onPressed, isNotNull);

      await tap(tester);
      await route(tester, 'speaker', 'raw', btMonitorSupported: true);
      expect(button, findsNothing);
      await answer(tester, 'cancelled');
      await bt(tester);
      expect(find.text(unmeasured), findsOneWidget);
      expect(buttonOf(tester).onPressed, isNotNull);

      // The screen is gone before the answer.
      await tap(tester);
      await tester.pumpWidget(const SizedBox());
      await answer(tester, 'cancelled');
      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    });

    testWidgets('a recording holds the button', (tester) async {
      await pumpHome(tester, running: true);
      await bt(tester);
      await emit(tester, {'type': 'record', 'recording': true});
      expect(find.text(blocked), findsOneWidget);
      expect(buttonOf(tester).onPressed, isNull);
      await emit(tester, {'type': 'record', 'recording': false});
      expect(find.text(unmeasured), findsOneWidget);
      expect(buttonOf(tester).onPressed, isNotNull);
    });

    testWidgets('no overflow in a small window at large text, in any state',
        (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpHome(tester, running: true);
      tester.view.physicalSize = const Size(320, 640);
      await tester.pump();
      await bt(tester);
      expect(find.text(unmeasured), findsOneWidget);
      await tap(tester);
      expect(find.text(running), findsOneWidget);
      await answer(tester, 'notHeard');
      expect(find.text(notHeard), findsOneWidget);
      await bt(tester, measured: true, latencyMs: 570);
      expect(find.text(tooLong), findsOneWidget);
      await emit(tester, {'type': 'record', 'recording': true});
      expect(find.text(blocked), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('recording controls', () {
    testWidgets('the red circle counts m:ss and the caption says to save',
        (tester) async {
      await pumpHome(tester, running: true);
      expect(find.text('녹음'), findsOneWidget);
      expect(find.byIcon(Icons.fiber_manual_record), findsWidgets);
      await emit(tester, {'type': 'record', 'recording': true});
      expect(find.text('0:00'), findsOneWidget);
      // The record circle's check (the chips' check marks are 16 dp).
      expect(
          find.byWidgetPredicate((w) =>
              w is Icon && w.icon == Icons.check_rounded && w.size == 30),
          findsOneWidget);
      expect(find.text('녹음'), findsNothing);
      // Only the session button carries a stop square.
      expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
      expect(find.text('녹음 중'), findsOneWidget);
      expect(find.text('이 기기에만 저장됩니다'), findsOneWidget);
    });

    testWidgets('a finished take shows a card that leads to share',
        (tester) async {
      await pumpHome(tester, running: true);
      await emit(tester, {'type': 'record', 'recording': true});
      await emit(tester, {
        'type': 'record',
        'recording': false,
        'reason': 'user',
        'path': '/tmp/echo_1.wav',
        'durationMs': 83000,
      });
      final card = find.byKey(const Key('savedCard'));
      expect(card, findsOneWidget);
      expect(find.text('녹음 저장됨 · 1:23'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.byTooltip('공유'), findsOneWidget);
      // The mic is still on, so the list (which would play audio) is not offered.
      expect(find.descendant(of: card, matching: find.byTooltip('녹음 목록')),
          findsNothing);

      await tester.tap(find.byTooltip('닫기'));
      await tester.pump();
      expect(card, findsNothing);
    });

    testWidgets(
        'the card offers the list once the mic is off and a new take replaces it',
        (tester) async {
      await pumpHome(tester, running: true);
      await emit(tester, {'type': 'record', 'recording': true});
      await emit(tester, {
        'type': 'record',
        'recording': false,
        'reason': 'cap',
        'path': '/tmp/echo_1.wav',
        'durationMs': 600000,
      });
      expect(find.text('최대 시간에 도달해 저장했어요'), findsOneWidget);
      await emit(tester, {'type': 'state', 'running': false});
      expect(find.byKey(const Key('savedCard')), findsOneWidget);
      expect(
          find.descendant(
              of: find.byKey(const Key('savedCard')),
              matching: find.byTooltip('녹음 목록')),
          findsOneWidget);
      await emit(tester, {'type': 'state', 'running': true});
      await emit(tester, {'type': 'record', 'recording': true});
      expect(find.byKey(const Key('savedCard')), findsNothing);
    });
  });

  group('disk full while saving', () {
    late List<Map<String, Object>> saveFails;
    late Directory dir;

    setUp(() {
      saveFails = [];
      Analytics.logTap = (name, params) {
        if (name == 'save_fail') saveFails.add(params);
      };
      dir = Directory.systemTemp.createTempSync('echomic_nospace');
    });

    tearDown(() {
      Analytics.logTap = null;
      dir.deleteSync(recursive: true);
    });

    Future<void> stopOn(
        WidgetTester tester, String reason, File f, int ms) async {
      await emit(tester, {'type': 'record', 'recording': true});
      await emit(tester, {
        'type': 'record',
        'recording': false,
        'reason': reason,
        'path': f.path,
        'durationMs': ms,
      });
      // let the fire-and-forget delete of a dropped take finish
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
    }

    testWidgets('a long take cut short by a full disk is kept and says why',
        (tester) async {
      final f = File('${dir.path}/echo_1.wav')..writeAsBytesSync(_wavHead(0));
      await pumpHome(tester, running: true);
      await stopOn(tester, 'no_space', f, 83000);
      expect(saveFails, [
        {'source': 'record', 'reason': 'no_space'}
      ]);
      expect(find.text('녹음 일부 저장됨 · 1:23'), findsOneWidget);
      expect(find.text('저장 공간이 부족해 중단됐어요'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing, reason: 'the card says it');
      expect(f.existsSync(), isTrue);
    });

    testWidgets('only a take that ended well counts as a saved recording',
        (tester) async {
      final f = File('${dir.path}/echo_1.wav')..writeAsBytesSync(_wavHead(0));
      await pumpHome(tester, running: true);
      await stopOn(tester, 'no_space', f, 83000);
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      var p = await SharedPreferences.getInstance();
      expect(p.getInt('engSavedRecordings'), isNull);
      await stopOn(tester, 'user', f, 12000);
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      p = await SharedPreferences.getInstance();
      expect(p.getInt('engSavedRecordings'), 1);
    });

    testWidgets('a take ended by low space is a normal save and says so',
        (tester) async {
      final logs = <String, Map<String, Object>>{};
      Analytics.logTap = (name, params) => logs[name] = params;
      final f = File('${dir.path}/echo_1.wav')..writeAsBytesSync(_wavHead(0));
      await pumpHome(tester, running: true);
      await stopOn(tester, 'low_space', f, 83000);
      expect(logs['record_stop'],
          {'reason': 'low_space', 'duration_s': 83, 'mr': 0});
      expect(logs.containsKey('save_fail'), isFalse, reason: 'not a failure');
      expect(find.text('녹음 저장됨 · 1:23'), findsOneWidget);
      expect(find.text(kLowSpaceMessage), findsOneWidget,
          reason: 'the saved card, no snackbar');
      expect(find.text('저장 공간이 부족해 여기까지 저장했어요'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(f.existsSync(), isTrue);
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      final p = await SharedPreferences.getInstance();
      expect(p.getInt('engSavedRecordings'), 1, reason: 'counts in Engagement');
    });

    testWidgets('a short take ended by low space is kept too', (tester) async {
      final f = File('${dir.path}/echo_1.wav')..writeAsBytesSync(_wavHead(0));
      await pumpHome(tester, running: true);
      await stopOn(tester, 'low_space', f, 400);
      expect(find.byKey(const Key('savedCard')), findsOneWidget);
      expect(f.existsSync(), isTrue,
          reason: 'the file is complete, not a partial');
    });

    testWidgets('a blip is deleted and no card offers it', (tester) async {
      final f = File('${dir.path}/echo_1.wav')..writeAsBytesSync(_wavHead(0));
      await pumpHome(tester, running: true);
      await stopOn(tester, 'error', f, 400);
      expect(saveFails, [
        {'source': 'record', 'reason': 'other'}
      ]);
      expect(find.byKey(const Key('savedCard')), findsNothing);
      expect(find.text(recordingLostMessage('error')), findsOneWidget);
      expect(f.existsSync(), isFalse);
    });

    testWidgets('a normal stop logs nothing and keeps the plain card',
        (tester) async {
      final f = File('${dir.path}/echo_1.wav')..writeAsBytesSync(_wavHead(0));
      await pumpHome(tester, running: true);
      await stopOn(tester, 'user', f, 400);
      expect(saveFails, isEmpty);
      expect(find.text('녹음 저장됨 · 0:00'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(f.existsSync(), isTrue);
    });

    testWidgets('refusing to start for low space is logged as no_space',
        (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_audio, (call) async {
        if (call.method == 'routeInfo') return nativeRoute;
        if (call.method == 'start') return true;
        if (call.method == 'startRecording') {
          throw PlatformException(code: 'disk_full');
        }
        return null;
      });
      await pumpHome(tester, running: true);
      await tester.tap(find.bySemanticsLabel('녹음'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('저장 공간이 부족하여 녹음을 시작할 수 없습니다.'), findsOneWidget);
      expect(saveFails, [
        {'source': 'record', 'reason': 'no_space'}
      ]);
    });
  });

  group('hold-to-tune pad', () {
    testWidgets('the latch badge is a pin with a 48dp hit area',
        (tester) async {
      await pumpHome(tester, running: true);
      expect(find.byIcon(Icons.push_pin_outlined), findsOneWidget);
      expect(find.byIcon(Icons.lock_outline), findsNothing);
      final hit = find.ancestor(
          of: find.byIcon(Icons.push_pin_outlined),
          matching: find.byType(Tooltip));
      expect(tester.getSize(hit), const Size(48, 48));
      await tester.tap(find.byIcon(Icons.push_pin_outlined));
      await tester.pump();
      expect(find.byIcon(Icons.push_pin), findsOneWidget);
      expect(find.text('고정됨'), findsOneWidget);
    });
  });

  group('wavDuration', () {
    test('reads the length from the header', () {
      final d = wavDuration(_wavHead(32000 * 83), 44 + 32000 * 83);
      expect(d, const Duration(seconds: 83));
    });

    test('an interrupted file (size 0) is measured from the disk', () {
      expect(wavDuration(_wavHead(0), 44 + 64000), const Duration(seconds: 2));
    });

    test('a size that overshoots the file is clamped', () {
      expect(wavDuration(_wavHead(1 << 30), 44 + 32000),
          const Duration(seconds: 1));
    });

    test('anything else is null', () {
      expect(wavDuration(Uint8List(4), 4), isNull);
      expect(wavDuration(Uint8List(44), 44), isNull);
      final bad = _wavHead(100)..setRange(8, 12, 'AVI '.codeUnits);
      expect(wavDuration(bad, 144), isNull);
    });
  });

  group('recordings list', () {
    late Directory dir;
    const players = [
      MethodChannel('xyz.luan/audioplayers'),
      MethodChannel('xyz.luan/audioplayers.global'),
    ];
    setUp(() {
      dir = Directory.systemTemp.createTempSync('echomic_rec');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_audio, (call) async {
        if (call.method == 'recordingsDir') return dir.path;
        return null;
      });
      for (final c in players) {
        messenger.setMockMethodCallHandler(c, (_) async => null);
      }
      messenger.setMockStreamHandler(
          const EventChannel('xyz.luan/audioplayers.global/events'),
          MockStreamHandler.inline(onListen: (_, __) {}));
    });
    tearDown(() {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final c in players) {
        messenger.setMockMethodCallHandler(c, null);
      }
      messenger.setMockStreamHandler(
          const EventChannel('xyz.luan/audioplayers.global/events'), null);
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows: the probe may still hold the file; the OS cleans temp.
      }
    });

    testWidgets('the empty list scrolls instead of overflowing',
        (tester) async {
      tester.view.physicalSize = const Size(360, 350);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      // With the file-echo button, the tallest the empty state gets.
      final messenger = tester.binding.defaultBinaryMessenger;
      const echo = MethodChannel('com.dailightstudio.echomic/file_echo');
      messenger.setMockMethodCallHandler(echo, (_) async => true);
      addTearDown(() => messenger.setMockMethodCallHandler(echo, null));
      // The player's own event channel has no host here, so only overflows
      // are collected from what gets reported.
      final overflows = <Object>[];
      final report = FlutterError.onError;
      FlutterError.onError = (d) {
        if ('${d.exception}'.contains('overflowed')) overflows.add(d.exception);
      };
      addTearDown(() => FlutterError.onError = report);
      await tester.pumpWidget(const MaterialApp(
          home: RecordingsScreen(
              echoPresets: [FileEchoPreset('노래방', 120, 0.35, 0.25)])));
      final button = find.text('파일에 에코 넣기');
      for (var i = 0; i < 40 && button.evaluate().isEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      await tester.ensureVisible(button);
      await tester.pump();
      FlutterError.onError = report;
      expect(overflows, isEmpty);
      expect(button.hitTestable(), findsOneWidget);
    });

    testWidgets('shows the length and a one-tap share', (tester) async {
      File('${dir.path}/echo_20260101_120000.wav').writeAsBytesSync(
          [..._wavHead(32000 * 83), ...List.filled(32000 * 83, 0)]);
      await tester.pumpWidget(const MaterialApp(home: RecordingsScreen()));
      // Real file IO: give it wall-clock time. The player's own event channel
      // has no host here, so its MissingPluginException is expected noise.
      for (var i = 0;
          i < 40 && find.textContaining('1:23').evaluate().isEmpty;
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      while (tester.takeException() != null) {}
      expect(find.byTooltip('공유'), findsOneWidget);
      expect(find.textContaining('1:23'), findsOneWidget);

      // The menu keeps only the rarely used actions.
      await tester.tap(find.byTooltip('더 보기'));
      await tester.pumpAndSettle();
      expect(find.text('이름 바꾸기'), findsOneWidget);
      expect(find.text('삭제'), findsOneWidget);
      expect(find.text('공유'), findsNothing);
    });
  });
}
