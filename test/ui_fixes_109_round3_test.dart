import 'package:echomic/ads.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
import 'package:echomic/premium_widgets.dart';
import 'package:echomic/ui_colors.dart';
import 'package:echomic/ui_kit.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:google_mobile_ads/src/ad_instance_manager.dart';
import 'package:google_mobile_ads/src/ump/user_messaging_codec.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _audio = MethodChannel('com.dailightstudio.echomic/audio');
const _events = EventChannel('com.dailightstudio.echomic/events');
const _permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
const _wakelock =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';

/// Regression tests for `.agent_handoff/ui_fixes_109_round3.md`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  MockStreamHandlerEventSink? sink;

  /// Height of the banner slot the mocked plugin reports (dp): a large anchored
  /// banner on a 360 dp phone.
  const adHeight = 112;

  setUp(() {
    Ads.resetForTesting();
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      if (call.method == 'routeInfo') return <String, Object?>{};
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
    messenger.setMockStreamHandler(_events,
        MockStreamHandler.inline(onListen: (args, events) {
      sink = events;
    }));
    // A real banner slot: consent allows ads and the plugin sizes the banner.
    messenger.setMockMethodCallHandler(
        MethodChannel('plugins.flutter.io/google_mobile_ads/ump',
            StandardMethodCodec(UserMessagingCodec())), (call) async {
      return call.method == 'ConsentInformation#canRequestAds' ? true : null;
    });
    messenger.setMockMethodCallHandler(
        MethodChannel('plugins.flutter.io/google_mobile_ads',
            StandardMethodCodec(AdMessageCodec())), (call) async {
      switch (call.method) {
        case 'MobileAds#initialize':
          return InitializationStatus({});
        case 'AdSize#getLargeAnchoredAdaptiveBannerAdSize':
        case 'AdSize#getAnchoredAdaptiveBannerAdSize':
          return adHeight;
        default:
          return null;
      }
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, null);
    messenger.setMockMethodCallHandler(_permissions, null);
    messenger.setMockMessageHandler(_wakelock, null);
    messenger.setMockStreamHandler(_events, null);
    messenger.setMockMethodCallHandler(
        MethodChannel('plugins.flutter.io/google_mobile_ads/ump',
            StandardMethodCodec(UserMessagingCodec())),
        null);
    messenger.setMockMethodCallHandler(
        MethodChannel('plugins.flutter.io/google_mobile_ads',
            StandardMethodCodec(AdMessageCodec())),
        null);
  });

  /// A phone: logical [size], text scale, and system bars (status bar, nav bar).
  void phone(WidgetTester tester, Size size, double textScale,
      {double top = 24, double bottom = 48}) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.view.padding = FakeViewPadding(top: top, bottom: bottom);
    tester.view.viewPadding = FakeViewPadding(top: top, bottom: bottom);
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  }

  Future<void> emit(WidgetTester tester, Map<String, Object?> e) async {
    sink!.success(e);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }

  /// The home screen with the ad slot sized, idle or with a live session.
  Future<void> pumpHome(WidgetTester tester, {required bool live}) async {
    await tester.pumpWidget(const EchomicApp());
    await tester.pump(const Duration(milliseconds: 50));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(tester.getSize(find.byType(AdBanner)).height, greaterThan(0),
        reason: 'the ad slot is present');
    if (live) {
      await emit(tester, {'type': 'state', 'running': true});
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.byKey(const Key('pinnedMix')), findsOneWidget);
    }
  }

  List<Object> caught(WidgetTester tester) {
    final all = <Object>[];
    Object? e;
    while ((e = tester.takeException()) != null) {
      all.add(e!);
    }
    return all;
  }

  double scrollHeight(WidgetTester tester) =>
      tester.getSize(find.byType(SingleChildScrollView).first).height;

  // 1, 8: the pinned chrome fits the body that is really there (AppBar, system bars
  // and the ad slot taken off) and leaves the settings a usable scroll area.
  group('pinned chrome on short screens', () {
    const phones = {
      'S23 360x780': (Size(360, 780), 24.0, 48.0),
      'iPhone mini 375x812': (Size(375, 812), 50.0, 34.0),
      '360x640': (Size(360, 640), 24.0, 48.0),
    };
    for (final e in phones.entries) {
      for (final scale in [1.0, 1.3, 2.0]) {
        for (final live in [false, true]) {
          testWidgets(
              '${e.key} at ${scale}x ${live ? 'live' : 'idle'}: no overflow, scroll area >= 120',
              (tester) async {
            phone(tester, e.value.$1, scale,
                top: e.value.$2, bottom: e.value.$3);
            await pumpHome(tester, live: live);
            expect(caught(tester), isEmpty);
            expect(scrollHeight(tester), greaterThanOrEqualTo(kMinScrollArea));
          });
        }
      }
    }

    testWidgets('a short phone keeps the sliders side by side (8)',
        (tester) async {
      phone(tester, const Size(360, 640), 1.3);
      await pumpHome(tester, live: true);
      final s = find.descendant(
          of: find.byKey(const Key('pinnedMix')),
          matching: find.byType(Slider));
      expect(tester.getTopLeft(s.at(1)).dy, tester.getTopLeft(s.at(0)).dy);
      expect(caught(tester), isEmpty);
    });

    testWidgets('a tall phone still stacks them at large text', (tester) async {
      phone(tester, const Size(411, 1000), 2.0);
      await pumpHome(tester, live: true);
      final s = find.descendant(
          of: find.byKey(const Key('pinnedMix')),
          matching: find.byType(Slider));
      expect(tester.getTopLeft(s.at(1)).dy,
          greaterThanOrEqualTo(tester.getBottomLeft(s.at(0)).dy));
      expect(scrollHeight(tester), greaterThanOrEqualTo(kMinScrollArea));
      expect(caught(tester), isEmpty);
    });

    testWidgets('a take that just ended does not overflow the shortest phone',
        (tester) async {
      phone(tester, const Size(360, 640), 2.0);
      await pumpHome(tester, live: true);
      await emit(tester, {'type': 'record', 'recording': true});
      await emit(tester, {
        'type': 'record',
        'recording': false,
        'reason': 'user',
        'path': '/tmp/a.wav',
        'durationMs': 83000
      });
      expect(find.byKey(const Key('savedCard')), findsOneWidget);
      expect(caught(tester), isEmpty);
    });

    test('the plan degrades in order: system scale, cap, side by side, 1.0',
        () {
      PinnedPlan plan(double body, double scale,
              {bool running = true, bool saved = false}) =>
          PinnedPlan.of(body, scale, running: running, saved: saved);
      expect(plan(1200, 2.0).maxScale, isNull);
      expect(plan(1200, 2.0).stacked, isTrue);
      expect(plan(531, 2.0).maxScale, kPinnedTextScaleMax);
      expect(plan(531, 2.0).stacked, isFalse);
      expect(plan(453, 1.3).maxScale, 1.0);
      expect(plan(453, 1.3).stacked, isFalse);
      expect(plan(531, 1.0).maxScale, isNull);
      // idle: only the deck is pinned, large text fits.
      expect(plan(531, 2.0, running: false).maxScale, isNull);
      // a system scale below 1 is never raised.
      expect(plan(300, 0.85).maxScale, 0.85);
    });
  });

  // 4: the outline is the inactive segment's; over the 6 dp active fill it would
  // show as a grey stripe inside the fill.
  group('outlined slider track', () {
    for (final dir in TextDirection.values) {
      testWidgets('strokes only the inactive side ($dir)', (tester) async {
        await tester.pumpWidget(MaterialApp(
          home: Directionality(
            textDirection: dir,
            child: Material(
              child: Center(
                child: SizedBox(
                  width: 300,
                  child: SliderTheme(
                    data: const SliderThemeData(
                        trackShape: OutlinedSliderTrackShape()),
                    child: Slider(value: 0.5, onChanged: (_) {}),
                  ),
                ),
              ),
            ),
          ),
        ));
        final box = tester.renderObject<RenderBox>(find.byType(Slider));
        final mid = box.size.width / 2;
        expect(
          box,
          paints
            ..something((name, args) {
              if (name != #clipRect) return false;
              final r = args.first as Rect;
              // value 0.5: the thumb is in the middle; LTR keeps what is to its
              // right, RTL what is to its left.
              return dir == TextDirection.ltr
                  ? (r.left - mid).abs() < 2 && r.right > mid
                  : (r.right - mid).abs() < 2 && r.left < mid;
            })
            ..rrect(color: kTrackEdge, style: PaintingStyle.stroke),
        );
      });
    }
  });

  // 5: keepWords works on characters, not UTF-16 units.
  test('keepWords does not split an emoji', () {
    final wj = String.fromCharCode(0x2060);
    String chars(List<int> c) => String.fromCharCodes(c);
    final thumb = chars([0x1F44D, 0x1F3FD]); // thumbs up + skin tone
    final smile = chars([0x1F600]);
    final family = chars([0x1F468, 0x200D, 0x1F469, 0x200D, 0x1F467]);
    expect(keepWords('$thumb $smile'), '$thumb $smile',
        reason: 'one character each: nothing to join');
    expect(keepWords('가나${thumb}다 ok'), '가${wj}나$wj$thumb${wj}다 o${wj}k');
    expect(keepWords('a${family}b'), 'a$wj$family${wj}b');
  });

  // 7: the check must not touch the label of a selected chip, and the chip is no
  // wider for the gap (selected or not) and keeps the label in the middle.
  group('style chip check slot', () {
    Future<void> pumpChip(WidgetTester tester, bool selected) =>
        tester.pumpWidget(MaterialApp(
          home: Material(
            child: Center(
              child: PremiumChip(
                  label: '동굴', selected: selected, onSelected: () {}),
            ),
          ),
        ));

    testWidgets('4 dp between the check and the label', (tester) async {
      await pumpChip(tester, true);
      final slot = tester.getRect(find.byKey(const Key('chipCheckSlot')));
      final label = tester.getRect(find.text('동굴'));
      expect(label.left - slot.right, greaterThanOrEqualTo(4));
    });

    testWidgets('the chip does not change width and the label stays centred',
        (tester) async {
      await pumpChip(tester, false);
      final off = tester.getRect(find.byType(ChoiceChip));
      await pumpChip(tester, true);
      final on = tester.getRect(find.byType(ChoiceChip));
      expect(on.width, off.width);
      // The chip is 46 dp wider (44 of inset and its 2 dp border) than its label (as before the gap).
      final label = tester.getRect(find.text('동굴'));
      expect(on.width, closeTo(label.width + 46, 1.0));
      expect(label.left - on.left, closeTo(on.right - label.right, 1.0));
    });
  });
}
