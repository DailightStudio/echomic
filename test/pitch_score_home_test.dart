import 'dart:math' as math;

import 'package:echomic/ads.dart';
import 'package:echomic/analytics.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/pitch.dart';
import 'package:echomic/pitch_score.dart';
import 'package:echomic/premium.dart';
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
    sessionClock = DateTime.now;
    Premium.reset();
    Ads.removed.value = false;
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
    // The first score ever has nothing to beat: no "new best" line, no confetti.
    expect(find.byKey(const Key('pitchScoreNewBest')), findsNothing);
    expect(find.byKey(const Key('pitchConfetti')), findsNothing);
    expect(find.text('최고 점수 $total'), findsOneWidget);
    expect(find.textContaining('도 · C4'), findsOneWidget);
    expect(logged['pitch_score'], {
      'score_bucket': Analytics.pitchScoreBucket(total),
      'best': 0, // nothing earlier to beat: same as the sheet (no "new best")
    });
    final p = await SharedPreferences.getInstance();
    expect(p.getInt('pitchBest'), total);

    await tester.tap(find.text('확인'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const Key('pitchScoreSheet')), findsNothing);
  });

  testWidgets('beating an earlier best celebrates with confetti',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'pitchBest': 10});
    await start(tester);
    await sing(tester, 13);
    await stop(tester);
    expect(find.byKey(const Key('pitchScoreNewBest')), findsOneWidget);
    expect(find.byKey(const Key('pitchConfetti')), findsOneWidget);
    expect(logged['pitch_score']!['best'], 1);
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
    expect(find.byKey(const Key('pitchConfetti')), findsNothing);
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

  testWidgets('a scored stop still counts the session for the interstitial',
      (tester) async {
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final t0 = DateTime(2026, 12, 21, 12);
    sessionClock = () => t0;
    await start(tester);
    await sing(tester, 13);
    sessionClock = () => t0.add(const Duration(minutes: 2));
    await stop(tester);
    expect(find.byKey(const Key('pitchScoreSheet')), findsOneWidget);
    final p = await SharedPreferences.getInstance();
    expect(p.getInt('adSessions'), 1);
  });

  testWidgets('toggling the pitch display ends the held note in progress',
      (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await start(tester);
    // Two short bursts of C3 around the toggle must not merge into one held
    // note (and so must not pull the range down to C3).
    Future<void> burst() async {
      for (var f = 0; f < 4; f++) {
        sink!.success({'type': 'level', 'rms': 0.2, 'hz': _hz(48)});
      }
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }

    await burst();
    await tester.tap(find.text('고급 설정'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final toggle = find.widgetWithText(SwitchListTile, '음정 표시');
    await tester.tap(toggle); // off
    await tester.pump();
    await tester.tap(toggle); // on
    await tester.pump();
    await burst();
    for (var f = 0; f < 4; f++) {
      sink!.success({'type': 'level', 'rms': 0.0, 'hz': 0.0});
    }
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await sing(tester, 13);
    await stop(tester);

    expect(find.byKey(const Key('pitchScoreSheet')), findsOneWidget);
    expect(find.textContaining('도 · C4 ~'), findsOneWidget,
        reason: 'the split C3 burst must not count as a held note');
  });

  testWidgets('resuming the app ends a trial whose timer never fired',
      (tester) async {
    final t0 = DateTime(2026, 12, 21, 12);
    var clock = t0;
    Premium.now = () => clock;
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    await Premium.grantTrial(Premium.trialLength);
    clock = t0.add(const Duration(minutes: 40));
    expect(Premium.active.value, isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(Premium.active.value, isFalse);
    // Let the store lookup that resume starts run into its time limits.
    await tester.pump(const Duration(seconds: 15));
    await tester.pump(const Duration(seconds: 15));
  });

  group('new best celebration', () {
    const score = PitchScore(
      total: 92,
      accuracy: 94,
      steadiness: 90,
      low: NoteInfo(60, 0),
      high: NoteInfo(72, 0),
      voicedSeconds: 42,
      heldNotes: 20,
    );

    Widget sheet({required bool newBest, bool reduceMotion = false}) =>
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(disableAnimations: reduceMotion),
            child: child!,
          ),
          home: Scaffold(
            body: PitchScoreSheet(score: score, best: 92, isNewBest: newBest),
          ),
        );

    testWidgets('the steadiness row is named 안정감: 100 reads as good',
        (tester) async {
      await tester.pumpWidget(sheet(newBest: false));
      expect(find.text('안정감'), findsOneWidget);
      expect(find.text('흔들림'), findsNothing);
      expect(find.text('90'), findsOneWidget);
    });

    testWidgets('a new best plays one burst that ends by itself',
        (tester) async {
      await tester.pumpWidget(sheet(newBest: true));
      expect(find.byKey(const Key('pitchConfetti')), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.byKey(const Key('pitchConfetti')), findsOneWidget);
      // The animation finishes: nothing keeps scheduling frames.
      await tester.pump(const Duration(seconds: 3));
      expect(tester.hasRunningAnimations, isFalse);
      expect(find.text('확인'), findsOneWidget);
    });

    testWidgets('rebuilding with the same colours does not repaint',
        (tester) async {
      final c = AnimationController(vsync: const TestVSync());
      addTearDown(c.dispose);
      List<Color> colors() => [Colors.red, Colors.green];
      expect(
          ConfettiPainter(c, colors())
              .shouldRepaint(ConfettiPainter(c, colors())),
          isFalse);
      expect(
          ConfettiPainter(c, colors())
              .shouldRepaint(ConfettiPainter(c, [Colors.red])),
          isTrue);
    });

    testWidgets('no burst without a new best', (tester) async {
      await tester.pumpWidget(sheet(newBest: false));
      expect(find.byKey(const Key('pitchConfetti')), findsNothing);
    });

    testWidgets('no burst with reduced motion, the text line stays',
        (tester) async {
      await tester.pumpWidget(sheet(newBest: true, reduceMotion: true));
      expect(find.byKey(const Key('pitchConfetti')), findsNothing);
      expect(find.byKey(const Key('pitchScoreNewBest')), findsOneWidget);
    });

    testWidgets('the burst does not take taps from the sheet', (tester) async {
      tester.view.physicalSize = const Size(800, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              builder: (_) => const PitchScoreSheet(
                  score: score, best: 92, isNewBest: true),
            ),
            child: const Text('열기'),
          ),
        ),
      ));
      await tester.tap(find.text('열기'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const Key('pitchConfetti')), findsOneWidget);
      await tester.tap(find.text('확인'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byKey(const Key('pitchScoreSheet')), findsNothing);
    });

    test('pieces fade out in the last third of the burst', () {
      expect(confettiAlpha(0), 1);
      expect(confettiAlpha(0.65), 1);
      expect(confettiAlpha(0.825), closeTo(0.5, 1e-9));
      expect(confettiAlpha(1), 0);
      expect(confettiAlpha(1.2), 0);
    });
  });

  test('score buckets', () {
    expect(
      [0, 49, 50, 69, 70, 84, 85, 100].map(Analytics.pitchScoreBucket),
      ['0-49', '0-49', '50-69', '50-69', '70-84', '70-84', '85-100', '85-100'],
    );
  });
}
