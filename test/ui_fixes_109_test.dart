import 'dart:math' as math;

import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
import 'package:echomic/pitch.dart';
import 'package:echomic/pitch_score.dart';
import 'package:echomic/premium_widgets.dart';
import 'package:echomic/ui_colors.dart';
import 'package:echomic/ui_kit.dart';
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

/// WCAG relative luminance and contrast ratio (opaque colours).
double _lum(Color c) {
  double lin(double v) =>
      v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
}

double _contrast(Color a, Color b) {
  final la = _lum(a), lb = _lum(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

/// [fg] (with its alpha) painted over [bg].
Color _over(Color fg, Color bg) => Color.alphaBlend(fg, bg);

/// Layout of the 1.0.9 screens, regression-tested from the review fixes
/// (`.agent_handoff/ui_fixes_109.md`).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  MockStreamHandlerEventSink? sink;
  var micGranted = true;
  var nativeRoute = <String, Object?>{};

  setUp(() {
    micGranted = true;
    nativeRoute = {};
    SharedPreferences.setMockInitialValues({'guideShown': true});
    mockConsent();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      if (call.method == 'routeInfo') return nativeRoute;
      if (call.method == 'start' || call.method == 'startRecording') {
        return true;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_permissions, (call) async {
      if (call.method == 'requestPermissions') {
        return {
          for (final id in call.arguments as List) id: micGranted ? 1 : 0
        };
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
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, null);
    messenger.setMockMethodCallHandler(_permissions, null);
    messenger.setMockMessageHandler(_wakelock, null);
    messenger.setMockStreamHandler(_events, null);
  });

  Future<void> phone(WidgetTester tester, double textScale) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  }

  Future<void> emit(WidgetTester tester, Map<String, Object?> e) async {
    sink!.success(e);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }

  Future<void> pumpApp(WidgetTester tester) async {
    await tester.pumpWidget(const EchomicApp());
    await tester.pump(const Duration(milliseconds: 50));
  }

  /// Every exception the framework caught (overflows are reported, not thrown).
  List<Object> caught(WidgetTester tester) {
    final all = <Object>[];
    Object? e;
    while ((e = tester.takeException()) != null) {
      all.add(e!);
    }
    return all;
  }

  const score100 = PitchScore(
    total: 100,
    accuracy: 100,
    steadiness: 100,
    low: NoteInfo(48, 0),
    high: NoteInfo(79, 0),
    voicedSeconds: 3725,
    heldNotes: 40,
  );

  for (final scale in [1.3, 2.0]) {
    group('360x640 at text scale $scale: no overflow', () {
      testWidgets('home, idle, advanced section open', (tester) async {
        await phone(tester, scale);
        await pumpApp(tester);
        await tester.ensureVisible(find.text('고급 설정'));
        await tester.tap(find.text('고급 설정'));
        await tester.pumpAndSettle();
        expect(caught(tester), isEmpty);
      });

      testWidgets('home, live, recording, slow link', (tester) async {
        await phone(tester, scale);
        await pumpApp(tester);
        await emit(tester, {'type': 'state', 'running': true});
        nativeRoute = {
          'output': 'speaker',
          'mode': 'speaker_aec',
          'latencyMs': 254.0,
        };
        await emit(tester, {'type': 'route', ...nativeRoute});
        await tester.pump(const Duration(milliseconds: 800));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 100));
        await emit(tester, {'type': 'record', 'recording': true});
        expect(find.byKey(const Key('latencyPill')), findsOneWidget);
        expect(find.byKey(const Key('pinnedMix')), findsOneWidget);
        expect(caught(tester), isEmpty);
      });

      testWidgets('premium sheet', (tester) async {
        await phone(tester, scale);
        await pumpApp(tester);
        await tester.ensureVisible(find.text('프리미엄').first);
        await tester.tap(find.text('프리미엄').first);
        await tester.pump(
            const Duration(milliseconds: 600)); // the home pulse never settles
        expect(find.text('에코마이크 프리미엄'), findsOneWidget);
        expect(caught(tester), isEmpty);
      });

      testWidgets('pitch score sheet at 100', (tester) async {
        await phone(tester, scale);
        await tester.pumpWidget(const MaterialApp(
          home: Scaffold(
            body: PitchScoreSheet(score: score100, best: 100, isNewBest: false),
          ),
        ));
        expect(find.byKey(const Key('pitchScoreTotal')), findsOneWidget);
        expect(caught(tester), isEmpty);
      });

      testWidgets('slider tiles: locked and plain labels are not clipped',
          (tester) async {
        await phone(tester, scale);
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                LockedSlider(
                    label: '에코 음색', value: 0, min: 0, max: 1, onTap: () {}),
              ],
            ),
          ),
        ));
        expect(caught(tester), isEmpty);
        final label = tester.getSize(find.text('에코 음색'));
        final row = tester.getSize(find.byType(LockedSlider));
        expect(row.height, greaterThanOrEqualTo(48));
        expect(row.height, greaterThanOrEqualTo(label.height));
      });

      testWidgets('app bar logo shrinks beside the actions', (tester) async {
        await phone(tester, scale);
        await pumpApp(tester);
        expect(find.text('에코마이크'), findsOneWidget);
        expect(caught(tester), isEmpty);
      });
    });
  }

  testWidgets('a disabled GradientButton is muted, an enabled one is not',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            const GradientButton(key: Key('off'), label: '꺼짐'),
            GradientButton(key: const Key('on'), label: '켜짐', onPressed: () {}),
          ],
        ),
      ),
    ));
    double opacityOf(String key) => tester
        .widget<Opacity>(find
            .descendant(
                of: find.byKey(Key(key)), matching: find.byType(Opacity))
            .first)
        .opacity;
    expect(opacityOf('off'), lessThan(0.5));
    expect(opacityOf('on'), 1);
    // The gradient is painted inside the Opacity (an Ink on the page's Material
    // ignores it and the button stays full gold).
    expect(find.byType(Ink), findsNothing);
    final gradient = find.byWidgetPredicate((w) =>
        w is DecoratedBox &&
        w.decoration is BoxDecoration &&
        (w.decoration as BoxDecoration).gradient != null);
    expect(
        find.descendant(
            of: find.descendant(
                of: find.byKey(const Key('off')),
                matching: find.byType(Opacity)),
            matching: gradient),
        findsOneWidget);
  });

  testWidgets('the record button keeps its State when recording toggles',
      (tester) async {
    await phone(tester, 1.0);
    await pumpApp(tester);
    await emit(tester, {'type': 'state', 'running': true});
    final button = find
        .byWidgetPredicate((w) => w.runtimeType.toString() == '_RecordButton');
    expect(button, findsOneWidget);
    final before = tester.state(button);
    await emit(tester, {'type': 'record', 'recording': true});
    expect(tester.state(button), same(before));
    await emit(tester, {'type': 'record', 'recording': false});
    expect(tester.state(button), same(before));
  });

  testWidgets('the idle hero title follows an error status', (tester) async {
    micGranted = false;
    await phone(tester, 2.0);
    await pumpApp(tester);
    expect(find.text('노래할 준비 됐나요?'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('권한 필요'), findsOneWidget);
    expect(find.text('마이크 권한이 필요해요'), findsOneWidget);
    expect(find.text('노래할 준비 됐나요?'), findsNothing);
    // Not clipped by the hero's box at 2x text: both lines are laid out in view.
    final status = tester.getRect(find.text('권한 필요'));
    final title = tester.getRect(find.text('마이크 권한이 필요해요'));
    expect(status.top, greaterThanOrEqualTo(0));
    expect(title.top, greaterThan(status.top));
    expect(caught(tester), isEmpty);
  });

  test('MR cover colours depend on the file, not on its place in the list', () {
    final files = [for (var i = 0; i < 40; i++) 'mr_$i.m4a'];
    final before = {for (final f in files) f: mrCoverColors(f)};
    // "Deleting" the first ten shifts every index; the survivors keep their colour.
    for (final f in files.skip(10)) {
      expect(mrCoverColors(f), before[f], reason: f);
    }
    expect(before.values.toSet().length, greaterThan(1),
        reason: 'the presets are all in use');
  });

  group('contrast tokens are at least 3:1', () {
    // The deck colour of the theme (surfaceContainerHigh).
    const deck = Color(0xFF1F1829);
    test('inactive track on the panel, stage and deck', () {
      for (final bg in [kPanel, kStageBg, deck]) {
        expect(_contrast(kTrackOff, bg), greaterThanOrEqualTo(3.0),
            reason: '$bg');
      }
    });

    test('neutral latency outline on the panel', () {
      expect(_contrast(kNeutralLine, kPanel), greaterThanOrEqualTo(3.0));
    });

    test('disabled MR play button on the panel', () {
      expect(_contrast(_over(kMrPlayDisabled, kPanel), kPanel),
          greaterThanOrEqualTo(3.0));
    });

    test('the helper itself: black on white is 21:1', () {
      expect(_contrast(Colors.black, Colors.white), closeTo(21, 0.01));
    });
  });
}
