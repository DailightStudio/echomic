import 'dart:async';

import 'package:echomic/analytics.dart';
import 'package:echomic/home_screen.dart';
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
  final feedbacks = <double>[];
  MockStreamHandlerEventSink? sink;
  var nativeRoute = <String, Object?>{};
  Completer<void>? holdRoute; // routeInfo replies only once this completes

  setUp(() {
    mockConsent();
    feedbacks.clear();
    nativeRoute = {};
    holdRoute = null;
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      if (call.method == 'setEchoFeedback') {
        feedbacks.add((call.arguments['feedback'] as num).toDouble());
      }
      if (call.method == 'routeInfo') {
        await holdRoute?.future;
        return nativeRoute;
      }
      if (call.method == 'start') return true;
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
    Analytics.propTap = null;
  });

  Future<void> emit(WidgetTester tester, Map<String, Object?> e) async {
    sink!.success(e);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }

  // A route event also schedules a delayed re-read (700 ms); let it run.
  Future<void> route(WidgetTester tester, String output, String mode) async {
    nativeRoute = {'output': output, 'mode': mode};
    await emit(tester, {'type': 'route', ...nativeRoute});
    await tester.pump(const Duration(milliseconds: 800));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> pumpRunning(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    await emit(tester, {'type': 'state', 'running': true});
  }

  Slider feedbackSlider(WidgetTester tester) => tester.widget<Slider>(
      find.byWidgetPredicate((w) => w is Slider && w.max == 0.8));

  Future<void> slideTo(WidgetTester tester, double v) async {
    feedbackSlider(tester).onChanged!(v);
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('slider value is capped on the speaker and raw elsewhere',
      (tester) async {
    await pumpRunning(tester);
    await slideTo(tester, 0.8);
    expect(feedbacks.last, 0.8);

    await route(tester, 'speaker', 'speaker_aec');
    expect(feedbacks.last, kSpeakerMaxFeedback);
    expect(find.byKey(const Key('speakerCapNote')), findsOneWidget);

    // Dragging while on the speaker sends the cap, not the raw value.
    feedbacks.clear();
    await slideTo(tester, 0.7);
    expect(feedbacks, isNotEmpty);
    expect(feedbacks.every((f) => f == kSpeakerMaxFeedback), isTrue);

    await route(tester, 'wired', 'raw');
    expect(feedbacks.last, 0.7);
    expect(find.byKey(const Key('speakerCapNote')), findsNothing);
  });

  testWidgets('cap holds on the speaker even with speaker mode off',
      (tester) async {
    await pumpRunning(tester);
    await slideTo(tester, 0.8);
    await route(tester, 'speaker', 'raw');
    expect(feedbacks.last, kSpeakerMaxFeedback);
    expect(find.byKey(const Key('speakerCapNote')), findsOneWidget);
  });

  testWidgets('a preset tapped on the speaker sends the capped value',
      (tester) async {
    await pumpRunning(tester);
    await route(tester, 'speaker', 'speaker_aec');
    feedbacks.clear();
    await tester.tap(find.text('동굴')); // feedback 0.55
    await tester.pump(const Duration(milliseconds: 100));
    expect(feedbacks, [kSpeakerMaxFeedback]);

    await route(tester, 'wired', 'raw');
    expect(feedbacks.last, 0.55);
  });

  testWidgets('label does not name a cap the value does not exceed',
      (tester) async {
    await pumpRunning(tester);
    await route(tester, 'speaker', 'speaker_aec');
    await slideTo(tester, 0.354);
    expect(find.byKey(const Key('speakerCapNote')), findsNothing);
    await slideTo(tester, 0.4);
    expect(find.byKey(const Key('speakerCapNote')), findsOneWidget);
  });

  testWidgets('a native-side stop clears speaker mode', (tester) async {
    await pumpRunning(tester);
    await route(tester, 'speaker', 'speaker_aec');
    expect(find.text('노래하세요 · 스피커'), findsOneWidget);
    await emit(
        tester, {'type': 'state', 'running': false, 'reason': 'background'});

    // Next start, before the route read answers: nothing left over from the
    // session that ended natively.
    final hold = holdRoute = Completer<void>();
    nativeRoute = {'output': 'wired', 'mode': 'raw'};
    await emit(tester, {'type': 'state', 'running': true});
    hold.complete();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('노래하세요 · 스피커'), findsNothing);
    expect(find.text('노래하세요 · 이어폰'), findsOneWidget);
  });

  testWidgets('route settling mid-session updates last_output',
      (tester) async {
    final props = <String, String>{};
    Analytics.propTap = (n, v) => props[n] = v;
    await pumpRunning(tester);
    await route(tester, 'wired', 'raw');
    expect(props['last_output'], 'wired');
    await route(tester, 'speaker', 'speaker_aec');
    expect(props['last_output'], 'speaker');
  });
}
