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
const _deck = Key('controlDeck');
const _pill = Key('micLivePill');

/// Regression tests for `.agent_handoff/ui_fixes_109_round11.md`.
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

  const link = Key('savedPremiumLink');
  const notice = Key('savedCutNotice');

  /// (width, status bar, navigation bar).
  const phones = [
    (320.0, 24.0, 48.0),
    (360.0, 24.0, 48.0),
    (375.0, 20.0, 0.0),
    (390.0, 47.0, 34.0),
    (411.0, 24.0, 48.0),
    (430.0, 59.0, 34.0),
  ];

  /// The line under the card's title.
  Finder line(String says) =>
      find.descendant(of: find.byKey(card), matching: find.text(says));

  /// The phone's speaker with the echo over its limit: the note under the
  /// sliders makes the deck taller.
  Future<void> onSpeaker(WidgetTester tester) async {
    route = {'output': 'speaker', 'mode': 'raw'};
    await emit(tester, {'type': 'route', ...route});
    await tester.pump(const Duration(milliseconds: 800));
    await settle(tester);
    tester
        .widget<Slider>(
            inDeck(find.byWidgetPredicate((w) => w is Slider && w.max == 0.8)))
        .onChanged!(0.8);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('speakerCapNote')), findsOneWidget);
  }

  /// The frames a notice takes to come: the card is laid out, the frame is
  /// done, and the row is given to the notice in the next one.
  Future<void> shown(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    // A notice just come swallows presses for a moment (ui_caption_hold_test).
    await tester.pump(const Duration(milliseconds: 600));
  }

  /// What the home screen has below the pill: the row of the notice, when
  /// there is one, and the page.
  Rect box(WidgetTester tester) =>
      tester.getRect(find.byKey(const Key('homeBox')));

  /// Why the take was cut can be read: on its card where the line is whole
  /// in the box, else in a notice on a row of its own above the page (round
  /// 12: in the layout, not a snackbar over it), its text no larger than the
  /// chrome's. Returns whether it took the notice.
  bool expectSaid(WidgetTester tester, String says, String when) {
    final area = box(tester);
    final page = tester.getRect(find.byKey(_page));
    final at = tester.getRect(line(says));
    final seen = at.top >= area.top - 0.01 && at.bottom <= area.bottom + 0.01;
    expect(find.byType(SnackBar), findsNothing, reason: when);
    expect(find.byKey(notice).evaluate().isNotEmpty, !seen, reason: when);
    if (seen) {
      expect(page, area, reason: when);
      return false;
    }
    final text =
        find.descendant(of: find.byKey(notice), matching: find.text(says));
    expect(text, findsOneWidget, reason: when);
    expect(textScale(tester, text), lessThanOrEqualTo(kPinnedTextScaleMax),
        reason: when);
    // The row is the top of the box and the page is under it.
    final bar = tester.getRect(find.byKey(notice));
    expect(bar.top, area.top, reason: when);
    expect(bar.bottom, page.top, reason: when);
    expect(page.bottom, area.bottom, reason: when);
    expect(bar.left, area.left, reason: when);
    expect(bar.right, area.right, reason: when);
    final words = tester.getRect(text);
    expect(words.left, greaterThanOrEqualTo(bar.left), reason: when);
    expect(words.right, lessThanOrEqualTo(bar.right), reason: when);
    final disc =
        Rect.fromCircle(center: tester.getCenter(startStop()), radius: 42);
    final pill = tester.getRect(find.byKey(_pill));
    expect(bar.bottom, lessThanOrEqualTo(disc.top), reason: when);
    expect(bar.top, greaterThanOrEqualTo(pill.bottom), reason: when);
    // Its own words: a shorter line has a gap at its middle.
    expect(
        find
            .descendant(of: find.byKey(_pill), matching: find.text('마이크 사용 중'))
            .hitTestable(),
        findsOneWidget,
        reason: when);
    expect(find.byKey(notice).hitTestable(), findsOneWidget, reason: when);
    expect(
        deckIcon(Icons.fiber_manual_record, Icons.check_rounded).hitTestable(),
        findsOneWidget,
        reason: when);
    return true;
  }

  // 1: the way to Premium was on a row of its own under the line that says
  // the free limit cut the take. With it the card was taller than the 120 dp
  // the settings can give, and it unpinned the chrome in 81 of 464 windows
  // where the plain card leaves it pinned. The line is the link.
  group('the way to Premium is the line that says the take was cut', () {
    for (final (width, top, bottom) in [phones[0], phones[1], phones[5]]) {
      testWidgets('${width.round()} wide', (tester) async {
        final semantics = tester.ensureSemantics();
        window(tester, Size(width, 780), 1.0, top: top, bottom: bottom);
        await pumpHome(tester);
        await start(tester);
        await saveTake(tester);
        expect(find.byKey(link), findsNothing);
        final plain = tester.getSize(find.byKey(card)).height;

        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        final box = tester.getRect(find.byKey(card));
        final target = tester.getRect(find.byKey(link));
        final says = tester.getRect(line(kMrFreeCapMessage));
        // No row under the line: the line is in the link.
        expect(target.top, lessThanOrEqualTo(says.top));
        expect(target.bottom, greaterThanOrEqualTo(says.bottom));
        expect(target.left, lessThanOrEqualTo(says.left));
        expect(target.right, greaterThanOrEqualTo(says.right));
        expect(target.height, greaterThanOrEqualTo(48));
        expect(target.width, greaterThanOrEqualTo(48));
        expect(target.top, greaterThanOrEqualTo(box.top));
        expect(target.bottom, lessThanOrEqualTo(box.bottom));
        // The settings' floor: the card takes no more than they can give.
        expect(box.height, lessThanOrEqualTo(kMinScrollArea));
        expect(box.height - plain, lessThanOrEqualTo(22));
        expect(pinned(tester), isTrue);

        // Read as what it does, the line in it as what it says (aloud once as
        // the card comes: round 13, not a live region).
        expect(
            tester.getSemantics(find.byKey(link)),
            isSemantics(
                label: '프리미엄으로 더 길게 녹음하기', isButton: true, hasTapAction: true));
        expect(tester.getSemantics(line(kMrFreeCapMessage)),
            isSemantics(label: kMrFreeCapMessage));
        expect(tester.getSemantics(line(kMrFreeCapMessage)),
            isNot(isSemantics(isLiveRegion: true)));

        // The buttons of the card are not under the link.
        for (final tip in ['닫기', '공유']) {
          expect(
              find
                  .descendant(
                      of: find.byKey(card), matching: find.byTooltip(tip))
                  .hitTestable(),
              findsOneWidget);
        }
        await tester.tap(find.byKey(link));
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.byKey(const Key('premiumHeadline')), findsOneWidget);
        expect(caught(tester), isEmpty);
        semantics.dispose();
      });
    }
  });

  // 2: round 10 took the snackbars away: the card says why. Where the chrome
  // is not pinned the page shows its bottom, and in a window 480 to 510 dp
  // tall the top of the card, the line with it, is above the page: nothing
  // said why the take was cut. A notice says it there (round 12: on a row of
  // its own above the page, not a snackbar lifted over it).
  group('a card that comes cut says why in a notice above the page', () {
    for (final (name, size, top, bottom, scale, speaker) in [
      ('320x480 at 3.1x', Size(320, 480), 24.0, 48.0, 3.1, false),
      ('430x480 at 1.0x', Size(430, 480), 59.0, 34.0, 1.0, false),
      ('360x510 at 2.0x on the speaker', Size(360, 510), 24.0, 48.0, 2.0, true),
    ]) {
      testWidgets(name, (tester) async {
        window(tester, size, scale, top: top, bottom: bottom);
        await pumpHome(tester);
        await start(tester);
        if (speaker) await onSpeaker(tester);
        final before = buttons(tester);

        // The singer's own stop: nothing to say.
        await saveTake(tester);
        await shown(tester);
        expect(find.byKey(notice), findsNothing);

        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        expect(expectSaid(tester, kMrFreeCapMessage, name), isTrue);
        // The page was not moved to the line: Stop is where it was.
        expect(buttons(tester), before);
        expectDiscVisible(tester, name);

        // The next cut take while the notice is up: its own notice.
        await saveTake(tester, reason: 'low_space');
        await shown(tester);
        expect(find.byKey(notice), findsOneWidget);
        expect(expectSaid(tester, kLowSpaceMessage, name), isTrue);
        expect(buttons(tester), before);
        expectDiscVisible(tester, name);

        // It stays as long as the line is off the page: no timer.
        await tester.pump(const Duration(seconds: 30));
        expect(expectSaid(tester, kLowSpaceMessage, name), isTrue);
        expect(buttons(tester), before);
        expect(caught(tester), isEmpty);
      });
    }

    testWidgets('no notice where the card says it', (tester) async {
      window(tester, const Size(360, 780), 1.0);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester, reason: kMrFreeCapReason);
      await shown(tester);
      expect(expectSaid(tester, kMrFreeCapMessage, 'pinned'), isFalse);
      // 720 dp: the row of its own unpinned the chrome here.
      await resize(tester, const Size(360, 720));
      expect(pinned(tester), isTrue);
      expect(expectSaid(tester, kMrFreeCapMessage, 'pinned'), isFalse);
      expect(caught(tester), isEmpty);
    });
  });

  // Under 480 dp there was no place for a notice between the pill and the
  // buttons at large text: none then. The row is taken from the page now, and
  // the captions give way to it, so the take says why in every window.
  group('a notice in windows under 480 dp', () {
    testWidgets('360x450 at 1.0x and at 1.3x', (tester) async {
      for (final scale in [1.0, 1.3]) {
        window(tester, const Size(360, 450), scale);
        await relaunch(tester);
        await start(tester);
        final before = buttons(tester);
        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        expect(expectSaid(tester, kMrFreeCapMessage, '${scale}x'), isTrue);
        expect(buttons(tester), before);
        expectDiscVisible(tester, '${scale}x');
        expect(caught(tester), isEmpty);
      }
    });
  });

  // Both in every window, wired and on the speaker with the note of its
  // limit: the card of a cut take leaves the chrome pinned wherever it is
  // pinned without it, like the plain card (the one of a take an error cut
  // is the plain one), and why the take was cut can be read, on the card or
  // in the notice above the page. The buttons do not move, Stop is whole and
  // the pill is there (rounds 6 to 10).
  group('a cut take in every window', () {
    const scales = [1.0, 1.15, 1.3, 2.0, 3.1];
    const heights = [480.0, 510.0, 540.0, 600, 660, 720, 780, 840, 900, 960];
    const takes = [
      ('error', '오류로 중단됐어요'),
      (kMrFreeCapReason, kMrFreeCapMessage),
    ];
    for (final phone in phones) {
      for (final speaker in [false, true]) {
        final (width, top, bottom) = phone;
        testWidgets(
            '${width.round()} wide, 480 to 960 dp, '
            '${speaker ? 'the speaker at its limit' : 'wired'}',
            (tester) async {
          var pinnedBare = 0, onCard = 0, inNotice = 0;
          for (final scale in scales) {
            for (final height in heights) {
              final when = '${width.round()}x${height.round()} at ${scale}x';
              window(tester, Size(width, height.toDouble()), scale,
                  top: top, bottom: bottom);
              await relaunch(tester);
              final idle = buttons(tester);
              final idleBare = pinned(tester);
              await start(tester);
              if (speaker) await onSpeaker(tester);
              final liveBare = pinned(tester);
              if (liveBare) pinnedBare++;
              expect(buttons(tester), idle, reason: 'live $when');

              for (final (kind, says) in takes) {
                final at = '$kind, live $when';
                await saveTake(tester, reason: kind);
                await shown(tester);
                expect(pinned(tester), liveBare, reason: at);
                expectSaid(tester, says, at) ? inNotice++ : onCard++;
                expect(buttons(tester), idle, reason: at);
                expectDiscVisible(tester, at);
                // Its own words: a shorter line has a gap at its middle.
                expect(
                    find
                        .descendant(
                            of: find.byKey(_pill),
                            matching: find.text('마이크 사용 중'))
                        .hitTestable(),
                    findsOneWidget,
                    reason: at);
              }

              await stop(tester);
              expect(pinned(tester), idleBare, reason: 'idle $when');
              expect(buttons(tester), idle, reason: 'idle $when');
              expectDiscVisible(tester, 'idle $when');
              // Idle the deck is shorter: the line is on the page.
              final page = tester.getRect(find.byKey(_page));
              expect(tester.getRect(line(kMrFreeCapMessage)).top,
                  greaterThanOrEqualTo(page.top),
                  reason: 'idle $when');
              expect(caught(tester), isEmpty, reason: when);
              await tester.pumpWidget(const SizedBox());
            }
          }
          // The sweep went over both: chrome pinned without the card, and
          // (but on the phone with no system bar under the buttons) a card
          // that comes cut.
          expect(pinnedBare, greaterThan(0));
          expect(onCard, greaterThan(inNotice));
          expect(inNotice, width == 375 ? 0 : greaterThan(0));
        });
      }
    }
  });
}
