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

/// Regression tests for `.agent_handoff/ui_fixes_109_round7.md`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  MockStreamHandlerEventSink? sink;
  var route = <String, Object?>{};
  final adCalls = <String>[];
  var mono = Duration.zero;
  // Holds back the ad SDK, and with it the banner slot, until completed.
  Completer<void>? adsGate;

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
    recordClock = () => mono;
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      switch (call.method) {
        case 'routeInfo':
          return route;
        case 'start':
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

  Future<void> saveTake(WidgetTester tester, {String reason = 'user'}) async {
    await emit(tester, {'type': 'record', 'recording': true});
    await emit(tester, {
      'type': 'record',
      'recording': false,
      'reason': reason,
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

  /// A cold start: nothing is left of the screen that was there.
  Future<void> relaunch(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    Ads.resetForTesting();
    adsGate = null;
    await pumpHome(tester);
  }

  Future<void> resize(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    await tester.pump();
    // The banner is picked again 300 ms after the window stops changing.
    await frames(tester);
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

  const scales = [1.0, 1.3, 2.0, 3.1];

  // The chrome a [PinnedPlan] draws (the deck has one text scale of its own).
  const parts = ['liveStage', 'savedCard', 'pinnedMix'];

  /// How the screen is drawn: pinned or not, where the page is, and the text
  /// scale and the place of each part of the chrome.
  String chrome(WidgetTester tester) {
    final page = position(tester, _page);
    return [
      'pinned ${pinned(tester)}, page ${page.pixels} of ${page.maxScrollExtent}',
      'ad slot ${adSlot(tester)}',
      for (final key in parts)
        if (find.byKey(Key(key)).evaluate().isNotEmpty)
          '$key at ${textScale(tester, find.byKey(Key(key))).toStringAsFixed(2)}x '
              '${tester.getRect(find.byKey(Key(key)))}',
      'deck ${tester.getRect(find.byKey(_deck))}',
      'Start/Stop ${tester.getCenter(startStop())}',
    ].join('\n');
  }

  /// Chrome that scrolls with the page is never drawn above the cap.
  void expectCapped(WidgetTester tester, String when) {
    if (pinned(tester)) return;
    for (final key in parts) {
      final part = find.byKey(Key(key));
      if (part.evaluate().isEmpty) continue;
      expect(textScale(tester, part), lessThanOrEqualTo(kPinnedTextScaleMax),
          reason: '$key $when');
    }
  }

  /// What a saved take's card leaves alone where there is room for it: the
  /// text scale of what is above the buttons, and where the sliders and the
  /// buttons are on screen.
  String drawn(WidgetTester tester) => [
        for (final key in ['liveStage', 'pinnedMix'])
          '$key at ${textScale(tester, find.byKey(Key(key))).toStringAsFixed(2)}x '
              '${tester.getSize(find.byKey(Key(key)))}',
        'mix ${tester.getRect(find.byKey(const Key('pinnedMix')))}',
        'deck ${tester.getRect(find.byKey(_deck))}',
        'Start/Stop ${tester.getCenter(startStop())}',
      ].join('\n');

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

  // A: the deck kept two lines of captions at up to 1.3x under the buttons in
  // every state, and was then taller than a short window's page: the page
  // shows its bottom, so the top of the Stop disc was cut off.
  group('in a window too short for the deck, the captions give way', () {
    // (window, bars, text scale) -> the captions left under the buttons. The
    // captions leave the row of the cut-take notice too ([_CutNotice]: 6 dp
    // and a line of the pill, 24 dp at 1.0x, 30 dp from 1.3x up), in every
    // state: the windows are that much taller than the page they need.
    const cases = [
      // Everything at the text's own size.
      (Size(360, 384), 24.0, 48.0, 1.0, (scale: 1.0, subs: true)),
      // Two lines of captions, at 1.0x.
      (Size(360, 360), 24.0, 24.0, 2.0, (scale: 1.0, subs: true)),
      // The buttons' names only.
      (Size(411, 330), 24.0, 0.0, 1.3, (scale: 1.0, subs: false)),
      // Nothing but the buttons.
      (Size(411, 270), 24.0, 0.0, 1.3, null),
    ];
    for (final (size, top, bottom, scale, captions) in cases) {
      testWidgets(
          '${size.width.round()}x${size.height.round()} at ${scale}x: '
          '${captions == null ? 'no captions' : captions.subs ? 'both captions' : 'names only'}',
          (tester) async {
        final semantics = tester.ensureSemantics();
        window(tester, size, scale, top: top, bottom: bottom);
        await pumpHome(tester);

        void expectCaptions(String name, String sub, String when) {
          final shown = captions != null;
          expect(inDeck(find.text(name)), shown ? findsOneWidget : findsNothing,
              reason: when);
          expect(inDeck(find.text(sub)),
              shown && captions.subs ? findsOneWidget : findsNothing,
              reason: when);
          if (shown) {
            expect(textScale(tester, inDeck(find.text(name))), captions.scale,
                reason: when);
          }
          // The button says what it is without its caption.
          expect(find.bySemanticsLabel(name), findsOneWidget, reason: when);
        }

        expectCaptions('시작', '시작 후 가능', 'idle');
        final idle = buttons(tester);
        await start(tester);
        expectCaptions('끝내기', '누르는 동안', 'live');
        expectDiscVisible(tester, 'live');
        expect(buttons(tester), idle);
        await emit(tester, {'type': 'record', 'recording': true});
        expectDiscVisible(tester, 'recording');
        expect(buttons(tester), idle);
        await emit(tester, {
          'type': 'record',
          'recording': false,
          'reason': 'user',
          'path': '/tmp/a.wav',
          'durationMs': 83000
        });
        expectDiscVisible(tester, 'live with a saved take');
        expect(buttons(tester), idle);
        expect(caught(tester), isEmpty);
        semantics.dispose();
      });
    }
  });

  // C: the plan that last pinned the chrome was remembered for (window, text
  // scale, session), and reused when nothing pinned. The page's height is not
  // in that key (the ad slot is), so chrome that scrolls could be drawn by a
  // plan that had pinned it in a page that no longer exists: the system text
  // scale included. Nothing is remembered now: the same screen is drawn the
  // same way however it was reached.
  group('the chrome does not depend on how the screen got there', () {
    testWidgets('the ad slot is sized after Start', (tester) async {
      for (final scale in scales) {
        window(tester, const Size(360, 720), scale);
        Ads.resetForTesting();
        adsGate = Completer<void>();
        await pumpHome(tester);
        await start(tester);
        if (scale == 2.0) {
          // Without the slot the plan at the system scale pins the chrome.
          expect(pinned(tester), isTrue);
          expect(textScale(tester, find.byKey(const Key('pinnedMix'))), 2.0);
        }
        adsGate!.complete();
        await frames(tester);
        expect(adSlot(tester), greaterThan(0));
        if (scale == 2.0) expect(pinned(tester), isFalse);
        expectCapped(tester, 'at ${scale}x');
        final late = chrome(tester);
        await relaunch(tester);
        await start(tester);
        expect(late, chrome(tester), reason: 'at ${scale}x');
        expect(caught(tester), isEmpty);
        await tester.pumpWidget(const SizedBox());
      }
    });

    for (final (from, to) in [(640.0, 720.0), (720.0, 640.0), (800.0, 667.0)]) {
      testWidgets(
          'the window goes from ${from.round()} to ${to.round()} dp '
          'during a session', (tester) async {
        for (final scale in scales) {
          window(tester, Size(360, from), scale);
          Ads.resetForTesting();
          await pumpHome(tester);
          await start(tester);
          await resize(tester, Size(360, to));
          expectCapped(tester, 'at ${scale}x');
          final resized = chrome(tester);
          await relaunch(tester);
          await start(tester);
          expect(resized, chrome(tester), reason: 'at ${scale}x');
          expect(caught(tester), isEmpty);
          await tester.pumpWidget(const SizedBox());
        }
      });
    }

    // (window, bars, the text scales past the cap at which chrome that was
    // pinned at the system scale is drawn at it with the card too). Round 10:
    // the card does not unpin the chrome in any of these, and where the plan
    // there was has no room for it a smaller one draws both.
    const sizes = [
      (Size(360, 640), 24.0, 48.0, <double>[]),
      (Size(360, 720), 24.0, 48.0, <double>[]),
      (Size(360, 800), 24.0, 48.0, [1.4]),
      (Size(375, 667), 20.0, 0.0, [1.4]),
      (Size(411, 914), 24.0, 48.0, [1.4, 2.0]),
    ];
    for (final (size, top, bottom, kept) in sizes) {
      testWidgets(
          '${size.width.round()}x${size.height.round()}: a take saved '
          'during this session or before it', (tester) async {
        final past = <double>[];
        for (final scale in [1.0, 1.2, 1.3, 1.4, 2.0, 3.1]) {
          window(tester, size, scale, top: top, bottom: bottom);
          Ads.resetForTesting();
          await pumpHome(tester);
          await start(tester);
          final bare = pinned(tester) ? drawn(tester) : null;
          final from = textScale(tester, find.byKey(const Key('pinnedMix')));
          final room = tester.getSize(find.byKey(_settings)).height;
          await saveTake(tester);
          expectCapped(tester, 'at ${scale}x');
          final mix = textScale(tester, find.byKey(const Key('pinnedMix')));
          expect(textScale(tester, find.byKey(const Key('savedCard'))), mix,
              reason: 'at ${scale}x');
          if (bare != null) {
            expect(pinned(tester), isTrue, reason: 'at ${scale}x');
            if (mix == from) {
              // Round 8: drawn as it was, at the system scale too, and
              // nothing moves. The settings made the room.
              expect(drawn(tester), bare, reason: 'at ${scale}x');
              expect(tester.getSize(find.byKey(const Key('savedCard'))).height,
                  lessThanOrEqualTo(room),
                  reason: 'at ${scale}x');
              if (mix > kPinnedTextScaleMax) {
                expect(mix, scale);
                past.add(scale);
              }
            } else {
              expect(mix, lessThan(from), reason: 'at ${scale}x');
            }
          }
          final during = chrome(tester);
          await relaunch(tester);
          await start(tester);
          await saveTake(tester);
          await stop(tester);
          await start(tester);
          expect(find.byKey(const Key('savedCard')), findsOneWidget);
          expect(during, chrome(tester), reason: 'at ${scale}x');
          // And without the card it is the session that never had one.
          await dismissSaved(tester);
          expectCapped(tester, 'at ${scale}x');
          final dismissed = chrome(tester);
          await relaunch(tester);
          await start(tester);
          expect(dismissed, chrome(tester), reason: 'at ${scale}x');
          expect(caught(tester), isEmpty);
          await tester.pumpWidget(const SizedBox());
        }
        expect(past, kept);
      });
    }
  });

  // D, E, F: the status-bar tap (iOS) on the unpinned page.
  group('a status-bar tap', () {
    // 375x435: idle is pinned, with a saved take too (round 11: no card is
    // taller than the settings' 149 dp. The one of a take the free limit cut
    // was, with its link on a row of its own).
    // 375x400: idle is not pinned.
    void openShort(WidgetTester tester, double height) =>
        window(tester, Size(375, height), 1.0, top: 20, bottom: 0);

    /// A second and a half of frames: the page stays at [pixels] and
    /// Start/Stop where it is.
    Future<void> expectStill(WidgetTester tester, double pixels) async {
      final rect = tester.getRect(startStop());
      for (var i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(position(tester, _page).pixels, pixels, reason: 'frame $i');
        expect(tester.getRect(startStop()), rect, reason: 'frame $i');
      }
      expect(startStop().hitTestable(), findsOneWidget);
      expect(caught(tester), isEmpty);
    }

    // D: the scroll to the top went on to the top of the page it started on
    // after that page was gone, past the end of the one that replaced it.
    // (The page that replaces it was the one without the card that unpinned
    // the chrome. Round 11: no card does. The window grows instead.)
    testWidgets('its scroll ends when the chrome is pinned again',
        (tester) async {
      openShort(tester, 400);
      await pumpHome(tester);
      expect(pinned(tester), isFalse);
      tester.simulateStatusBarTap();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(position(tester, _page).pixels, greaterThan(0));
      tester.view.physicalSize = const Size(375, 435);
      await tester.pump();
      expect(pinned(tester), isTrue);
      expect(position(tester, _page).pixels, 0);
      await expectStill(tester, 0);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('its scroll ends at the buttons when a session starts',
        (tester) async {
      openShort(tester, 400);
      await pumpHome(tester);
      expect(pinned(tester), isFalse);
      final idle = buttons(tester);
      tester.simulateStatusBarTap();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(position(tester, _page).pixels, greaterThan(0));
      await emit(tester, {'type': 'state', 'running': true});
      expect(position(tester, _page).pixels, 0);
      expect(buttons(tester), idle);
      await expectStill(tester, 0);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    // The round 7 sequence: 375x667 with a saved take, a tap, and the session
    // over 60 ms later. Start was up to 510 dp away for 1.3 s. (Round 10: that
    // window stays pinned with the card. 375x560 is too short for the live
    // chrome and pins the idle one.)
    testWidgets('a session that ends just after it leaves Start in place',
        (tester) async {
      window(tester, const Size(375, 560), 1.0, top: 20, bottom: 0);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester);
      expect(pinned(tester), isFalse);
      final live = buttons(tester);
      tester.simulateStatusBarTap();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      await emit(tester, {'type': 'state', 'running': false});
      expect(pinned(tester), isTrue);
      expect(buttons(tester), live);
      await expectStill(tester, 0);
      expect(buttons(tester), live);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    // F: the tap asked the route whether it was in front with ModalRoute.of,
    // which made the whole screen depend on the route from then on.
    testWidgets('does not make the screen rebuild with its route',
        (tester) async {
      openShort(tester, 400);
      await pumpHome(tester);
      final page = position(tester, _page);
      tester.simulateStatusBarTap();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(page.pixels, page.maxScrollExtent);
      page.jumpTo(0);
      await tester.pump();

      final home = tester.element(find.byType(HomeScreen));
      var rebuilds = 0;
      debugOnRebuildDirtyWidget = (element, builtOnce) {
        if (element == home) rebuilds++;
      };
      try {
        showDialog<void>(
            context: home,
            builder: (_) => const AlertDialog(title: Text('dialog')));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('dialog'), findsOneWidget);
        // Under the dialog the tap is not for this screen.
        tester.simulateStatusBarTap();
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        expect(page.pixels, 0);
        Navigator.of(home).pop();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('dialog'), findsNothing);
      } finally {
        debugOnRebuildDirtyWidget = null;
      }
      expect(rebuilds, 0);
      // In front again, it is.
      tester.simulateStatusBarTap();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(page.pixels, page.maxScrollExtent);
      expect(page.pixels, greaterThan(0));
      expect(caught(tester), isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });
}
