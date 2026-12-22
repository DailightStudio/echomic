import 'dart:async';
import 'dart:math';

import 'package:echomic/ads.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
import 'package:echomic/mr.dart';
import 'package:echomic/premium.dart';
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

/// Regression tests for `.agent_handoff/ui_fixes_109_round10.md`.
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

  Future<void> relaunch(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    Ads.resetForTesting();
    await pumpHome(tester);
  }

  Future<void> resize(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    await tester.pump();
    // The banner is picked again 300 ms after the window stops changing.
    await frames(tester);
  }

  const card = Key('savedCard');
  const mix = Key('pinnedMix');
  const stage = Key('liveStage');

  /// (width, status bar, navigation bar).
  const phones = [
    (320.0, 24.0, 48.0),
    (360.0, 24.0, 48.0),
    (375.0, 20.0, 0.0),
    (390.0, 47.0, 34.0),
    (411.0, 24.0, 48.0),
    (430.0, 59.0, 34.0),
  ];

  // The stop reasons of the two cards: the plain one, and the one of a take
  // the free limit cut (its line is the way to Premium, 48 dp of it: 22 dp
  // taller. Round 11: the link is not on a row of its own any more).
  const kinds = ['user', kMrFreeCapReason];

  /// The line under the card's title is whole on the page.
  bool lineOnPage(WidgetTester tester, String kind) {
    final page = tester.getRect(find.byKey(_page));
    final line = tester.getRect(find.descendant(
        of: find.byKey(const Key('savedCard')),
        matching:
            find.text(kind == 'user' ? '이 기기에만 저장됐어요' : kMrFreeCapMessage)));
    return line.top >= page.top && line.bottom <= page.bottom;
  }

  Rect onScreen(Element element) {
    final box = element.renderObject! as RenderBox;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  /// What a saved take's card that fits leaves alone during a session: the
  /// text scale of what is above the buttons, and where the live card, the
  /// sliders and the buttons are on screen.
  String drawn(WidgetTester tester) => [
        for (final key in [stage, mix])
          '$key at ${textScale(tester, find.byKey(key)).toStringAsFixed(2)}x '
              '${tester.getSize(find.byKey(key))}',
        'mix ${tester.getRect(find.byKey(mix))}',
        for (final slider in inDeck(find.byType(Slider)).evaluate())
          'slider ${onScreen(slider)}',
        'deck ${tester.getRect(find.byKey(_deck))}',
        'Start/Stop ${tester.getRect(startStop())}',
      ].join('\n');

  /// How the screen is drawn: pinned or not, where the page is, and the text
  /// scale and the place of each part of the chrome. (Not how far the page
  /// scrolls: the settings in it are taller after a first session.)
  String chrome(WidgetTester tester) {
    final page = position(tester, _page);
    return [
      'pinned ${pinned(tester)}, page at ${page.pixels}',
      'ad slot ${adSlot(tester)}',
      for (final key in [stage, card, mix])
        if (find.byKey(key).evaluate().isNotEmpty)
          '$key at ${textScale(tester, find.byKey(key)).toStringAsFixed(2)}x '
              '${tester.getRect(find.byKey(key))}',
      for (final slider in inDeck(find.byType(Slider)).evaluate())
        'slider ${onScreen(slider)}',
      'deck ${tester.getRect(find.byKey(_deck))}',
      'Start/Stop ${tester.getCenter(startStop())}',
    ].join('\n');
  }

  /// The height of the settings where the chrome is pinned around them.
  double? room(WidgetTester tester) =>
      pinned(tester) ? tester.getSize(find.byKey(_settings)).height : null;

  Finder close() =>
      find.descendant(of: find.byKey(card), matching: find.byTooltip('닫기'));

  /// Closes the card as a user does where it is pinned (the button is on
  /// screen then, or the rule is broken).
  Future<void> closeCard(WidgetTester tester) async {
    if (!pinned(tester)) return dismissSaved(tester);
    await tester.tap(close());
    await tester.pump();
    expect(find.byKey(card), findsNothing);
  }

  // The card's height by (stop reason, width, text scale in hundredths,
  // live), measured in a window with room for everything.
  final cardHeights = <(String, double, int, bool), double>{};

  /// Measures the card at each text scale a plan can draw it at under [scale].
  Future<void> measureCard(WidgetTester tester, (double, double, double) phone,
      double scale, String kind) async {
    final (width, top, bottom) = phone;
    for (final at in {scale, min(scale, kPinnedTextScaleMax), 1.0}) {
      if (cardHeights.containsKey((kind, width, (at * 100).round(), true))) {
        continue;
      }
      window(tester, Size(width, 3200), at, top: top, bottom: bottom);
      await relaunch(tester);
      await start(tester);
      await saveTake(tester, reason: kind);
      for (final live in [true, false]) {
        if (!live) await stop(tester);
        expect(pinned(tester), isTrue);
        expect(textScale(tester, find.byKey(card)), at);
        cardHeights[(kind, width, (at * 100).round(), live)] =
            tester.getSize(find.byKey(card)).height;
      }
      await tester.pumpWidget(const SizedBox());
    }
  }

  /// The card on screen follows the rule of the round. [from] is the text
  /// scale of the plan that drew the chrome without the card and [had] the
  /// height the settings had then, null where that chrome was not pinned.
  /// Returns whether the card is whole.
  ///
  /// 1. Where the card fits in the settings' room by that plan (all of the
  ///    room, [kMinScrollArea] too: they have it back when the card is
  ///    closed), the chrome stays pinned by it.
  /// 2. Else it is drawn by a smaller plan the card fits in, pinned as well
  ///    (idle, where the deck is the same by every plan, the first one).
  /// 3. Only where no plan pins the chrome with the card does it scroll,
  ///    drawn by the most compact one.
  ///
  /// Pinned, the card is whole on the page, 닫기 can be tapped, and the live
  /// card is on screen above it. Unpinned, what is cut of the card is what it
  /// and the deck are taller than the page, in short windows only.
  bool expectCard(WidgetTester tester, String when,
      {required String kind,
      required double width,
      required bool live,
      required double from,
      required double? had}) {
    final page = tester.getRect(find.byKey(_page));
    final rect = tester.getRect(find.byKey(card));
    final at = textScale(tester, find.byKey(card));
    final isPinned = pinned(tester);
    expect(position(tester, _page).pixels, 0, reason: when);
    expect(at, lessThanOrEqualTo(from), reason: when);
    if (live) expect(textScale(tester, find.byKey(mix)), at, reason: when);
    bool fits(double scale) =>
        had != null &&
        cardHeights[(kind, width, (scale * 100).round(), live)]! <= had;
    if (fits(from)) {
      expect(isPinned, isTrue, reason: 'the card fits at ${from}x $when');
      expect(at, from, reason: 'the card fits at ${from}x $when');
    }
    // Chrome that is not pinned without the card is not pinned with it.
    if (had == null) expect(isPinned, isFalse, reason: when);
    if (!live) {
      final first =
          {from, min(from, kPinnedTextScaleMax), 1.0}.where(fits).firstOrNull;
      expect(isPinned, first != null, reason: when);
      expect(at, first ?? 1.0, reason: when);
    }
    final whole = rect.top >= page.top && rect.bottom <= page.bottom;
    // The chrome as it is drawn: the live card, the saved take and the deck.
    final deck = tester.getSize(find.byKey(_deck)).height;
    final above = live ? tester.getRect(find.byKey(stage)) : null;
    final chrome = (above?.height ?? 0) + rect.height + deck;
    if (isPinned) {
      expect(chrome, lessThanOrEqualTo(page.height), reason: when);
      expect(whole, isTrue, reason: when);
      expect(rect.bottom, moreOrLessEquals(page.bottom - deck), reason: when);
      expect(close().hitTestable(), findsOneWidget, reason: when);
      if (above != null) {
        expect(above.top, page.top, reason: when);
        expect(above.bottom, lessThanOrEqualTo(rect.top), reason: when);
      }
    } else {
      // The most compact plan, and not even that one pins it with the card.
      expect(at, 1.0, reason: when);
      if (had != null) expect(chrome, greaterThan(page.height), reason: when);
      // What the page has, the row of a notice (round 12) included.
      final box = tester.getRect(find.byKey(const Key('homeBox')));
      final cut = max(0.0, box.top - rect.top);
      expect(cut, moreOrLessEquals(max(0.0, rect.height + deck - box.height)),
          reason: when);
      // Round 11: the card of a cut take is the plain one and 22 dp, where
      // it was up to 72 dp more (150 dp cut, in windows up to 600 dp tall).
      final most = kind == 'user' ? 80.0 : 102.0;
      const tallest = 540.0;
      expect(cut, lessThanOrEqualTo(most), reason: when);
      if (!whole) {
        expect(tester.view.physicalSize.height, lessThanOrEqualTo(tallest),
            reason: when);
      }
    }
    if (!whole) return false;
    for (final tip in ['닫기', '공유', if (!live) '녹음 목록']) {
      expect(
          find
              .descendant(of: find.byKey(card), matching: find.byTooltip(tip))
              .hitTestable(),
          findsOneWidget,
          reason: '$tip $when');
    }
    return true;
  }

  /// A session in one window with a take saved in it, then idle with the
  /// card: every state against the rule. Returns what was seen ([pinned]: the
  /// chrome was pinned without the card during the session, [stayed]: and with
  /// it, [kept]: by the same plan).
  Future<({bool pinned, bool stayed, bool kept, bool idleWhole})> session(
      WidgetTester tester,
      (double, double, double) phone,
      double height,
      double scale,
      String kind) async {
    final (width, top, bottom) = phone;
    final when = '${width.round()}x${height.round()} at ${scale}x, $kind';
    await measureCard(tester, phone, scale, kind);
    window(tester, Size(width, height), scale, top: top, bottom: bottom);
    await relaunch(tester);
    final idle = buttons(tester);
    final idleRoom = room(tester);

    await start(tester);
    expect(buttons(tester), idle, reason: 'live $when');
    expectDiscVisible(tester, 'live $when');
    final bare = drawn(tester);
    final liveRoom = room(tester);
    final from = textScale(tester, find.byKey(mix));

    await saveTake(tester, reason: kind);
    // Nothing lies over anything: the card is what says why it was cut, and a
    // notice in the row above the page only where its line is off the page
    // (round 12: see ui_fixes_109_round12_test.dart).
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(SnackBar), findsNothing, reason: when);
    expect(find.byKey(const Key('savedCutNotice')).evaluate().isNotEmpty,
        kind != 'user' && !lineOnPage(tester, kind),
        reason: when);
    expectCard(tester, 'live $when',
        kind: kind, width: width, live: true, from: from, had: liveRoom);
    final stayed = liveRoom != null && pinned(tester);
    // Room for the card by the plan there was: nothing above the buttons has
    // changed. (A smaller plan can have its text scale, with the sliders
    // side by side.)
    final kept = drawn(tester) == bare;
    if (liveRoom != null &&
        cardHeights[(kind, width, (from * 100).round(), true)]! <= liveRoom) {
      expect(drawn(tester), bare, reason: 'live + card $when');
    }
    expect(buttons(tester), idle, reason: 'live + card $when');
    expectDiscVisible(tester, 'live + card $when');
    expect(find.byKey(_pill).hitTestable(), findsOneWidget, reason: when);
    final during = chrome(tester);

    await closeCard(tester);
    expect(drawn(tester), bare, reason: 'live, card closed $when');
    expect(room(tester), liveRoom, reason: 'live, card closed $when');

    await saveTake(tester, reason: kind);
    expect(chrome(tester), during, reason: 'live, a second take $when');
    await stop(tester);
    final idleWhole = expectCard(tester, 'idle $when',
        kind: kind,
        width: width,
        live: false,
        // Idle the plans draw the card alone: without it, the first one.
        from: idleRoom != null ? scale : 1.0,
        had: idleRoom);
    expect(buttons(tester), idle, reason: 'idle + card $when');
    expectDiscVisible(tester, 'idle + card $when');

    await closeCard(tester);
    expect(buttons(tester), idle, reason: 'idle, card closed $when');
    expect(room(tester), idleRoom, reason: 'idle, card closed $when');
    expect(caught(tester), isEmpty, reason: when);
    await tester.pumpWidget(const SizedBox());
    return (
      pinned: liveRoom != null,
      stayed: stayed,
      kept: kept,
      idleWhole: idleWhole
    );
  }

  // 1: a card the chrome had no 120 dp of settings left for unpinned it, and
  // the page then showed the card and the deck: the live card (the meter, the
  // latency) was a screen away, on an iPhone 13 at 1.15x by 442 dp. Round 8
  // had it pinned by a smaller plan, round 9 unpinned wherever the card was
  // whole. The card takes its height from the settings instead.
  group('pinned chrome is not given up for a saved take', () {
    for (final (name, size, top, bottom, scale) in [
      ('iPhone 13 390x844', Size(390, 844), 47.0, 34.0, 1.15),
      ('iPhone SE 375x667', Size(375, 667), 20.0, 0.0, 1.0),
      ('S23 360x780', Size(360, 780), 24.0, 48.0, 1.0),
    ]) {
      for (final kind in kinds) {
        testWidgets('$name at ${scale}x, $kind', (tester) async {
          window(tester, size, scale, top: top, bottom: bottom);
          await pumpHome(tester);
          await start(tester);
          expect(pinned(tester), isTrue);
          final had = room(tester)!;
          final live = tester.getRect(find.byKey(stage));
          final bare = drawn(tester);
          final page = tester.getRect(find.byKey(_page));
          expect(live.top, page.top);

          await saveTake(tester, reason: kind);
          expect(caught(tester), isEmpty);
          expect(pinned(tester), isTrue);
          // Nothing but the settings has moved.
          expect(tester.getRect(find.byKey(stage)), live);
          expect(drawn(tester), bare);
          final rect = tester.getRect(find.byKey(card));
          expect(textScale(tester, find.byKey(card)), scale);
          expect(rect.bottom, tester.getRect(find.byKey(_deck)).top);
          expect(room(tester), moreOrLessEquals(had - rect.height));
          // The settings give up their floor for it, not more than they have.
          expect(room(tester), inInclusiveRange(0, kMinScrollArea));
          expectDiscVisible(tester, 'with the card');

          await tester.tap(close());
          await tester.pump();
          expect(find.byKey(card), findsNothing);
          expect(room(tester), had);
          expect(tester.getRect(find.byKey(stage)), live);
          expect(drawn(tester), bare);
          expect(caught(tester), isEmpty);
        });
      }
    }

    // The settings under the card are still theirs: they scroll in what is
    // left, and their offset is kept as the card comes and goes.
    testWidgets('the settings scroll in what the card leaves them',
        (tester) async {
      window(tester, const Size(375, 667), 1.0, top: 20, bottom: 0);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester);
      expect(pinned(tester), isTrue);
      final settings = position(tester, _settings);
      expect(settings.maxScrollExtent, greaterThan(0));
      settings.jumpTo(settings.maxScrollExtent);
      await tester.pump();
      final at = settings.pixels;
      final stop = tester.getRect(startStop());
      await closeCard(tester);
      expect(pinned(tester), isTrue);
      // More room: the end of the settings is nearer by the card's height.
      expect(settings.pixels, settings.maxScrollExtent);
      expect(settings.pixels, lessThan(at));
      expect(tester.getRect(startStop()), stop);
      expect(caught(tester), isEmpty);
    });
  });

  // The rule in every window, for both cards: live and idle, with the card
  // and after it is closed.
  group('a saved take in every window', () {
    const scales = [1.0, 1.15, 1.3, 2.0, 3.1];
    for (final phone in phones) {
      for (final kind in kinds) {
        testWidgets('${phone.$1.round()} wide, 480 to 960 dp, $kind',
            (tester) async {
          var pinned = 0, stayed = 0, kept = 0, smaller = 0;
          for (final scale in scales) {
            for (var height = 480.0; height <= 960; height += 60) {
              final seen = await session(tester, phone, height, scale, kind);
              if (seen.pinned) pinned++;
              if (seen.stayed) stayed++;
              if (seen.stayed && seen.kept) kept++;
              if (seen.stayed && !seen.kept) smaller++;
              // No taller than the room the most compact plan leaves the
              // settings: neither card ever unpins the chrome (round 11: the
              // one of a cut take did in 81 of 464 windows), and idle the
              // plain one is whole in all of these.
              expect(seen.stayed, seen.pinned, reason: '$height at ${scale}x');
              if (kind == 'user') {
                expect(seen.idleWhole, isTrue, reason: '$height at ${scale}x');
              }
            }
          }
          // The sweep went over the outcomes: the plan there was, and a
          // smaller one for the card.
          expect(kept, greaterThan(0));
          expect(smaller, greaterThan(0));
          expect(stayed, pinned);
        });
      }
    }
  });

  // Nothing is remembered: the screen is the one a fresh launch draws for the
  // same window and state, whatever was done before, and the card follows the
  // rule all the way.
  group('the screen does not depend on how it got there', () {
    for (final (seed, phone, low, high, scale, kind) in [
      // Low: the card takes the last of the settings' room (with its link
      // on a row of its own it unpinned the chrome). High: room to spare.
      (1, phones[3], 660.0, 844.0, 1.15, kMrFreeCapReason),
      (2, phones[2], 600.0, 667.0, 1.0, kMrFreeCapReason),
      // A smaller plan for the card in both, another one in each.
      (3, phones[5], 720.0, 932.0, 3.1, kMrFreeCapReason),
      (4, phones[1], 640.0, 780.0, 2.0, 'user'),
    ]) {
      final (width, top, bottom) = phone;
      testWidgets(
          '${width.round()} wide at ${scale}x between ${low.round()} and '
          '${high.round()} dp, $kind', (tester) async {
        await measureCard(tester, phone, scale, kind);
        final sizes = [Size(width, low), Size(width, high)];
        // (window, running, card): the screen of a fresh launch, and the
        // plan's text scale and the settings' height without the card.
        final fresh = <(Size, bool, bool), String>{};
        final from = <(Size, bool), (double, double?)>{};
        for (final size in sizes) {
          for (final (running, saved) in [
            (false, false),
            (true, false),
            (true, true),
            (false, true)
          ]) {
            window(tester, size, scale, top: top, bottom: bottom);
            await relaunch(tester);
            if (!running && !saved) {
              from[(size, false)] =
                  (pinned(tester) ? scale : 1.0, room(tester));
            }
            if (running || saved) await start(tester);
            if (running && !saved) {
              from[(size, true)] =
                  (textScale(tester, find.byKey(mix)), room(tester));
            }
            if (saved) await saveTake(tester, reason: kind);
            if (saved && !running) await stop(tester);
            fresh[(size, running, saved)] = chrome(tester);
          }
        }

        window(tester, sizes[0], scale, top: top, bottom: bottom);
        await relaunch(tester);
        var size = sizes[0];
        var running = false;
        var saved = false;
        final random = Random(seed);
        final path = <String>[];
        while (path.length < 40) {
          switch (random.nextInt(4)) {
            case 0:
              running ? await stop(tester) : await start(tester);
              running = !running;
              path.add(running ? 'start' : 'stop');
            case 1:
              if (!running) continue;
              await saveTake(tester, reason: kind);
              saved = true;
              path.add('save');
            case 2:
              if (!saved) continue;
              await closeCard(tester);
              saved = false;
              path.add('close');
            case 3:
              size = size == sizes[0] ? sizes[1] : sizes[0];
              await resize(tester, size);
              path.add('${size.height.round()}');
          }
          final when = 'after ${path.join(', ')}';
          expect(chrome(tester), fresh[(size, running, saved)], reason: when);
          if (saved) {
            final (at, had) = from[(size, running)]!;
            expectCard(tester, when,
                kind: kind, width: width, live: running, from: at, had: had);
          }
          expect(caught(tester), isEmpty, reason: when);
        }
      });
    }
  });

  // 2: a take the free limit, the space or an error cut said so twice, on its
  // card and in a snackbar. The bar lay over Stop for 5 to 8 s at 2.0x and
  // over the screen at 3.1x ("Floating SnackBar presented off screen"). The
  // card says it alone, and aloud as it comes. (Round 11: where the card
  // comes cut, in windows shorter than this one, a notice above the buttons.)
  group('a take that was cut says so on its card, not in a snackbar', () {
    const takes = [
      (kMrFreeCapReason, kMrFreeCapMessage),
      ('low_space', kLowSpaceMessage),
      ('no_space', '저장 공간이 부족해 중단됐어요'),
      ('error', '오류로 중단됐어요'),
      ('cap', '최대 시간에 도달해 저장했어요'),
    ];
    for (final scale in [1.0, 2.0, 3.1]) {
      for (final (reason, says) in takes) {
        testWidgets('$reason at ${scale}x', (tester) async {
          final semantics = tester.ensureSemantics();
          window(tester, const Size(390, 844), scale, top: 47, bottom: 34);
          await pumpHome(tester);
          await start(tester);
          final stop = tester.getRect(startStop());
          await saveTake(tester, reason: reason);
          // A snackbar would be up by now.
          await tester.pump(const Duration(milliseconds: 500));
          expect(caught(tester), isEmpty);
          expect(find.byType(SnackBar), findsNothing);
          final line =
              find.descendant(of: find.byKey(card), matching: find.text(says));
          expect(line, findsOneWidget);
          // Said once as the card comes (round 13), not a live region.
          expect(tester.getSemantics(line), isSemantics(label: says));
          expect(tester.getSemantics(line),
              isNot(isSemantics(isLiveRegion: true)));
          expect(pinned(tester), isTrue);
          expect(tester.getRect(startStop()), stop);
          expectDiscVisible(tester, 'with the card');
          expect(close().hitTestable(), findsOneWidget);
          semantics.dispose();
        });
      }
    }

    testWidgets('a take the singer ended is not read out', (tester) async {
      final semantics = tester.ensureSemantics();
      window(tester, const Size(390, 844), 1.0, top: 47, bottom: 34);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester);
      final line = find.descendant(
          of: find.byKey(card), matching: find.text('이 기기에만 저장됐어요'));
      expect(line, findsOneWidget);
      expect(tester.getSemantics(line), isNot(isSemantics(isLiveRegion: true)));
      semantics.dispose();
    });

    // No card comes for a take with nothing kept, so its snackbar stays. Its
    // text is drawn at the chrome's cap: at 3.1x the bar was taller than the
    // screen.
    for (final scale in [2.0, 3.1]) {
      testWidgets('a take with nothing kept: its snackbar fits at ${scale}x',
          (tester) async {
        window(tester, const Size(390, 844), scale, top: 47, bottom: 34);
        await pumpHome(tester);
        await start(tester);
        await emit(tester, {'type': 'record', 'recording': true});
        await emit(tester, {
          'type': 'record',
          'recording': false,
          'reason': 'error',
          'durationMs': 400
        });
        await tester.pump(const Duration(milliseconds: 500));
        expect(caught(tester), isEmpty);
        expect(find.byKey(card), findsNothing);
        final text = find.text('오류로 녹음이 중단되었습니다. 저장된 녹음이 없습니다.');
        expect(text, findsOneWidget);
        expect(textScale(tester, text), kPinnedTextScaleMax);
        final bar = tester.getRect(find.byType(SnackBar));
        final screen = tester.view.physicalSize;
        expect(bar.top, greaterThanOrEqualTo(0));
        expect(bar.bottom, lessThanOrEqualTo(screen.height));
        // Gone after its 5 s.
        await tester.pump(const Duration(seconds: 6));
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(SnackBar), findsNothing);
        expectDiscVisible(tester, 'after the snackbar');
      });
    }
  });

  // 3: the name was dropped under 34 dp of title slot only. Just above that
  // it got a box that showed an ellipsis and nothing else.
  group('the logo drops a name it has no room for', () {
    const name = '에코마이크';

    testWidgets('under two glyphs of it, at every width', (tester) async {
      for (final scale in [1.0, 1.3, 2.0, 3.1]) {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        for (var width = 1.0; width <= 260; width++) {
          final when = '$width dp at ${scale}x';
          await tester.pumpWidget(MaterialApp(
            home: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(width: width, height: 56, child: const AppLogo()),
            ),
          ));
          expect(caught(tester), isEmpty, reason: when);
          final mark = tester.getRect(find.byIcon(Icons.graphic_eq_rounded));
          expect(mark.width, moreOrLessEquals(width < 26 ? width : 26),
              reason: when);
          expect(find.bySemanticsLabel(name), findsOneWidget, reason: when);
          // The mark, the gap, and two glyphs (the test font's are square).
          final glyph = Theme.of(tester.element(find.byType(AppLogo)))
                  .textTheme
                  .titleLarge!
                  .fontSize! *
              scale;
          final shown = find.text(name).evaluate().isNotEmpty;
          expect(shown, width >= 26 + 8 + 2 * glyph, reason: when);
          if (shown) {
            expect(tester.getSize(find.text(name)).width,
                greaterThanOrEqualTo(2 * glyph),
                reason: when);
            expect(
                tester.getRect(find.text(name)).right, lessThanOrEqualTo(width),
                reason: when);
          }
        }
      }
    });

    testWidgets('in the app bar', (tester) async {
      for (final (width, scale) in [
        (411.0, 1.0),
        (360.0, 1.3),
        (360.0, 2.0),
        (320.0, 2.0),
        (320.0, 3.1),
      ]) {
        final when = '$width dp at ${scale}x';
        window(tester, Size(width, 800), scale);
        await relaunch(tester);
        expect(caught(tester), isEmpty, reason: when);
        final logo = tester.getRect(find.byType(AppLogo));
        expect(find.bySemanticsLabel(name), findsOneWidget, reason: when);
        expect(tester.getRect(find.byIcon(Icons.graphic_eq_rounded)).width,
            greaterThan(0),
            reason: when);
        final text = find.text(name);
        // The app bar draws its title at 1.34x at most.
        final context = tester.element(find.byType(AppLogo));
        final glyph = MediaQuery.textScalerOf(context)
            .scale(Theme.of(context).textTheme.titleLarge!.fontSize!);
        if (text.evaluate().isEmpty) {
          expect(logo.width, lessThan(34 + 2 * glyph), reason: when);
        } else {
          expect(tester.getSize(text).width, greaterThanOrEqualTo(2 * glyph),
              reason: when);
        }
        // The name is there at the sizes most phones are at.
        if (scale == 1.0) expect(text, findsOneWidget, reason: when);
        await tester.pumpWidget(const SizedBox());
      }
    });
  });
}
