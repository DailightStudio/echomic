import 'dart:async';

import 'package:echomic/ads.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
import 'package:echomic/mr.dart';
import 'package:echomic/premium.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:google_mobile_ads/src/ad_instance_manager.dart';
import 'package:google_mobile_ads/src/ump/user_messaging_codec.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _audio = MethodChannel('com.dailightstudio.echomic/audio');
const _events = EventChannel('com.dailightstudio.echomic/events');
const _peaks = MethodChannel('com.dailightstudio.echomic/peaks');
const _import = MethodChannel('com.dailightstudio.echomic/mr_import');
const _importEvents =
    EventChannel('com.dailightstudio.echomic/mr_import_events');
const _permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
const _wakelock =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';

const _page = Key('homePage');
const _settings = Key('homeScroll');
const _deck = Key('controlDeck');
const _pill = Key('micLivePill');

/// Regression tests for `.agent_handoff/ui_fixes_109_round8.md`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  MockStreamHandlerEventSink? sink;
  var route = <String, Object?>{};
  final adCalls = <String>[];
  var mono = Duration.zero;
  // Holds back the ad SDK, and with it the banner slot, until completed.
  Completer<void>? adsGate;
  // Holds back the engine's answer to Start until completed.
  Completer<void>? startGate;
  final audioCalls = <String>[];

  final ump = MethodChannel('plugins.flutter.io/google_mobile_ads/ump',
      StandardMethodCodec(UserMessagingCodec()));
  final ads = MethodChannel('plugins.flutter.io/google_mobile_ads',
      StandardMethodCodec(AdMessageCodec()));

  setUp(() {
    Ads.resetForTesting();
    route = {};
    adCalls.clear();
    mono = Duration.zero;
    adsGate = null;
    startGate = null;
    audioCalls.clear();
    recordClock = () => mono;
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      audioCalls.add(call.method);
      switch (call.method) {
        case 'routeInfo':
          return route;
        case 'start':
          await startGate?.future;
          return true;
        case 'startRecording':
        case 'mrSupported':
        case 'mrPlay':
        case 'mrUnload':
          return true;
        case 'mrLoad':
          return {'durationMs': 90000};
        case 'mrState':
          return {'state': 0, 'positionMs': 0, 'durationMs': 0};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(
        _import, (call) async => call.method == 'list' ? <Object?>[] : null);
    messenger.setMockMethodCallHandler(
        _peaks, (call) async => {'error': 'unreadable'});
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
    messenger.setMockStreamHandler(
        _importEvents, MockStreamHandler.inline(onListen: (args, events) {}));
    // A real banner slot: consent allows ads and the plugin sizes the banner
    // (112 dp large anchored on a tall screen, 50 dp otherwise).
    messenger.setMockMethodCallHandler(ump, (call) async {
      return call.method == 'ConsentInformation#canRequestAds' ? true : null;
    });
    messenger.setMockMethodCallHandler(ads, (call) async {
      adCalls.add(call.method);
      switch (call.method) {
        case 'MobileAds#initialize':
          await adsGate?.future;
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
    final watch = Stopwatch()..start();
    recordClock = () => watch.elapsed;
    MrController.available = false;
    Premium.reset();
    Ads.removed.value = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in [_audio, _import, _peaks, _permissions, ump, ads]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    messenger.setMockMessageHandler(_wakelock, null);
    messenger.setMockStreamHandler(_events, null);
    messenger.setMockStreamHandler(_importEvents, null);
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

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }

  Future<void> emit(WidgetTester tester, Map<String, Object?> e) async {
    sink!.success(e);
    await settle(tester);
  }

  Future<void> saveTake(WidgetTester tester) async {
    await emit(tester, {'type': 'record', 'recording': true});
    await emit(tester, {
      'type': 'record',
      'recording': false,
      'reason': 'user',
      'path': '/tmp/a.wav',
      'durationMs': 83000
    });
    expect(find.byKey(const Key('savedCard')), findsOneWidget);
  }

  Finder inDeck(Finder what) =>
      find.descendant(of: find.byKey(_deck), matching: what);

  Future<void> frames(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  double adSlot(WidgetTester tester) =>
      tester.getSize(find.byType(AdBanner)).height;

  /// The home screen, idle, with the ad slot sized (not while [adsGate] is
  /// closed).
  Future<void> pumpHome(WidgetTester tester) async {
    await tester.pumpWidget(const EchomicApp());
    await tester.pump(const Duration(milliseconds: 50));
    await frames(tester);
    if (adsGate == null) {
      expect(adSlot(tester), greaterThan(0), reason: 'the ad slot is present');
    } else {
      expect(adSlot(tester), 0);
    }
  }

  Future<void> start(WidgetTester tester) async {
    await emit(tester, {'type': 'state', 'running': true});
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byKey(_pill), findsOneWidget);
  }

  Future<void> stop(WidgetTester tester) async {
    await emit(tester, {'type': 'state', 'running': false});
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byKey(_pill), findsNothing);
  }

  /// Not a tap: unpinned at large text the card's close button can be above
  /// the viewport, and scrolling to it is the user moving the page.
  Future<void> dismissSaved(WidgetTester tester) async {
    tester
        .widget<IconButton>(find.descendant(
            of: find.byKey(const Key('savedCard')),
            matching: find.widgetWithIcon(IconButton, Icons.close_rounded)))
        .onPressed!();
    await tester.pump();
    expect(find.byKey(const Key('savedCard')), findsNothing);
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

  Finder deckIcon(IconData a, IconData b) => inDeck(
      find.byWidgetPredicate((w) => w is Icon && (w.icon == a || w.icon == b)));
  Finder startStop() => deckIcon(Icons.play_arrow_rounded, Icons.stop_rounded);

  /// Where the thumb goes: the centres of Start/Stop and of record, on screen.
  ({Offset start, Offset record}) buttons(WidgetTester tester) => (
        start: tester.getCenter(startStop()),
        record: tester.getCenter(
            deckIcon(Icons.fiber_manual_record, Icons.check_rounded)),
      );

  /// The whole 84 dp Start/Stop disc is inside the page's viewport.
  void expectDiscVisible(WidgetTester tester, String when) {
    final page = tester.getRect(find.byKey(_page));
    final disc =
        Rect.fromCircle(center: tester.getCenter(startStop()), radius: 42);
    expect(position(tester, _page).pixels, 0, reason: when);
    expect(disc.top, greaterThanOrEqualTo(page.top), reason: when);
    expect(disc.bottom, lessThanOrEqualTo(page.bottom), reason: when);
    expect(startStop().hitTestable(), findsOneWidget, reason: when);
  }

  /// A window as short as a split screen's, on an iPhone (no system bar below).
  void openShort(WidgetTester tester, double height) =>
      window(tester, Size(375, height), 1.0, top: 20, bottom: 0);

  /// A second and a half of frames: the page stays at [pixels] and Start/Stop
  /// where it is.
  Future<void> expectStill(WidgetTester tester, double pixels) async {
    final rect = tester.getRect(startStop());
    for (var i = 0; i < 100; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(position(tester, _page).pixels, pixels, reason: 'frame $i');
      expect(tester.getRect(startStop()), rect, reason: 'frame $i');
    }
    expect(caught(tester), isEmpty);
  }

  // 1: the captions were picked against the page less the buttons' row and
  // the deck's 12 dp of bottom padding. The deck's 1 dp border is under them
  // too, so at the height where a caption row just fitted the deck was 1 dp
  // taller than the page, and the page shows its bottom: the top of the Stop
  // disc was cut off (by less in a window of a fractional height).
  group('the Stop disc is whole at every height the captions change at', () {
    // The disc (84) over the deck's bottom inset (12 of padding, 1 of border):
    // the shortest page that has room for it.
    const whole = 97.0;

    /// The captions under the buttons.
    String captions(WidgetTester tester) {
      final name = inDeck(find.text('끝내기'));
      if (name.evaluate().isEmpty) return 'none';
      final subs = inDeck(find.text('누르는 동안')).evaluate().isNotEmpty;
      return '${subs ? 'both' : 'names'} at ${textScale(tester, name)}x';
    }

    // (text scale, the window height whose page is [whole] dp during a
    // session: bars 24/48, a 50 dp banner).
    // The captions leave the row of the cut-take notice too ([_CutNotice]:
    // 6 dp and a line of the pill), so they change that much higher.
    for (final (scale, from) in [(1.0, 308.0), (1.3, 314.0)]) {
      final row = 6 + (18 * scale).ceilToDouble();
      for (final (width, part) in [(360.0, 0.0), (360.57, 0.43)]) {
        testWidgets(
            'every dp from ${from + part} to ${390 + row + part} at ${scale}x, '
            '$width dp wide', (tester) async {
          final seen = <String>{};
          for (var height = from + part; height <= 390 + row + part; height++) {
            final when = '${width}x$height at ${scale}x';
            window(tester, Size(width, height), scale);
            Ads.resetForTesting();
            await pumpHome(tester);
            final idle = buttons(tester);
            await start(tester);
            expect(tester.getSize(find.byKey(_page)).height,
                moreOrLessEquals(whole + height - from),
                reason: when);
            expectDiscVisible(tester, when);
            expect(buttons(tester), idle, reason: when);
            expect(caught(tester), isEmpty, reason: when);
            seen.add(captions(tester));
            await tester.pumpWidget(const SizedBox());
          }
          // The sweep went over every step.
          expect(seen, {
            'none',
            'names at 1.0x',
            'both at 1.0x',
            if (scale > 1) 'both at ${scale}x',
          });
        });
      }
    }
  });

  // 2: only a scroll that was still running was taken back to the buttons at
  // Start. One that had finished (Start is some fifteen engine calls long, and
  // the tap was taken meanwhile) left the page at its top: the session began
  // with Stop a screen away.
  group('a session starts with Stop on screen', () {
    testWidgets('a status-bar tap while Start is on its way does nothing',
        (tester) async {
      openShort(tester, 400);
      startGate = Completer<void>();
      await pumpHome(tester);
      expect(pinned(tester), isFalse);
      final idle = buttons(tester);
      await tester.tap(startStop());
      await frames(tester);
      expect(audioCalls, contains('start'));
      expect(find.byKey(_pill), findsNothing);
      tester.simulateStatusBarTap();
      await tester.pump();
      await expectStill(tester, 0);
      startGate!.complete();
      await frames(tester);
      expect(find.byKey(_pill), findsOneWidget);
      expectDiscVisible(tester, 'live');
      expect(buttons(tester), idle);
      await expectStill(tester, 0);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('after a status-bar scroll that has finished', (tester) async {
      openShort(tester, 400);
      await pumpHome(tester);
      expect(pinned(tester), isFalse);
      final idle = buttons(tester);
      tester.simulateStatusBarTap();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      final page = position(tester, _page);
      expect(page.pixels, page.maxScrollExtent);
      expect(page.pixels, greaterThan(0));
      // Started from outside the screen (Start itself is off screen here).
      await emit(tester, {'type': 'state', 'running': true});
      expect(find.byKey(_pill), findsOneWidget);
      expectDiscVisible(tester, 'live');
      expect(buttons(tester), idle);
      await expectStill(tester, 0);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('wherever the page was scrolled to', (tester) async {
      window(tester, const Size(360, 400), 1.0);
      await pumpHome(tester);
      expect(pinned(tester), isFalse);
      final idle = buttons(tester);
      position(tester, _page).jumpTo(150);
      await tester.pump();
      expect(buttons(tester), isNot(idle));
      await emit(tester, {'type': 'state', 'running': true});
      expectDiscVisible(tester, 'live');
      expect(buttons(tester), idle);
      await expectStill(tester, 0);
    });
  });

  // 3: the scroll stopped where it was whenever the page changed under it,
  // also when the page was still unpinned and idle: half way up, at neither
  // the buttons nor the top.
  group('a status-bar scroll goes on to the top of a page that changes', () {
    /// Frames until the scroll is over: the page only goes up, never past its
    /// top, and ends there.
    Future<void> expectArrives(WidgetTester tester,
        {required double from}) async {
      final page = position(tester, _page);
      var last = from;
      for (var i = 0; i < 150; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(page.pixels, greaterThanOrEqualTo(last), reason: 'frame $i');
        expect(page.pixels, lessThanOrEqualTo(page.maxScrollExtent),
            reason: 'frame $i');
        last = page.pixels;
      }
      expect(pinned(tester), isFalse);
      expect(page.pixels, page.maxScrollExtent);
      expect(tester.getRect(find.byKey(const Key('homeScroll'))).top,
          tester.getRect(find.byKey(_page)).top);
      await expectStill(tester, page.maxScrollExtent);
    }

    testWidgets('the banner is sized', (tester) async {
      openShort(tester, 345);
      adsGate = Completer<void>();
      await pumpHome(tester);
      expect(pinned(tester), isFalse);
      final page = position(tester, _page);
      final top = page.maxScrollExtent;
      tester.simulateStatusBarTap();
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final at = page.pixels;
      expect(at, greaterThan(0));
      expect(at, lessThan(top));
      adsGate!.complete();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(adSlot(tester), greaterThan(0));
      expect(page.maxScrollExtent, greaterThan(top));
      await expectArrives(tester, from: at);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('a saved take is dismissed', (tester) async {
      openShort(tester, 400);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester);
      await stop(tester);
      expect(pinned(tester), isFalse);
      final page = position(tester, _page);
      final top = page.maxScrollExtent;
      tester.simulateStatusBarTap();
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final at = page.pixels;
      expect(at, greaterThan(0));
      await dismissSaved(tester);
      expect(pinned(tester), isFalse);
      expect(page.maxScrollExtent, lessThan(top));
      expect(at, lessThan(page.maxScrollExtent));
      await expectArrives(tester, from: at);

      // Dismissed late: the page that is left is shorter than where the
      // scroll has got to. It is at its top.
      await start(tester);
      await saveTake(tester);
      await stop(tester);
      expect(page.pixels, 0);
      tester.simulateStatusBarTap();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      final late = page.pixels;
      await dismissSaved(tester);
      expect(pinned(tester), isFalse);
      expect(late, greaterThan(page.maxScrollExtent));
      await tester.pump(const Duration(milliseconds: 16));
      await expectStill(tester, page.maxScrollExtent);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });

  // 4: past 1.3x, chrome that a saved take's card unpinned was redrawn at the
  // cap: the text of the card and of the sliders shrank as the card came. It
  // is drawn as it was pinned, the system text size included.
  // Round 10: and it is not unpinned. The card takes its height from the
  // settings; only where the plan there was has no room for it does a smaller
  // one draw the chrome, pinned too, the buttons where they were.
  group('a saved take leaves the chrome pinned, as it was drawn if it fits',
      () {
    /// The deck's sliders and buttons, on screen.
    String deck(WidgetTester tester) => [
          'deck ${tester.getRect(find.byKey(_deck))}',
          'mix ${tester.getRect(find.byKey(const Key('pinnedMix')))}',
          for (final slider in inDeck(find.byType(Slider)).evaluate())
            'slider ${tester.getRect(find.byWidget(slider.widget))}',
          'Start/Stop ${tester.getRect(startStop())}',
        ].join('\n');

    const sizes = [
      (Size(360, 800), 24.0, 48.0),
      (Size(375, 667), 20.0, 0.0),
    ];
    for (final (size, top, bottom) in sizes) {
      for (final scale in [1.4, 2.0]) {
        testWidgets('${size.width.round()}x${size.height.round()} at ${scale}x',
            (tester) async {
          window(tester, size, scale, top: top, bottom: bottom);
          await pumpHome(tester);
          await start(tester);
          expect(pinned(tester), isTrue);
          for (final key in ['liveStage', 'pinnedMix']) {
            expect(textScale(tester, find.byKey(Key(key))), scale, reason: key);
          }
          final before = deck(tester);
          final stage = tester.getRect(find.byKey(const Key('liveStage')));
          final stop = tester.getRect(startStop());
          final room = tester.getSize(find.byKey(_settings)).height;

          await saveTake(tester);
          expect(pinned(tester), isTrue);
          final now = textScale(tester, find.byKey(const Key('pinnedMix')));
          for (final key in ['liveStage', 'savedCard', 'pinnedMix']) {
            expect(textScale(tester, find.byKey(Key(key))), now, reason: key);
          }
          final page = tester.getRect(find.byKey(_page));
          final card = tester.getRect(find.byKey(const Key('savedCard')));
          if (now == scale) {
            // Room for the card (at 1.4x): only the settings gave way.
            expect(card.height, lessThanOrEqualTo(room));
            expect(deck(tester), before);
            expect(tester.getRect(find.byKey(const Key('liveStage'))), stage);
          } else {
            expect(now, lessThan(scale));
          }
          expect(now == scale, scale == 1.4);
          expect(tester.getRect(startStop()), stop);
          expectDiscVisible(tester, 'with the card');
          // The live card is on screen, the saved take whole, and it can be
          // closed.
          expect(
              tester.getRect(find.byKey(const Key('liveStage'))).top, page.top);
          expect(card.top, greaterThanOrEqualTo(page.top));
          expect(card.bottom, lessThanOrEqualTo(page.bottom));
          await tester.tap(find.byTooltip('닫기'));
          await tester.pump();
          expect(find.byKey(const Key('savedCard')), findsNothing);
          expect(pinned(tester), isTrue);
          expect(deck(tester), before);
          expect(caught(tester), isEmpty);
        });
      }
    }
  });
}
