import 'dart:io';

import 'package:echomic/ads.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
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

const _page = Key('homePage');
const _settings = Key('homeScroll');
const _deck = Key('controlDeck');

/// Regression tests for `.agent_handoff/ui_fixes_109_round4.md`: the pinned
/// chrome is laid out from the height it really takes, so no screen size, text
/// scale or state can overflow it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  MockStreamHandlerEventSink? sink;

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
    // A real banner slot: consent allows ads and the plugin sizes the banner
    // (112 dp large anchored on a tall screen, 50 dp otherwise).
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
          return 112;
        case 'AdSize#getAnchoredAdaptiveBannerAdSize':
          return 50;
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

  /// A window: logical [size], text scale, and system bars (status, nav).
  void window(WidgetTester tester, Size size, double textScale,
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

  /// The home screen with the ad slot sized, in one of the four states.
  Future<void> pumpHome(WidgetTester tester,
      {bool live = false, bool saved = false}) async {
    await tester.pumpWidget(const EchomicApp());
    await tester.pump(const Duration(milliseconds: 50));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(tester.getSize(find.byType(AdBanner)).height, greaterThan(0),
        reason: 'the ad slot is present');
    if (live || saved) {
      await emit(tester, {'type': 'state', 'running': true});
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.byKey(const Key('pinnedMix')), findsOneWidget);
    }
    if (saved) {
      await emit(tester, {'type': 'record', 'recording': true});
      await emit(tester, {
        'type': 'record',
        'recording': false,
        'reason': 'user',
        'path': '/tmp/a.wav',
        'durationMs': 83000
      });
    }
    if (!live && saved) {
      await emit(tester, {'type': 'state', 'running': false});
      await tester.pump(const Duration(milliseconds: 800));
    }
    expect(find.byKey(const Key('savedCard')),
        saved ? findsOneWidget : findsNothing);
    expect(find.byKey(const Key('liveStage')),
        live ? findsOneWidget : findsNothing);
  }

  List<Object> caught(WidgetTester tester) {
    final all = <Object>[];
    Object? e;
    while ((e = tester.takeException()) != null) {
      all.add(e!);
    }
    return all;
  }

  ScrollPosition position(WidgetTester tester, Key scrollView) => tester
      .state<ScrollableState>(find
          .descendant(
              of: find.byKey(scrollView), matching: find.byType(Scrollable))
          .first)
      .position;

  /// The chrome is pinned around the settings (the page itself cannot scroll).
  bool pinned(WidgetTester tester) =>
      position(tester, _page).maxScrollExtent == 0;

  double textScale(WidgetTester tester, Finder of) =>
      MediaQuery.textScalerOf(tester.element(of)).scale(100) / 100;

  /// The rule of the round: nothing overflows, and either the chrome is pinned
  /// around a settings area of at least [kMinScrollArea], or everything scrolls
  /// in one scroll view with every control reachable. (Round 10: a saved
  /// take's card takes its height from that area while it is shown, and is
  /// whole when the chrome is pinned.)
  Future<void> expectFits(WidgetTester tester, {required bool live}) async {
    expect(caught(tester), isEmpty);
    final body = tester.getRect(find.byKey(_page));
    final start = find.descendant(
        of: find.byKey(_deck),
        matching:
            find.byIcon(live ? Icons.stop_rounded : Icons.play_arrow_rounded));
    final record = find.descendant(
        of: find.byKey(_deck),
        matching: find.byIcon(Icons.fiber_manual_record));
    if (pinned(tester)) {
      final card = find.byKey(const Key('savedCard'));
      final saved = card.evaluate().isNotEmpty;
      expect(
          tester.getSize(find.byKey(_settings)).height +
              (saved ? tester.getSize(card).height : 0),
          greaterThanOrEqualTo(kMinScrollArea));
      if (saved) {
        expect(tester.getRect(card).top, greaterThanOrEqualTo(body.top));
        expect(find.byTooltip('닫기').hitTestable(), findsOneWidget);
      }
      expect(tester.getRect(find.byKey(_deck)).bottom, body.bottom);
      expect(start.hitTestable(), findsOneWidget);
      expect(record.hitTestable(), findsOneWidget);
      if (live) {
        expect(tester.getRect(find.byKey(const Key('liveStage'))).top,
            greaterThanOrEqualTo(body.top));
      }
    } else {
      // One scroll view: the settings no longer scroll on their own.
      expect(position(tester, _settings).maxScrollExtent, 0);
      // It opens at the bottom: the deck's last row is on screen.
      expect(tester.getRect(find.byKey(_deck)).bottom, body.bottom);
      for (final control in [start, record]) {
        await tester.ensureVisible(control);
        await tester.pump();
        expect(control.hitTestable(), findsOneWidget);
      }
      // ... and scrolls up to the very top of the page.
      final page = position(tester, _page);
      page.jumpTo(page.maxScrollExtent);
      await tester.pump();
      final first =
          live ? find.byKey(const Key('liveStage')) : find.byKey(_settings);
      expect(tester.getRect(first).top, greaterThanOrEqualTo(body.top));
      expect(tester.getRect(first).top, lessThan(body.bottom));
    }
    expect(caught(tester), isEmpty);
  }

  const windows = {
    '360x640': (Size(360, 640), 24.0, 48.0),
    'S23 360x780': (Size(360, 780), 24.0, 48.0),
    'iPhone SE 375x667': (Size(375, 667), 20.0, 0.0),
    'iPhone mini 375x812': (Size(375, 812), 50.0, 34.0),
    '411x914': (Size(411, 914), 24.0, 48.0),
    'iPhone Pro Max 430x932': (Size(430, 932), 59.0, 34.0),
    'split screen 360x420': (Size(360, 420), 24.0, 48.0),
    'narrow 300x500': (Size(300, 500), 24.0, 48.0),
  };
  const states = {
    'idle': (false, false),
    'live': (true, false),
    'live + saved': (true, true),
    'idle + saved': (false, true),
  };

  group('home fits', () {
    for (final w in windows.entries) {
      for (final scale in [1.0, 1.3, 2.0, 3.1]) {
        for (final s in states.entries) {
          testWidgets('${w.key} at ${scale}x, ${s.key}', (tester) async {
            window(tester, w.value.$1, scale,
                top: w.value.$2, bottom: w.value.$3);
            await pumpHome(tester, live: s.value.$1, saved: s.value.$2);
            await expectFits(tester, live: s.value.$1);
          });
        }
      }
    }
  });

  group('pinned where it fits', () {
    // The fallback must not take over where the chrome has room.
    for (final name in [
      'S23 360x780',
      'iPhone mini 375x812',
      '411x914',
      'iPhone Pro Max 430x932'
    ]) {
      for (final scale in [1.0, 1.3]) {
        for (final live in [false, true]) {
          testWidgets('$name at ${scale}x ${live ? 'live' : 'idle'}',
              (tester) async {
            final w = windows[name]!;
            window(tester, w.$1, scale, top: w.$2, bottom: w.$3);
            await pumpHome(tester, live: live);
            expect(pinned(tester), isTrue);
            // The system scale was enough: nothing is capped.
            for (final text in find
                .descendant(of: find.byKey(_deck), matching: find.byType(Text))
                .evaluate()) {
              expect(MediaQuery.textScalerOf(text).scale(100) / 100, scale,
                  reason: '${(text.widget as Text).data}');
            }
            await expectFits(tester, live: live);
          });
        }
      }
    }

    // 1: iOS accessibility sizes go past 2.0, where the height table ended.
    // Round 10: pinned chrome is not given up for a card. The chrome at 3.1x
    // has no room for it here (the card is 318 dp at that size), so the next
    // plan that has draws it: pinned at the cap, the live card on screen.
    testWidgets('scale 3.1 with a saved take: capped at 1.3 and pinned',
        (tester) async {
      window(tester, const Size(430, 932), 3.1, top: 59, bottom: 34);
      await pumpHome(tester, live: true);
      expect(pinned(tester), isTrue);
      expect(textScale(tester, find.byKey(const Key('pinnedMix'))), 3.1);
      await tester.pumpWidget(const SizedBox());
      await pumpHome(tester, live: true, saved: true);
      expect(caught(tester), isEmpty);
      expect(pinned(tester), isTrue);
      for (final chrome in ['liveStage', 'savedCard', 'pinnedMix']) {
        expect(textScale(tester, find.byKey(Key(chrome))), kPinnedTextScaleMax,
            reason: chrome);
      }
      final page = tester.getRect(find.byKey(_page));
      final card = tester.getRect(find.byKey(const Key('savedCard')));
      expect(card.top, greaterThanOrEqualTo(page.top));
      expect(card.bottom, lessThanOrEqualTo(page.bottom));
      expect(tester.getRect(find.byKey(const Key('liveStage'))).top,
          greaterThanOrEqualTo(page.top));
      expect(find.byTooltip('닫기').hitTestable(), findsOneWidget);
      // The scrolling settings keep the size the user asked for.
      expect(
          textScale(
              tester,
              find
                  .descendant(
                      of: find.byKey(_settings), matching: find.byType(Text))
                  .first),
          3.1);
    });

    testWidgets('the cap goes down to 1.0 before the chrome is unpinned',
        (tester) async {
      // The cards and the sliders: the buttons are drawn one way (round 6).
      window(tester, const Size(375, 812), 2.0, top: 50, bottom: 34);
      await pumpHome(tester, live: true);
      expect(pinned(tester), isTrue);
      expect(textScale(tester, find.byKey(const Key('pinnedMix'))), 2.0);
      await tester.pumpWidget(const SizedBox());
      // A window where only the plan at 1.0 leaves the settings their room
      // (round 9: a saved take's card that fits no longer brings the cap down).
      window(tester, const Size(375, 654), 2.0, top: 50, bottom: 34);
      await pumpHome(tester, live: true);
      expect(pinned(tester), isTrue);
      for (final chrome in ['liveStage', 'pinnedMix']) {
        expect(textScale(tester, find.byKey(Key(chrome))), 1.0, reason: chrome);
      }
      await expectFits(tester, live: true);
    });
  });

  group('chrome that cannot be pinned scrolls', () {
    // 3: no plan fits a split-screen window; it used to overflow by 25 px.
    testWidgets('split screen 360x420, live', (tester) async {
      window(tester, const Size(360, 420), 1.0);
      await pumpHome(tester, live: true);
      expect(caught(tester), isEmpty);
      expect(pinned(tester), isFalse);
      // Stop is on screen without scrolling.
      expect(
          find
              .descendant(
                  of: find.byKey(_deck),
                  matching: find.byIcon(Icons.stop_rounded))
              .hitTestable(),
          findsOneWidget);
      // A drag anywhere scrolls the page (the settings do not take it).
      final before = tester.getRect(find.byKey(_deck)).top;
      await tester.dragFrom(
          tester.getCenter(find.byKey(_page)), const Offset(0, 200));
      await tester.pump();
      expect(tester.getRect(find.byKey(_deck)).top, greaterThan(before + 150));
      expect(position(tester, _settings).pixels, 0);
      expect(caught(tester), isEmpty);
    });

    // 4: live card + saved take + deck left the settings ~103 dp.
    // Round 10: which is no reason to unpin them (the live card went off
    // screen): the card takes its height from the settings while it is shown.
    for (final name in ['S23 360x780', 'iPhone SE 375x667']) {
      testWidgets('$name, live with a saved take', (tester) async {
        final w = windows[name]!;
        window(tester, w.$1, 1.0, top: w.$2, bottom: w.$3);
        await pumpHome(tester, live: true);
        expect(pinned(tester), isTrue);
        final stage = tester.getRect(find.byKey(const Key('liveStage')));
        final deck = tester.getRect(find.byKey(_deck));
        await emit(tester, {'type': 'record', 'recording': true});
        await emit(tester, {
          'type': 'record',
          'recording': false,
          'reason': 'user',
          'path': '/tmp/a.wav',
          'durationMs': 83000
        });
        expect(pinned(tester), isTrue);
        expect(tester.getSize(find.byKey(_settings)).height,
            inExclusiveRange(0, kMinScrollArea));
        // The live card and the deck are where they were, the take that was
        // just saved between the settings and the deck.
        expect(tester.getRect(find.byKey(const Key('liveStage'))), stage);
        expect(tester.getRect(find.byKey(_deck)), deck);
        expect(tester.getRect(find.byKey(const Key('savedCard'))).bottom,
            deck.top);
        await expectFits(tester, live: true);
        // Dismissing the card gives the settings their room back, at once.
        await tester.tap(find.byTooltip('닫기'));
        await tester.pump();
        expect(find.byKey(const Key('savedCard')), findsNothing);
        expect(pinned(tester), isTrue);
        expect(position(tester, _page).pixels, 0);
        expect(tester.getRect(find.byKey(const Key('liveStage'))), stage);
        expect(tester.getRect(find.byKey(_deck)), deck);
        await expectFits(tester, live: true);
      });
    }

    testWidgets('going unpinned and back keeps the settings and the deck alive',
        (tester) async {
      window(tester, const Size(360, 780), 1.0);
      await pumpHome(tester, live: true);
      await tester.ensureVisible(find.text('고급 설정'));
      await tester.pump();
      await tester.tap(find.text('고급 설정'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('기본값으로 되돌리기'), findsOneWidget);
      final deck = tester.element(find.descendant(
          of: find.byKey(_deck), matching: find.byIcon(Icons.stop_rounded)));
      // Split screen: nothing fits. Then large text on the full screen: a capped plan.
      for (final (size, scale) in [
        (const Size(360, 420), 1.0),
        (const Size(360, 780), 2.0),
        (const Size(360, 780), 1.0),
      ]) {
        tester.view.physicalSize = size;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(caught(tester), isEmpty, reason: '$size at $scale');
        expect(find.text('기본값으로 되돌리기'), findsOneWidget,
            reason: 'the open section is still open at $size, $scale');
        expect(deck.mounted, isTrue, reason: 'the deck was not rebuilt');
      }
      expect(pinned(tester), isTrue);
    });
  });

  // 2: the banner slot is sized for the window; a resize must not leave the
  // old slot in a window that cannot hold it.
  testWidgets('a window resized mid-session never overflows', (tester) async {
    window(tester, const Size(360, 780), 1.0);
    await pumpHome(tester, live: true);
    expect(tester.getSize(find.byType(AdBanner)).height, 112);
    tester.view.physicalSize = const Size(360, 420);
    await tester.pump();
    // The large slot is still there: the chrome scrolls instead of overflowing.
    expect(tester.getSize(find.byType(AdBanner)).height, 112);
    expect(caught(tester), isEmpty);
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tester.getSize(find.byType(AdBanner)).height, 50);
    await expectFits(tester, live: true);
  });

  test('plans are tried from the system scale down, without repeats', () {
    List<(double?, bool)> ladder(double scale) =>
        [for (final p in PinnedPlan.ladder(scale)) (p.maxScale, p.stacked)];
    expect(ladder(1.0), [(null, false)]);
    // A system scale below 1 is never raised.
    expect(ladder(0.85), [(null, false)]);
    expect(ladder(1.05), [(null, false), (1.0, false)]);
    expect(ladder(1.2),
        [(null, true), (kPinnedTextScaleMax, false), (1.0, false)]);
    for (final scale in [2.0, 3.1]) {
      expect(ladder(scale), [
        (null, true),
        (kPinnedTextScaleMax, true),
        (kPinnedTextScaleMax, false),
        (1.0, false),
      ]);
    }
  });

  // Decision: Android is portrait only, like iOS (Info.plist).
  test('the Android activity is locked to portrait', () {
    final manifest =
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    final main = RegExp(r'<activity\s[^>]*android:name="\.MainActivity"[^>]*>')
        .firstMatch(manifest)!
        .group(0)!;
    expect(main, contains('android:screenOrientation="portrait"'));
    expect(main, contains('android:configChanges="orientation|'));
  });
}
