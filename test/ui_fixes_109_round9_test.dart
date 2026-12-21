import 'dart:async';
import 'dart:math';

import 'package:echomic/ads.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
import 'package:echomic/mr.dart';
import 'package:echomic/premium.dart';
import 'package:echomic/ui_kit.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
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

/// Regression tests for `.agent_handoff/ui_fixes_109_round9.md`.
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
  const phones = [(360.0, 24.0, 48.0), (375.0, 20.0, 0.0), (411.0, 24.0, 48.0)];

  Rect onScreen(Element element) {
    final box = element.renderObject! as RenderBox;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  /// What a saved take's card that fits leaves alone during a session: the
  /// text scale of what is above the buttons, and where the sliders and the
  /// buttons are on screen.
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

  // The card's height by (width, text scale in hundredths, live), measured in
  // a window with room for everything.
  final cardHeights = <(double, int, bool), double>{};

  /// Measures the card at each text scale a plan can draw it at under [scale].
  Future<void> measureCard(
      WidgetTester tester, (double, double, double) phone, double scale) async {
    final (width, top, bottom) = phone;
    for (final at in {scale, min(scale, kPinnedTextScaleMax), 1.0}) {
      if (cardHeights.containsKey((width, (at * 100).round(), true))) continue;
      window(tester, Size(width, 2400), at, top: top, bottom: bottom);
      await relaunch(tester);
      await start(tester);
      await saveTake(tester);
      for (final live in [true, false]) {
        if (!live) await stop(tester);
        expect(pinned(tester), isTrue);
        expect(textScale(tester, find.byKey(card)), at);
        cardHeights[(width, (at * 100).round(), live)] =
            tester.getSize(find.byKey(card)).height;
      }
      await tester.pumpWidget(const SizedBox());
    }
  }

  /// The card on screen follows the rule (round 10: pinned chrome is not
  /// given up for a card). [from] is the text scale of the plan that drew the
  /// chrome without the card and [room] the height the settings had then,
  /// null where that chrome was not pinned. Returns whether the card is whole.
  ///
  /// - It is not drawn by a larger plan than that one.
  /// - Where it fits in the settings' room by that plan (all of the room:
  ///   they have it back when the card is closed), it is drawn by it, pinned.
  /// - Else by the first smaller plan it fits in, pinned too.
  /// - Pinned, it is whole on the page, its buttons can be tapped, and the
  ///   live card above it is on screen.
  /// - Only where no plan pins the chrome with it does it scroll, drawn by
  ///   the most compact one. What is cut of it then is what the card and the
  ///   deck are taller than the page: under 80 dp, in windows up to 540 dp.
  bool expectCard(WidgetTester tester, String when,
      {required double width,
      required bool live,
      required double from,
      required double? room}) {
    final page = tester.getRect(find.byKey(_page));
    final rect = tester.getRect(find.byKey(card));
    final at = textScale(tester, find.byKey(card));
    final isPinned = pinned(tester);
    expect(position(tester, _page).pixels, 0, reason: when);
    expect(at, lessThanOrEqualTo(from), reason: when);
    if (live) expect(textScale(tester, find.byKey(mix)), at, reason: when);
    bool fits(double scale) =>
        room != null &&
        cardHeights[(width, (scale * 100).round(), live)]! <= room;
    if (fits(from)) {
      expect(at, from, reason: 'the card fits at ${from}x $when');
      expect(isPinned, isTrue, reason: 'the card fits at ${from}x $when');
    }
    // Chrome that is not pinned without the card is not pinned with it.
    if (room == null) expect(isPinned, isFalse, reason: when);
    if (!live) {
      // Idle the deck is the same by every plan, so the plan is known
      // outright: the first, from that one, with room for the card.
      final first =
          {from, min(from, kPinnedTextScaleMax), 1.0}.where(fits).firstOrNull;
      expect(at, first ?? 1.0, reason: when);
      expect(isPinned, first != null, reason: when);
    }
    final whole = rect.top >= page.top && rect.bottom <= page.bottom;
    // The chrome as it is drawn: the live card, the saved take and the deck.
    final deck = tester.getSize(find.byKey(_deck)).height;
    final chrome = (live ? tester.getSize(find.byKey(stage)).height : 0) +
        rect.height +
        deck;
    if (isPinned) {
      expect(whole, isTrue, reason: when);
      expect(chrome, lessThanOrEqualTo(page.height), reason: when);
      if (live) {
        expect(tester.getRect(find.byKey(stage)).top, page.top, reason: when);
      }
    } else {
      // The most compact plan, and not even that one pins it with the card.
      expect(at, 1.0, reason: when);
      if (room != null) expect(chrome, greaterThan(page.height), reason: when);
      final cut = max(0.0, page.top - rect.top);
      expect(cut, moreOrLessEquals(max(0.0, rect.height + deck - page.height)),
          reason: when);
      expect(cut, lessThan(80), reason: when);
      if (!whole) {
        expect(tester.view.physicalSize.height, lessThanOrEqualTo(540),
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

  /// The height of the settings where the chrome is pinned around them.
  double? room(WidgetTester tester) =>
      pinned(tester) ? tester.getSize(find.byKey(_settings)).height : null;

  /// A session in one window with a take saved in it, then idle with the
  /// card: every state against the rule. Returns what was seen ([unpinned]:
  /// the card unpinned chrome that was pinned without it).
  Future<
          ({
            bool keptLive,
            bool liveWhole,
            bool idleWhole,
            double idleAt,
            bool unpinned
          })>
      session(WidgetTester tester, (double, double, double) phone,
          double height, double scale) async {
    final (width, top, bottom) = phone;
    final when = '${width.round()}x${height.round()} at ${scale}x';
    await measureCard(tester, phone, scale);
    window(tester, Size(width, height), scale, top: top, bottom: bottom);
    await relaunch(tester);
    final idle = buttons(tester);
    final idlePinned = pinned(tester);
    final idleRoom = room(tester);

    await start(tester);
    expect(buttons(tester), idle, reason: 'live $when');
    expectDiscVisible(tester, 'live $when');
    final bare = drawn(tester);
    final barePinned = pinned(tester);
    final from = textScale(tester, find.byKey(mix));
    final liveRoom = room(tester);

    await saveTake(tester);
    final liveWhole = expectCard(tester, 'live $when',
        width: width, live: true, from: from, room: liveRoom);
    var unpinned = barePinned && !pinned(tester);
    // The plan is the one there was: nothing above the buttons has changed.
    final keptLive = textScale(tester, find.byKey(card)) == from;
    if (keptLive) expect(drawn(tester), bare, reason: 'live + card $when');
    expect(buttons(tester), idle, reason: 'live + card $when');
    expectDiscVisible(tester, 'live + card $when');
    expect(find.byKey(_pill).hitTestable(), findsOneWidget, reason: when);

    await dismissSaved(tester);
    expect(drawn(tester), bare, reason: 'live, card dismissed $when');
    expect(pinned(tester), barePinned, reason: 'live, card dismissed $when');

    await saveTake(tester);
    await stop(tester);
    final idleWhole = expectCard(tester, 'idle $when',
        width: width,
        live: false,
        // Idle the plans draw the card alone: without it, the first one.
        from: idlePinned ? scale : 1.0,
        room: idleRoom);
    final idleAt = textScale(tester, find.byKey(card));
    unpinned |= idlePinned && !pinned(tester);
    expect(buttons(tester), idle, reason: 'idle + card $when');
    expectDiscVisible(tester, 'idle + card $when');

    await dismissSaved(tester);
    expect(buttons(tester), idle, reason: 'idle, card dismissed $when');
    expect(pinned(tester), idlePinned, reason: 'idle, card dismissed $when');
    expect(caught(tester), isEmpty, reason: when);
    await tester.pumpWidget(const SizedBox());
    return (
      keptLive: keptLive,
      liveWhole: liveWhole,
      idleWhole: idleWhole,
      idleAt: idleAt,
      unpinned: unpinned
    );
  }

  // 1: idle the deck has no sliders, so the plan at the system text size
  // always "pins without the card", and chrome that a card unpinned was drawn
  // by it whatever the card's height: past 1.3x in a short window the card was
  // taller than the room above the deck, its top (and 닫기) off screen.
  // Round 10: the plan it is whole by pins it, as it does without the card.
  group('idle, a saved take is whole in a short window', () {
    for (final (scale, drawnAt) in [(2.0, 1.3), (3.1, 1.3)]) {
      testWidgets('360x520 at ${scale}x', (tester) async {
        window(tester, const Size(360, 520), scale);
        await pumpHome(tester);
        final idle = buttons(tester);
        await start(tester);
        await saveTake(tester);
        await stop(tester);
        expect(pinned(tester), isTrue);
        final page = tester.getRect(find.byKey(_page));
        final rect = tester.getRect(find.byKey(card));
        expect(rect.top, greaterThanOrEqualTo(page.top));
        expect(rect.bottom, lessThanOrEqualTo(page.bottom));
        // At the system scale it is taller than the room above the buttons.
        expect(textScale(tester, find.byKey(card)), drawnAt);
        expect(buttons(tester), idle);
        expectDiscVisible(tester, 'idle with the card');
        for (final tip in ['공유', '녹음 목록']) {
          expect(
              find
                  .descendant(
                      of: find.byKey(card), matching: find.byTooltip(tip))
                  .hitTestable(),
              findsOneWidget,
              reason: tip);
        }
        await tester.tap(find.byTooltip('닫기'));
        await tester.pump();
        expect(find.byKey(card), findsNothing);
        expect(buttons(tester), idle);
        expect(caught(tester), isEmpty);
      });
    }
  });

  // 2: during a session a card that did not pin at the plan there was sent
  // the chrome down the ladder to one that did, also when the card was whole
  // on screen as it was: the sliders shrank under the thumb (and at heights in
  // between they did not: 690 at 1.0x, 700 as drawn, 750 at 1.0x, 770 at 1.3x,
  // 870 as drawn).
  // Round 10: "fits" is in the room the settings had, the chrome pinned (it
  // was whole above the deck, the live card scrolled off screen). Where the
  // card does not fit there the next plan down draws it, pinned as well.
  group('live, a saved take that fits leaves the sliders as they were', () {
    testWidgets('375 wide at 2.0x, every 10 dp from 660 to 900',
        (tester) async {
      const phone = (375.0, 20.0, 0.0);
      await measureCard(tester, phone, 2.0);
      final kept = <double>[], smaller = <double>[];
      for (var height = 660.0; height <= 900; height += 10) {
        window(tester, Size(375, height), 2.0, top: 20, bottom: 0);
        await relaunch(tester);
        await start(tester);
        if (!pinned(tester) || textScale(tester, find.byKey(mix)) != 2.0) {
          continue;
        }
        final bare = drawn(tester);
        final had = room(tester)!;
        await saveTake(tester);
        expect(
            expectCard(tester, 'at $height',
                width: 375, live: true, from: 2.0, room: had),
            isTrue,
            reason: 'at $height');
        expect(pinned(tester), isTrue, reason: 'at $height');
        final fits = cardHeights[(375.0, 200, true)]! <= had;
        expect(textScale(tester, find.byKey(card)), fits ? 2.0 : lessThan(2.0),
            reason: 'at $height');
        if (fits) {
          expect(drawn(tester), bare, reason: 'at $height');
          kept.add(height);
        } else {
          smaller.add(height);
        }
        await dismissSaved(tester);
        expect(pinned(tester), isTrue, reason: 'at $height');
        expect(drawn(tester), bare, reason: 'at $height');
        expect(caught(tester), isEmpty, reason: 'at $height');
      }
      expect(kept, containsAll(<double>[690, 750, 760, 770, 860, 870]));
      // (The banner is 62 dp taller from 720 dp up.)
      expect(smaller, containsAll(<double>[660, 680, 730, 740]));
    });
  });

  // The rule, in every window: idle and during a session, with the card and
  // after it is dismissed.
  group('a saved take in every window', () {
    const scales = [1.0, 1.3, 1.31, 1.6, 2.0, 2.6, 3.1];
    for (final phone in phones) {
      testWidgets('${phone.$1.round()} wide, 480 to 960 dp', (tester) async {
        var kept = 0, smaller = 0;
        for (final scale in scales) {
          for (var height = 480.0; height <= 960; height += 30) {
            final seen = await session(tester, phone, height, scale);
            if (seen.keptLive) kept++;
            if (seen.idleAt < scale) smaller++;
            // Idle there is room for the card by some plan in all of these.
            expect(seen.idleWhole, isTrue, reason: '$height at ${scale}x');
            // Round 10: this card is no taller than the room the most compact
            // plan leaves the settings, so it never unpins the chrome.
            expect(seen.unpinned, isFalse, reason: '$height at ${scale}x');
          }
        }
        // The sweep went over both outcomes: the plan there was, and a
        // smaller one for the card.
        expect(kept, greaterThan(0));
        expect(smaller, greaterThan(0));
      });
    }
  });

  // Nothing is remembered: the screen is the one a fresh launch draws for the
  // same window and state, whatever was done before, and the card follows the
  // rule all the way.
  group('the screen does not depend on how it got there', () {
    for (final (seed, phone, low, high, scale) in [
      (1, phones[0], 520.0, 760.0, 3.1),
      (2, phones[1], 690.0, 800.0, 2.0),
      (3, phones[2], 600.0, 914.0, 2.6),
      (4, phones[0], 480.0, 700.0, 1.6),
    ]) {
      final (width, top, bottom) = phone;
      testWidgets(
          '${width.round()} wide at ${scale}x between ${low.round()} and '
          '${high.round()} dp', (tester) async {
        await measureCard(tester, phone, scale);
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
            if (saved) await saveTake(tester);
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
              await saveTake(tester);
              saved = true;
              path.add('save');
            case 2:
              if (!saved) continue;
              await dismissSaved(tester);
              saved = false;
              path.add('dismiss');
            case 3:
              size = size == sizes[0] ? sizes[1] : sizes[0];
              await resize(tester, size);
              path.add('${size.height.round()}');
          }
          final when = 'after ${path.join(', ')}';
          expect(chrome(tester), fresh[(size, running, saved)], reason: when);
          if (saved) {
            final (at, had) = from[(size, running)]!;
            final whole = expectCard(tester, when,
                width: width, live: running, from: at, room: had);
            // Idle there is room for the card by some plan in all of these.
            if (!running) expect(whole, isTrue, reason: when);
          }
          expect(caught(tester), isEmpty, reason: when);
        }
      });
    }
  });

  // 3: the app bar's title gets what the actions leave: 16 dp at 3.1x in a
  // 320 dp window. The mark and the gap after it are 34 dp of fixed width, so
  // however the name gave way the row overflowed.
  group('the logo fits the title slot it is given', () {
    testWidgets('320 wide at 3.1x', (tester) async {
      window(tester, const Size(320, 640), 3.1);
      await pumpHome(tester);
      expect(caught(tester), isEmpty);
      final logo = tester.getRect(find.byType(AppLogo));
      final mark = tester.getRect(find.byIcon(Icons.graphic_eq_rounded));
      expect(mark.width, greaterThan(0));
      expect(mark.left, greaterThanOrEqualTo(logo.left));
      expect(mark.right, lessThanOrEqualTo(logo.right));
      // What is next to it starts where the logo ends.
      expect(logo.right,
          lessThanOrEqualTo(tester.getRect(find.byTooltip('프리미엄')).left));
      // Read out in full, shown or not.
      expect(find.bySemanticsLabel('에코마이크'), findsOneWidget);
    });

    testWidgets('at every width', (tester) async {
      await tester.pumpWidget(const MaterialApp(
          home: Center(child: SizedBox(width: 0, child: AppLogo()))));
      expect(caught(tester), isEmpty);
      for (var width = 1.0; width <= 200; width++) {
        await tester.pumpWidget(MaterialApp(
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: width, height: 56, child: const AppLogo()),
          ),
        ));
        expect(caught(tester), isEmpty, reason: '$width dp');
        final mark = tester.getRect(find.byIcon(Icons.graphic_eq_rounded));
        // (Scaled down to the slot: to a rounding error.)
        expect(mark.right, lessThan(width + 1e-6), reason: '$width dp');
        expect(mark.width, moreOrLessEquals(width < 26 ? width : 26),
            reason: '$width dp');
        expect(find.bySemanticsLabel('에코마이크'), findsOneWidget,
            reason: '$width dp');
        if (width >= 160) {
          // Room for all of it: the name is there, uncut.
          final name = find.text('에코마이크');
          expect(tester.getRect(name).right, lessThanOrEqualTo(width));
          expect(
              tester
                  .renderObject<RenderParagraph>(find.descendant(
                      of: name, matching: find.byType(RichText)))
                  .didExceedMaxLines,
              isFalse,
              reason: '$width dp');
        }
      }
    });
  });
}
