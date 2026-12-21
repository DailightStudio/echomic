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
import 'package:flutter/rendering.dart';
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

/// Regression tests for the re-review of e216114 (`.agent_handoff/ui_fixes_109_round2.md`).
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

  Future<void> phone(WidgetTester tester, double textScale,
      [Size size = const Size(360, 640)]) async {
    tester.view.physicalSize = size;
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

  Future<void> goLive(WidgetTester tester) async {
    await pumpApp(tester);
    await emit(tester, {'type': 'state', 'running': true});
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byKey(const Key('pinnedMix')), findsOneWidget);
  }

  // 1, 8: the inactive track must be 3:1 against the fill AND (with its
  // outline) against the page behind it.
  group('track colours', () {
    const deck = Color(0xFF1F1829);
    const sheet = Color(0xFF1B1824);

    test('the track body is 3:1 against every fill', () {
      for (final fill in [
        kNeonA,
        kNeonB,
        const Color(0xFFC9A8FF), // slider value / lavender fill
        kTune,
        kLockedFill,
      ]) {
        expect(_contrast(kTrackOff, fill), greaterThanOrEqualTo(3.0),
            reason: 'track vs $fill');
      }
    });

    test('the track outline is 3:1 against every background', () {
      for (final bg in [kPanel, kStageBg, deck, sheet, kTrackOff]) {
        expect(_contrast(kTrackEdge, bg), greaterThanOrEqualTo(3.0),
            reason: 'edge vs $bg');
      }
    });

    testWidgets('sliders and the level meter draw the outline', (tester) async {
      await phone(tester, 1.0);
      await goLive(tester);
      final theme = Theme.of(tester.element(find.byKey(const Key('pinnedMix'))))
          .sliderTheme;
      expect(theme.trackShape, isA<OutlinedSliderTrackShape>());
      expect(theme.inactiveTrackColor, kTrackOff);
      // The meter's unlit segments carry the edge.
      final edged = find.byWidgetPredicate((w) =>
          w is DecoratedBox &&
          w.decoration is BoxDecoration &&
          (w.decoration as BoxDecoration).border?.top.color == kTrackEdge);
      expect(edged, findsWidgets);
    });

    testWidgets('the pitch score bars are outlined', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: PitchScoreSheet(score: score100, best: 100, isNewBest: false),
        ),
      ));
      expect(find.byType(OutlinedTrack), findsWidgets);
    });

    testWidgets('the locked slider fill is 3:1 against its track',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: LockedSlider(
              label: '에코 음색', value: 0.5, min: 0, max: 1, onTap: () {}),
        ),
      ));
      final theme = SliderTheme.of(tester.element(find.byType(Slider)));
      expect(
          _contrast(theme.disabledActiveTrackColor!,
              theme.disabledInactiveTrackColor!),
          greaterThanOrEqualTo(3.0));
    });
  });

  // 2, 3: the pinned sliders keep the track they had, the cap is for short screens.
  group('pinned volume/echo sliders', () {
    // Slider box widths before round 1 shrank them (360 dp wide).
    for (final c in [(1.0, 87.0), (1.3, 78.0), (2.0, 59.0)]) {
      testWidgets('track is at least ${c.$2} dp at text scale ${c.$1}',
          (tester) async {
        await phone(tester, c.$1);
        await goLive(tester);
        final s = find.descendant(
            of: find.byKey(const Key('pinnedMix')),
            matching: find.byType(Slider));
        final a = tester.getRect(s.at(0)), b = tester.getRect(s.at(1));
        expect(a.width, greaterThanOrEqualTo(c.$2));
        expect(b.width, greaterThanOrEqualTo(c.$2));
        expect(a.width, b.width, reason: 'equal tracks');
        if (c.$1 > 1.1) {
          expect(b.top, greaterThanOrEqualTo(a.bottom), reason: 'stacked');
          expect(b.left, a.left);
        } else {
          expect(b.top, a.top, reason: 'side by side');
        }
        // The deck keeps a 16 dp inset (plus its 1 dp border).
        expect(tester.getRect(find.text('볼륨')).left, 17);
        // The value column stays inside the deck.
        expect(b.right, lessThanOrEqualTo(360 - 16));
        expect(caught(tester), isEmpty);
      });
    }

    testWidgets('the 1.3 cap is for short screens only', (tester) async {
      double scaleOf() => MediaQuery.textScalerOf(
              tester.element(find.byKey(const Key('pinnedMix'))))
          .scale(14);
      // The buttons under the sliders are capped whatever the height (round
      // 6), which leaves 640 dp enough room for the sliders at 2.0x.
      await phone(tester, 2.0, const Size(360, 600));
      await goLive(tester);
      expect(scaleOf(), closeTo(14 * 1.3, 0.01), reason: '600 dp is short');
      await tester.pumpWidget(const SizedBox());

      // Tall enough for the live card and the stacked sliders at 2.0x with the
      // scroll area still usable (round 3: the cap follows the real body height).
      await phone(tester, 2.0, const Size(360, 1100));
      await goLive(tester);
      expect(scaleOf(), closeTo(28, 0.01),
          reason: '1100 dp keeps the system scale');
      final s = find.descendant(
          of: find.byKey(const Key('pinnedMix')),
          matching: find.byType(Slider));
      expect(tester.getRect(s.at(1)).top,
          greaterThanOrEqualTo(tester.getRect(s.at(0)).bottom),
          reason: 'stacking follows the unclamped scale');
      expect(caught(tester), isEmpty);
    });
  });

  // 5, 15: a chip is no wider for its centred label.
  group('style chips', () {
    int rows(WidgetTester tester) => {
          for (final c in find.byType(ChoiceChip).evaluate())
            tester.getTopLeft(find.byWidget(c.widget)).dy.round()
        }.length;

    testWidgets('two rows on a 411 dp phone', (tester) async {
      await phone(tester, 1.0, const Size(411, 891));
      await pumpApp(tester);
      expect(rows(tester), 2);
    });

    testWidgets('three rows on 360 dp at text scale 1.3', (tester) async {
      await phone(tester, 1.3);
      await pumpApp(tester);
      expect(rows(tester), lessThanOrEqualTo(3));
    });

    testWidgets('the label sits in the middle of an unselected chip',
        (tester) async {
      await phone(tester, 1.0, const Size(411, 891));
      await pumpApp(tester);
      final chip = tester.getRect(find.widgetWithText(ChoiceChip, '동굴'));
      final label = tester.getRect(find.text('동굴'));
      expect(label.left - chip.left, closeTo(chip.right - label.right, 1.0));
    });
  });

  // 12: the slider tiles do not clip their label or value.
  for (final scale in [1.0, 1.3, 2.0]) {
    testWidgets('slider tiles hold their label and value at text scale $scale',
        (tester) async {
      await phone(tester, scale);
      await pumpApp(tester);
      final tiles = find
          .byWidgetPredicate((w) => w.runtimeType.toString() == '_SliderTile');
      expect(tiles, findsWidgets);
      for (final tile in tiles.evaluate()) {
        final box = tester.getRect(find.byWidget(tile.widget));
        final texts = find.descendant(
            of: find.byWidget(tile.widget), matching: find.byType(Text));
        expect(texts, findsNWidgets(2), reason: 'label and value');
        for (final t in texts.evaluate()) {
          final r = tester.getRect(find.byWidget(t.widget));
          expect(r.top, greaterThanOrEqualTo(box.top - 0.5));
          expect(r.bottom, lessThanOrEqualTo(box.bottom + 0.5));
          expect(r.left, greaterThanOrEqualTo(box.left - 0.5));
          expect(r.right, lessThanOrEqualTo(box.right + 0.5));
          final p = tester.renderObject<RenderParagraph>(find.descendant(
              of: find.byWidget(t.widget), matching: find.byType(RichText)));
          expect(p.didExceedMaxLines, isFalse,
              reason: '"${(t.widget as Text).data}" is cut off');
        }
      }
      expect(caught(tester), isEmpty);
    });
  }

  // 21: menus lift off the page.
  testWidgets('popup menus use a lighter surface, a border and a shadow',
      (tester) async {
    await pumpApp(tester);
    final theme = Theme.of(tester.element(find.byType(Scaffold).first));
    final popup = theme.popupMenuTheme;
    expect(popup.color, theme.colorScheme.surfaceContainerHighest);
    expect(popup.color, isNot(theme.scaffoldBackgroundColor));
    expect(popup.elevation, greaterThan(0));
    expect((popup.shape as RoundedRectangleBorder).side.width, greaterThan(0));
  });
}
