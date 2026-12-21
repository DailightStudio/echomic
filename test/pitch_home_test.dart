import 'package:echomic/home_screen.dart';
import 'package:echomic/pitch.dart';
import 'package:echomic/pitch_panel.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <String>[];
  MockStreamHandlerEventSink? sink;
  var nativeRoute = <String, Object?>{};

  setUp(() {
    mockConsent();
    calls.clear();
    nativeRoute = {};
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      calls.add(call.method == 'setPitchMonitor'
          ? 'monitor:${call.arguments['on']}'
          : call.method);
      if (call.method == 'routeInfo') return nativeRoute;
      if (call.method == 'start') return true;
      return null;
    });
    // Microphone permission: everything asked for is granted.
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
    // The platform message is delivered on the real event loop.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }

  Future<void> pumpHome(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pump(const Duration(milliseconds: 50));
  }

  PitchHistory historyOf(WidgetTester tester) =>
      (tester.widget<CustomPaint>(find.byKey(const Key('pitchGraph'))).painter!
              as PitchGraphPainter)
          .history;

  Future<void> bigView(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 4000); // all tiles on screen
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Future<void> openAdvanced(WidgetTester tester) async {
    await tester.tap(find.text('고급 설정'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> tapPitchSwitch(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(SwitchListTile, '음정 표시'));
    await tester.pump();
  }

  Future<void> voiced(WidgetTester tester, [int frames = 3]) async {
    for (var i = 0; i < frames; i++) {
      await emit(tester, {'type': 'level', 'rms': 0.2, 'hz': 440.0});
    }
  }

  testWidgets('panel and monitor follow the running state and level hz',
      (tester) async {
    await pumpHome(tester);
    expect(find.byType(PitchPanel), findsNothing);

    await emit(tester, {'type': 'state', 'running': true});
    expect(find.byType(PitchPanel), findsOneWidget);
    expect(calls, contains('monitor:true'));

    // Two voiced frames at 440 Hz pass the onset debounce.
    for (var i = 0; i < 2; i++) {
      await emit(tester, {'type': 'level', 'rms': 0.2, 'hz': 440.0});
    }
    expect(find.text('라'), findsOneWidget);
    expect(find.text('A4'), findsOneWidget);

    // Unvoiced frames beyond the hold show the dash again.
    for (var i = 0; i < 4; i++) {
      await emit(tester, {'type': 'level', 'rms': 0.0, 'hz': 0.0});
    }
    expect(find.text('라'), findsNothing);
    expect(find.text('–'), findsOneWidget);

    calls.clear();
    await emit(tester, {'type': 'state', 'running': false});
    expect(find.byType(PitchPanel), findsNothing);
    expect(calls, contains('monitor:false'));
  });

  testWidgets('toggle hides the panel, stops the monitor and is saved',
      (tester) async {
    tester.view.physicalSize = const Size(800, 4000); // all tiles on screen
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpHome(tester);
    await emit(tester, {'type': 'state', 'running': true});
    expect(find.byType(PitchPanel), findsOneWidget);

    await tester.tap(find.text('고급 설정'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final tile = find.widgetWithText(SwitchListTile, '음정 표시');
    calls.clear();
    await tester.tap(tile);
    await tester.pump();

    expect(find.byType(PitchPanel), findsNothing);
    expect(calls, contains('monitor:false'));
    await tester.pump(const Duration(milliseconds: 50));
    final p = await SharedPreferences.getInstance();
    expect(p.getBool('pitchView'), isFalse);

    // hz is ignored while the view is off.
    await emit(tester, {'type': 'level', 'rms': 0.2, 'hz': 440.0});
    expect(find.text('라'), findsNothing);
  });

  testWidgets('start button turns the monitor on', (tester) async {
    await pumpHome(tester);
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(PitchPanel), findsOneWidget);
    expect(calls, contains('monitor:true'));
  });

  testWidgets(
      'toggling the view off then on while running restarts the monitor',
      (tester) async {
    await bigView(tester);
    await pumpHome(tester);
    await emit(tester, {'type': 'state', 'running': true});
    await openAdvanced(tester);
    await tapPitchSwitch(tester);
    expect(find.byType(PitchPanel), findsNothing);
    calls.clear();
    await tapPitchSwitch(tester);
    expect(find.byType(PitchPanel), findsOneWidget);
    expect(calls, contains('monitor:true'));
    expect(calls, isNot(contains('monitor:false')));
  });

  testWidgets('saved pitchView=false: no panel and the monitor stays off',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'pitchView': false});
    await pumpHome(tester);
    await emit(tester, {'type': 'state', 'running': true});
    expect(find.byType(PitchPanel), findsNothing);
    expect(calls, isNot(contains('monitor:true')));
  });

  testWidgets('stop then restart shows the dash and an empty graph',
      (tester) async {
    await pumpHome(tester);
    await emit(tester, {'type': 'state', 'running': true});
    await voiced(tester);
    expect(find.text('라'), findsOneWidget);
    expect(historyOf(tester).length, 3);

    await emit(tester, {'type': 'state', 'running': false});
    await emit(tester, {'type': 'state', 'running': true});
    expect(find.text('–'), findsOneWidget);
    expect(find.text('라'), findsNothing);
    expect(historyOf(tester).length, 0);
  });

  testWidgets('samples arriving while the view is off are not kept',
      (tester) async {
    await bigView(tester);
    await pumpHome(tester);
    await emit(tester, {'type': 'state', 'running': true});
    await openAdvanced(tester);
    await tapPitchSwitch(tester); // off
    await voiced(tester, 5);
    await tapPitchSwitch(tester); // on again
    expect(historyOf(tester).length, 0);
    expect(find.text('–'), findsOneWidget);
  });

  testWidgets('background turns the monitor off, resume turns it on and resets',
      (tester) async {
    await pumpHome(tester);
    await emit(tester, {'type': 'state', 'running': true});
    await voiced(tester);
    expect(historyOf(tester).length, 3);

    calls.clear();
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
    expect(calls, contains('monitor:false'));
    expect(calls, isNot(contains('monitor:true')));

    calls.clear();
    for (final s in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
    await tester.pump();
    expect(calls, contains('monitor:true'));
    expect(historyOf(tester).length, 0);
    expect(find.text('–'), findsOneWidget);
    // Let the store lookup that resume starts (Purchases.init) time out.
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('silence does not repaint the graph, a voiced frame does',
      (tester) async {
    await pumpHome(tester);
    await emit(tester, {'type': 'state', 'running': true});
    final tick = tester.widget<PitchPanel>(find.byType(PitchPanel)).tick;
    var n = 0;
    tick.addListener(() => n++);
    for (var i = 0; i < 5; i++) {
      await emit(tester, {'type': 'level', 'rms': 0.0, 'hz': 0.0});
    }
    expect(n, 0);
    await voiced(tester, 3);
    expect(n, greaterThan(0));
  });

  testWidgets('a sharp note does not change the panel height at text scale 2',
      (tester) async {
    final current = ValueNotifier<double?>(60); // C4 (도)
    final history = PitchHistory(100);
    addTearDown(current.dispose);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(2)),
        child: child!,
      ),
      home: Scaffold(
        body: PitchPanel(
            current: current, history: history, tick: ValueNotifier(0)),
      ),
    ));
    final natural = tester.getSize(find.byType(PitchPanel));
    current.value = 61; // C#4 (도#)
    await tester.pump();
    expect(find.byKey(const Key('pitchKorean')), findsOneWidget);
    expect(tester.getSize(find.byType(PitchPanel)), natural);
    current.value = null;
    await tester.pump();
    expect(tester.getSize(find.byType(PitchPanel)), natural);
  });

  test('graph helpers ignore non-finite values', () {
    expect(pitchGraphCenter([double.nan, double.infinity]), isNull);
    expect(pitchGraphCenter([60, double.nan, 62, 61]), 61);
    final segs =
        pitchGraphSegments([60, double.nan, 61], 10, const Size(90, 72));
    expect(segs.length, 2);
    for (final seg in segs) {
      for (final o in seg) {
        expect(o.dx.isFinite && o.dy.isFinite, isTrue);
      }
    }
  });

  testWidgets('earphone tip shows only while running on the speaker',
      (tester) async {
    const tip = Key('speakerEarphoneTip');
    await pumpHome(tester);

    // Speaker route but not running: no tip.
    nativeRoute = {'output': 'speaker', 'mode': 'raw'};
    await emit(tester, {'type': 'route', ...nativeRoute});
    expect(find.byKey(tip), findsNothing);

    await emit(tester, {'type': 'state', 'running': true});
    expect(find.byKey(tip), findsOneWidget);
    expect(find.text('이어폰을 연결하면 하울링 없이 더 크게 들을 수 있어요'), findsOneWidget);

    nativeRoute = {'output': 'wired', 'mode': 'raw'};
    await emit(tester, {'type': 'route', ...nativeRoute});
    await tester.pump(const Duration(seconds: 2)); // delayed route re-read
    expect(find.byKey(tip), findsNothing);
  });
}
