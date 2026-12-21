import 'package:echomic/ads.dart';
import 'package:echomic/audio_engine.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/premium.dart';
import 'package:echomic/premium_sheet.dart';
import 'package:echomic/premium_widgets.dart';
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
  final calls = <String, List<Object?>>{};
  MockStreamHandlerEventSink? sink;
  // Runs inside the engine's start call, and decides what it answers.
  bool Function()? onEngineStart;

  void arrange([Map<String, Object> prefs = const {}]) {
    SharedPreferences.setMockInitialValues({'guideShown': true, ...prefs});
  }

  setUp(() {
    mockConsent();
    calls.clear();
    sink = null;
    onEngineStart = null;
    arrange();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      (calls[call.method] ??= []).add(call.arguments);
      if (call.method == 'routeInfo') return <String, Object?>{};
      if (call.method == 'start') return onEngineStart?.call() ?? true;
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
    messenger.setMockStreamHandler(_events,
        MockStreamHandler.inline(onListen: (args, events) {
      sink = events;
    }));
  });

  tearDown(() {
    unmockConsent();
    Premium.reset();
    Ads.removed.value = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, null);
    messenger.setMockMethodCallHandler(_permissions, null);
    messenger.setMockMessageHandler(_wakelock, null);
    messenger.setMockStreamHandler(_events, null);
  });

  Future<void> pumpHome(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> start(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Slider toneSlider(WidgetTester tester) =>
      tester.widget<Slider>(find.descendant(
          of: find
              .ancestor(of: find.text('에코 음색'), matching: find.byType(Row))
              .first,
          matching: find.byType(Slider)));

  double? lastTone() =>
      (calls['setEchoTone']?.last as Map?)?['tone'] as double?;

  testWidgets('locked chip opens the sheet and leaves the preset alone',
      (tester) async {
    await pumpHome(tester);
    // 3 locked chips + the tone slider, marked by a crown, never a lock.
    expect(
        tester
            .widgetList<PremiumChip>(find.byType(PremiumChip))
            .where((c) => c.locked),
        hasLength(3));
    expect(find.byType(LockedSlider), findsOneWidget);
    expect(find.byIcon(Icons.lock_outline), findsNothing);
    expect(find.byIcon(Icons.lock), findsNothing);
    await tester.tap(find.text('빈티지'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PremiumSheet), findsOneWidget);
    // Sheet dismissed without buying: still on the default preset, no tone.
    await tester.tapAt(const Offset(5, 5));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PremiumSheet), findsNothing);
    expect(calls['setEchoDelay'], isNull);
    expect(calls['setEchoTone'], isNull);
    expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '노래방'))
            .selected,
        isTrue);
  });

  testWidgets('with premium a style applies delay, reverb and tone',
      (tester) async {
    await Premium.grantTrial(Premium.trialLength);
    await pumpHome(tester);
    expect(find.byIcon(Icons.lock_outline), findsNothing);
    expect(find.byType(LockedSlider), findsNothing);
    expect(find.text('프리미엄'), findsNothing); // no pill, no upsell mark
    expect(
        tester
            .widgetList<PremiumChip>(find.byType(PremiumChip))
            .any((c) => c.locked),
        isFalse);
    await tester.tap(find.text('빈티지'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(PremiumSheet), findsNothing);
    expect((calls['setEchoDelay']!.last as Map)['delayMs'], 300.0);
    expect(lastTone(), 0.7);
    expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '빈티지'))
            .selected,
        isTrue);
    // A free preset takes the tone back to 0.
    await tester.tap(find.text('원음'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(lastTone(), 0.0);
    Premium.reset(); // its expiry timer must not outlive the test
  });

  testWidgets('tone slider is locked, then live with premium', (tester) async {
    await pumpHome(tester);
    expect(toneSlider(tester).onChanged, isNull);
    await tester.tap(find.text('에코 음색'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PremiumSheet), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pump(const Duration(seconds: 1));

    await Premium.grantTrial(Premium.trialLength);
    await tester.pump();
    toneSlider(tester).onChanged!(0.5);
    await tester.pump(const Duration(milliseconds: 100));
    expect(lastTone(), 0.5);
    Premium.reset(); // its expiry timer must not outlive the test
  });

  testWidgets('a locked chip while the mic runs opens the sheet, unchanged',
      (tester) async {
    await pumpHome(tester);
    await start(tester);
    expect(AudioEngine.instance.isRunning, isTrue);
    await tester.tap(find.text('터널'));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(PremiumSheet), findsOneWidget);
    expect(find.text('터널 스타일은 프리미엄이에요'), findsOneWidget);
    expect(find.textContaining('마이크를 끈 뒤'), findsNothing);
    expect(calls['setEchoTone']!.length, 1); // only the start-up value
    expect(lastTone(), 0.0);
    await tester.tapAt(const Offset(5, 5));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PremiumSheet), findsNothing);
    expect(lastTone(), 0.0, reason: 'closing without buying changes nothing');
  });

  testWidgets('an owner never sees a lock, a premium pill or a locked slider',
      (tester) async {
    Ads.removed.value = true;
    await Premium.load();
    await pumpHome(tester);
    expect(Premium.entitled, isTrue);
    expect(find.byType(LockedSlider), findsNothing);
    expect(find.byType(PremiumPill), findsNothing);
    expect(find.byIcon(Icons.lock_outline), findsNothing);
    expect(
        tester
            .widgetList<PremiumChip>(find.byType(PremiumChip))
            .any((c) => c.locked),
        isFalse);
    await start(tester);
    expect(find.byType(LockedSlider), findsNothing);
    expect(find.byIcon(Icons.lock_outline), findsNothing);
  });

  testWidgets('a stored premium tone does not survive without premium',
      (tester) async {
    arrange({
      'echoDelayMs': 420.0,
      'echoFeedback': 0.5,
      'reverbMix': 0.7,
      'echoTone': 0.9,
    });
    await pumpHome(tester);
    await start(tester);
    // The free sliders keep their values; only the tone goes.
    expect((calls['setEchoDelay']!.last as Map)['delayMs'], 420.0);
    expect(lastTone(), 0.0);
    final p = await SharedPreferences.getInstance();
    expect(p.getDouble('echoTone'), 0.0);
    expect(p.getDouble('echoDelayMs'), 420.0);
  });

  testWidgets('a stored premium style is kept while entitled', (tester) async {
    await Premium.grantTrial(Premium.trialLength);
    arrange({
      'echoDelayMs': 420.0,
      'echoFeedback': 0.5,
      'reverbMix': 0.7,
      'echoTone': 0.9,
    });
    await pumpHome(tester);
    await start(tester);
    expect((calls['setEchoDelay']!.last as Map)['delayMs'], 420.0);
    expect(lastTone(), 0.9);
    Premium.reset();
  });

  group('a lapsed trial does not carry its sound into a new session', () {
    final t0 = DateTime(2026, 12, 21, 12);
    var clock = t0;
    const storedVintage = {
      'echoDelayMs': 300.0,
      'echoFeedback': 0.45,
      'reverbMix': 0.25,
      'echoTone': 0.7,
    };

    setUp(() {
      clock = t0;
      Premium.now = () => clock;
    });

    Future<void> entitledHome(WidgetTester tester) async {
      await Premium.grantTrial(Premium.trialLength);
      arrange(storedVintage);
      await pumpHome(tester);
      expect(
          tester
              .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '빈티지'))
              .selected,
          isTrue);
    }

    testWidgets('trial over by the clock at Start: the engine gets the default',
        (tester) async {
      await entitledHome(tester);
      // The expiry timer has not fired (device slept), so nobody refreshed.
      clock = t0.add(const Duration(minutes: 16));
      expect(Premium.active.value, isTrue);
      expect(Premium.entitled, isFalse);
      await start(tester);
      expect((calls['setEchoDelay']!.last as Map)['delayMs'], 300.0);
      expect(lastTone(), 0.0);
      final p = await SharedPreferences.getInstance();
      expect(p.getDouble('echoTone'), 0.0);
      Premium.reset();
    });

    testWidgets('trial ends while stopped: the style falls back at once',
        (tester) async {
      await entitledHome(tester);
      clock = t0.add(const Duration(minutes: 16));
      Premium.refresh();
      await tester.pump();
      expect(Premium.active.value, isFalse);
      expect(
          tester
              .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '빈티지'))
              .selected,
          isFalse);
      final p = await SharedPreferences.getInstance();
      expect(p.getDouble('echoTone'), 0.0);
      Premium.reset();
    });

    testWidgets(
        'trial ends while stopped: free slider values stay, the user is told',
        (tester) async {
      await Premium.grantTrial(Premium.trialLength);
      arrange({
        'echoDelayMs': 333.0,
        'echoFeedback': 0.4,
        'reverbMix': 0.55,
        'echoTone': 0.5,
      });
      await pumpHome(tester);
      expect(find.byType(SnackBar), findsNothing);
      clock = t0.add(const Duration(minutes: 16));
      Premium.refresh();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      final p = await SharedPreferences.getInstance();
      expect(p.getDouble('echoTone'), 0.0);
      expect(p.getDouble('echoDelayMs'), 333.0);
      expect(p.getDouble('echoFeedback'), 0.4);
      expect(p.getDouble('reverbMix'), 0.55);
      expect(find.text('체험이 끝나 기본 스타일로 돌아왔어요'), findsOneWidget);
      expect(find.widgetWithText(SnackBarAction, '프리미엄'), findsOneWidget);
      // no premium style is lit, and no default preset either: the sliders are the user's
      expect(
          tester
              .widgetList<ChoiceChip>(find.byType(ChoiceChip))
              .where((c) => c.selected),
          isEmpty);
      Premium.reset();
    });

    testWidgets('a trial found over at launch resets the tone without a notice',
        (tester) async {
      arrange({'echoDelayMs': 333.0, 'echoTone': 0.5});
      await pumpHome(tester);
      await tester.pump(const Duration(milliseconds: 500));
      final p = await SharedPreferences.getInstance();
      expect(p.getDouble('echoTone'), 0.0);
      expect(p.getDouble('echoDelayMs'), 333.0);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a session in progress keeps its sound until it stops',
        (tester) async {
      await entitledHome(tester);
      await start(tester);
      expect(lastTone(), 0.7);
      final delayCalls = calls['setEchoDelay']!.length;
      clock = t0.add(const Duration(minutes: 16));
      Premium.refresh();
      await tester.pump();
      expect(calls['setEchoDelay']!.length, delayCalls);
      expect(lastTone(), 0.7);
      await tester.tap(find.byIcon(Icons.stop_rounded));
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 50));
      }
      final p = await SharedPreferences.getInstance();
      expect(p.getDouble('echoTone'), 0.0);
      Premium.reset();
    });

    bool vintageSelected(WidgetTester tester) => tester
        .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '빈티지'))
        .selected;

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 3; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    for (final reason in ['user', 'interruption', 'unplug']) {
      testWidgets(
          'trial ends while singing, engine stopped from outside ($reason): '
          'the style falls back', (tester) async {
        await entitledHome(tester);
        await start(tester);
        clock = t0.add(const Duration(minutes: 16));
        Premium.refresh();
        await tester.pump();
        expect(vintageSelected(tester), isTrue); // plays on while running
        // 정지 in the notification, a call, the headset pulled out: the engine
        // says so, the stop button was never pressed.
        sink!.success({'type': 'state', 'running': false, 'reason': reason});
        await settle(tester);
        expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
        expect(vintageSelected(tester), isFalse);
        final p = await SharedPreferences.getInstance();
        expect(p.getDouble('echoDelayMs'), 300.0);
        expect(p.getDouble('echoTone'), 0.0);
        Premium.reset();
      });
    }

    testWidgets(
        'trial ends while Start is under way: the engine falls back with the '
        'screen', (tester) async {
      await entitledHome(tester);
      // After the check at Start and the premium values it let through,
      // before the screen knows the engine runs.
      onEngineStart = () {
        clock = t0.add(const Duration(minutes: 16));
        Premium.refresh();
        return true;
      };
      await start(tester);
      expect((calls['setEchoTone']!.first as Map)['tone'], 0.7);
      expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
      expect(vintageSelected(tester), isFalse);
      expect((calls['setEchoDelay']!.last as Map)['delayMs'], 300.0);
      expect(lastTone(), 0.0);
      final p = await SharedPreferences.getInstance();
      expect(p.getDouble('echoTone'), 0.0);
      Premium.reset();
    });

    testWidgets('trial ends during a Start that fails: the style falls back',
        (tester) async {
      await entitledHome(tester);
      onEngineStart = () {
        clock = t0.add(const Duration(minutes: 16));
        Premium.refresh();
        return false;
      };
      await start(tester);
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
      expect(vintageSelected(tester), isFalse);
      final p = await SharedPreferences.getInstance();
      expect(p.getDouble('echoTone'), 0.0);
      Premium.reset();
    });

    testWidgets('a tone slider drag after the trial ended sends nothing',
        (tester) async {
      await entitledHome(tester);
      await start(tester);
      final sent = calls['setEchoTone']!.length;
      clock = t0.add(const Duration(minutes: 16));
      toneSlider(tester).onChanged!(0.2); // thumb still down at expiry
      await tester.pump(const Duration(milliseconds: 100));
      expect(calls['setEchoTone']!.length, sent);
      expect(lastTone(), 0.7);
      expect(find.byType(LockedSlider), findsOneWidget);
      Premium.reset();
    });
  });
}
