import 'package:echomic/home_screen.dart';
import 'package:echomic/pitch_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _audio = MethodChannel('com.dailightstudio.echomic/audio');
const _events = EventChannel('com.dailightstudio.echomic/events');

const _wakelock =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <String>[];
  MockStreamHandlerEventSink? sink;

  setUp(() {
    calls.clear();
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      calls.add(call.method == 'setPitchMonitor'
          ? 'monitor:${call.arguments['on']}'
          : call.method);
      if (call.method == 'routeInfo') return <String, Object?>{};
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
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, null);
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
}
