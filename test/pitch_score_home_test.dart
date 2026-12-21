import 'dart:math' as math;

import 'package:echomic/analytics.dart';
import 'package:echomic/home_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _audio = MethodChannel('com.dailightstudio.echomic/audio');
const _events = EventChannel('com.dailightstudio.echomic/events');
const _permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
const _wakelock =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';

const _ump = 'plugins.flutter.io/google_mobile_ads/ump';

double _hz(int midi) => 440 * math.pow(2, (midi - 69) / 12).toDouble();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  MockStreamHandlerEventSink? sink;
  final logged = <String, Map<String, Object>>{};

  setUp(() {
    logged.clear();
    Analytics.logTap = (name, params) => logged[name] = params;
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      if (call.method == 'routeInfo') return <String, Object?>{};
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
    // Consent is refused, so no ad is ever requested.
    messenger.setMockMessageHandler(_ump, (data) async {
      final method = const StandardMessageCodec().readValue(ReadBuffer(data!));
      return const StandardMethodCodec().encodeSuccessEnvelope(
          method == 'ConsentInformation#canRequestAds' ? false : null);
    });
    messenger.setMockStreamHandler(
      _events,
      MockStreamHandler.inline(onListen: (args, events) {
        sink = events;
      }),
    );
  });

  tearDown(() {
    Analytics.logTap = null;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, null);
    messenger.setMockMethodCallHandler(_permissions, null);
    messenger.setMockMessageHandler(_wakelock, null);
    messenger.setMockMessageHandler(_ump, null);
    messenger.setMockStreamHandler(_events, null);
  });

  Future<void> start(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 50));
  }

  /// A tuned melody: [notes] notes of 2 s each (40 frames) with a short rest.
  Future<void> sing(WidgetTester tester, int notes) async {
    for (var n = 0; n < notes; n++) {
      for (var f = 0; f < 44; f++) {
        final voiced = f < 40;
        sink!.success({
          'type': 'level',
          'rms': voiced ? 0.2 : 0.0,
          'hz': voiced ? _hz(60 + n % 12) : 0.0,
        });
      }
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
    await tester.pump();
  }

  Future<void> stop(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.stop_rounded));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('a 25 s tuned melody then a user stop shows the score sheet',
      (tester) async {
    await start(tester);
    await sing(tester, 13);
    await stop(tester);

    expect(find.byKey(const Key('pitchScoreSheet')), findsOneWidget);
    final total = int.parse(
        tester.widget<Text>(find.byKey(const Key('pitchScoreTotal'))).data!);
    expect(total, greaterThanOrEqualTo(90));
    expect(find.byKey(const Key('pitchScoreNewBest')), findsOneWidget);
    expect(find.textContaining('도 · C4'), findsOneWidget);
    expect(logged['pitch_score'], {
      'score_bucket': Analytics.pitchScoreBucket(total),
      'best': 1,
    });
    final p = await SharedPreferences.getInstance();
    expect(p.getInt('pitchBest'), total);

    await tester.tap(find.text('확인'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const Key('pitchScoreSheet')), findsNothing);
  });

  testWidgets('a lower score keeps the best and says so', (tester) async {
    SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'pitchBest': 100});
    await start(tester);
    await sing(tester, 13);
    await stop(tester);
    expect(find.byKey(const Key('pitchScoreSheet')), findsOneWidget);
    expect(find.byKey(const Key('pitchScoreNewBest')), findsNothing);
    expect(find.text('최고 점수 100'), findsOneWidget);
    expect(logged['pitch_score']!['best'], 0);
    final p = await SharedPreferences.getInstance();
    expect(p.getInt('pitchBest'), 100);
  });

  testWidgets('5 s of singing shows no sheet', (tester) async {
    await start(tester);
    await sing(tester, 2);
    await stop(tester);
    expect(find.byKey(const Key('pitchScoreSheet')), findsNothing);
    expect(logged.containsKey('pitch_score'), isFalse);
  });

  test('score buckets', () {
    expect(
      [0, 49, 50, 69, 70, 84, 85, 100].map(Analytics.pitchScoreBucket),
      ['0-49', '0-49', '50-69', '50-69', '70-84', '70-84', '85-100', '85-100'],
    );
  });
}
