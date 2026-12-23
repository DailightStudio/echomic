import 'dart:async';
import 'dart:math';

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

/// Regression tests for `.agent_handoff/ui_fixes_109_round14.md`.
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
  // What was announced to the screen reader (SemanticsService).
  final said = <String>[];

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
    said.clear();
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
    messenger.setMockDecodedMessageHandler<dynamic>(
        SystemChannels.accessibility, (message) async {
      final m = message as Map;
      if (m['type'] == 'announce') {
        said.add((m['data'] as Map)['message'] as String);
      }
      return null;
    });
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
    messenger.setMockDecodedMessageHandler<dynamic>(
        SystemChannels.accessibility, null);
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

  /// A take that ends. No card is expected: in the background there are no
  /// frames to draw it.
  Future<void> endTake(WidgetTester tester, {String reason = 'user'}) async {
    await emit(tester, {'type': 'record', 'recording': true});
    await emit(tester, {
      'type': 'record',
      'recording': false,
      'reason': reason,
      'path': '/tmp/a.wav',
      'durationMs': 83000
    });
  }

  Future<void> saveTake(WidgetTester tester, {String reason = 'user'}) async {
    await endTake(tester, reason: reason);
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

  double textScale(WidgetTester tester, Finder of) =>
      MediaQuery.textScalerOf(tester.element(of)).scale(100) / 100;

  Finder deckIcon(IconData a, IconData b) => inDeck(
      find.byWidgetPredicate((w) => w is Icon && (w.icon == a || w.icon == b)));
  Finder startStop() => deckIcon(Icons.play_arrow_rounded, Icons.stop_rounded);

  const card = Key('savedCard');
  const notice = Key('savedCutNotice');
  const box = Key('homeBox');

  /// The line under the card's title.
  Finder line(String says) =>
      find.descendant(of: find.byKey(card), matching: find.text(says));

  /// The frames a notice takes to come: the card is laid out, the frame is
  /// done, and the row is given to the notice in the next one.
  Future<void> shown(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// What the home screen has below the pill: the notice's row, and the page.
  Rect area(WidgetTester tester) => tester.getRect(find.byKey(box));

  Rect disc(WidgetTester tester) =>
      Rect.fromCircle(center: tester.getCenter(startStop()), radius: 42);

  /// The page the singer sees: the box less the row of a notice.
  Rect pageRect(WidgetTester tester) => tester.getRect(find.byKey(_page));

  /// Whole means inside the visible page, not the band under the row.
  bool onPage(WidgetTester tester, Finder what) {
    final at = tester.getRect(what);
    final p = pageRect(tester);
    return at.top >= p.top - 0.01 && at.bottom <= p.bottom + 0.01;
  }

  /// The height of the row: 6 dp and a line of the pill, at most at 1.3x.
  double rowDp(double scale) =>
      6 +
      TextScaler.linear(min(scale, kPinnedTextScaleMax))
          .scale(18)
          .ceilToDouble();

  bool discWhole(WidgetTester tester) {
    final p = pageRect(tester);
    final d = disc(tester);
    return d.top >= p.top - 0.01 && d.bottom <= p.bottom + 0.01;
  }

  String captions(WidgetTester tester) {
    final name = inDeck(find.text('끝내기'));
    final any = name.evaluate().isNotEmpty ? name : inDeck(find.text('시작'));
    if (any.evaluate().isEmpty) return 'none';
    final subs = inDeck(find.text('누르는 동안')).evaluate().isNotEmpty;
    return '${subs ? 'both' : 'names'} at ${textScale(tester, any)}x';
  }

  /// The deck's Record circle.
  Finder recordIcon() =>
      deckIcon(Icons.fiber_manual_record, Icons.check_rounded);

  Offset recordAt(WidgetTester tester) => tester.getCenter(recordIcon());

  Offset stopAt(WidgetTester tester) => tester.getCenter(startStop());

  /// The notice is in the tree, wherever the page has taken it.
  bool rowThere() => find.byKey(notice).evaluate().isNotEmpty;

  /// A notice the singer can see: one scrolled off the screen is not shown.
  bool rowShown(WidgetTester tester) {
    if (!rowThere()) return false;
    final at = tester.getRect(find.byKey(notice));
    final a = area(tester);
    return at.top >= a.top - 0.01 && at.bottom <= a.bottom + 0.01;
  }

  /// Every [step] dp of the page, from its bottom to its top: [each] is
  /// called with the row as it settles at that offset.
  Future<void> everyPixel(WidgetTester tester, int step,
      Future<void> Function(double at) each) async {
    final page = position(tester, _page);
    final max = page.maxScrollExtent;
    expect(max, greaterThan(0));
    for (var at = 0.0; at <= max; at += step) {
      page.jumpTo(at);
      await tester.pump();
      await shown(tester);
      await each(at);
    }
  }

  // 1: the place of the notice does not change from frame to frame at a fixed
  // offset. A scroll test with a take whose line is cut, at every pixel, idle
  // and live.
  group('the row does not flip with the scroll, pixel by pixel', () {
    for (final (height, scale) in [(350.0, 1.0), (360.0, 1.0), (380.0, 1.3)]) {
      for (final live in [false, true]) {
        testWidgets('360x$height at ${scale}x, ${live ? 'live' : 'idle'}',
            (tester) async {
          window(tester, Size(360, height), scale);
          await pumpHome(tester);
          await start(tester);
          await saveTake(tester, reason: kMrFreeCapReason);
          await shown(tester);
          if (!live) await stop(tester);
          await shown(tester);
          var rows = 0, flips = 0;
          bool? last;
          await everyPixel(tester, 1, (at) async {
            final was = (rowThere(), captions(tester));
            for (var i = 0; i < 3; i++) {
              await tester.pump(const Duration(milliseconds: 50));
              expect((rowThere(), captions(tester)), was,
                  reason: 'flips at offset $at');
            }
            if (was.$1) rows++;
            if (last != null && last != was.$1) flips++;
            last = was.$1;
          });
          // The row comes where the line is cut and goes where it is not.
          expect(rows, greaterThan(50));
          expect(flips, greaterThan(1));
          expect(caught(tester), isEmpty);
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }
  });

  // 2: the Record circle is where the finger is when it is tapped, and the
  // tap hides the row (the old take's card goes): what the row took from the
  // captions is not given back until the session ends.
  group('Record and Stop stay where they are as the row goes', () {
    for (final (height, scale) in [
      (350.0, 1.0),
      (360.0, 1.0),
      (380.0, 1.3),
    ]) {
      testWidgets('360x$height at ${scale}x', (tester) async {
        window(tester, Size(360, height), scale);
        await pumpHome(tester);
        await start(tester);
        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        expect(rowShown(tester), isTrue);
        final record = recordAt(tester), stopB = stopAt(tester);

        // The tap on Record: the card goes with the row.
        await emit(tester, {'type': 'record', 'recording': true});
        await shown(tester);
        expect(find.byKey(card), findsNothing);
        expect(rowShown(tester), isFalse);
        expect(recordAt(tester), record, reason: 'Record moved under the tap');
        expect(stopAt(tester), stopB);

        // The take is cut again: the row comes back, nothing moves.
        await emit(tester, {
          'type': 'record',
          'recording': false,
          'reason': kMrFreeCapReason,
          'path': '/tmp/b.wav',
          'durationMs': 83000
        });
        await shown(tester);
        expect(rowShown(tester), isTrue);
        expect(recordAt(tester), record);
        expect(stopAt(tester), stopB);

        // The next take is the singer's own; the session goes on as it was.
        await emit(tester, {'type': 'record', 'recording': true});
        await shown(tester);
        expect(recordAt(tester), record);
        await saveTake(tester);
        await shown(tester);
        expect(rowShown(tester), isFalse);
        expect(recordAt(tester), record);
        expect(stopAt(tester), stopB);

        // The session ends: nothing moves (round 15: the reserve is kept
        // until the card is closed, not released with the session).
        await stop(tester);
        await shown(tester);
        expect(recordAt(tester), record);
        expect(stopAt(tester), stopB);
        expect(caught(tester), isEmpty);
      });
    }

    testWidgets('a session that starts with the row there keeps it',
        (tester) async {
      window(tester, const Size(360, 350), 1.0);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester, reason: kMrFreeCapReason);
      await shown(tester);
      await stop(tester);
      await shown(tester);
      expect(rowShown(tester), isTrue, reason: 'the card is still cut, idle');
      await start(tester);
      await shown(tester);
      final record = recordAt(tester);
      await emit(tester, {'type': 'record', 'recording': true});
      await shown(tester);
      expect(rowShown(tester), isFalse);
      expect(recordAt(tester), record);
    });
  });

  // 2 and 3: the same live, scrolled: the notice comes and goes with the page,
  // in its row or over the captions, never while the line is whole, and the
  // buttons do not move. The Stop disc is whole at every offset.
  group('scrolled, the row comes and goes and nothing moves', () {
    for (final (scale, heights) in [
      (1.0, [336, 344, 352, 360, 372]),
      (1.3, [356, 368, 384, 404]),
    ]) {
      testWidgets('360 wide at ${scale}x, windows $heights', (tester) async {
        final rowH = rowDp(scale);
        var comes = 0;
        for (final h in heights) {
          final when = '360x$h at ${scale}x';
          window(tester, Size(360, h.toDouble()), scale);
          await pumpHome(tester);
          await start(tester);
          final caps = captions(tester);
          await saveTake(tester, reason: kMrFreeCapReason);
          await shown(tester);
          // Cut at the bottom of the page, the row is there from the start.
          expect(rowShown(tester), isTrue, reason: when);
          // The deck is on the page: it goes with it, and with nothing else.
          final record = recordAt(tester), stopB = stopAt(tester);
          var before = true;
          await everyPixel(tester, 3, (at) async {
            Offset unscrolled(Offset o) => o.translate(0, -at);
            final here = '$when at $at';
            final now = rowThere();
            final deck = inDeck(find.byKey(notice)).evaluate().isNotEmpty;
            if (now != before) comes++;
            before = now;
            expect(unscrolled(recordAt(tester)), record, reason: here);
            expect(unscrolled(stopAt(tester)), stopB, reason: here);
            expect(captions(tester), deck ? 'none' : caps, reason: here);
            if (at == 0) expect(discWhole(tester), isTrue, reason: here);
            if (now) {
              expect(find.byKey(card), findsOneWidget, reason: here);
              expect(pageRect(tester).top, area(tester).top + (deck ? 0 : rowH),
                  reason: here);
              expect(onPage(tester, line(kMrFreeCapMessage)), isFalse,
                  reason: '$here: the notice, and the line is whole');
            }
            // Live at every offset: the mic row says it, which is where it is
            // read once the line and the notice are both off the screen.
            final said = find.descendant(
                of: find.byKey(_pill), matching: find.text(kMrFreeCapShort));
            expect(said, findsOneWidget, reason: here);
            expect(tester.getRect(said).top, greaterThanOrEqualTo(0),
                reason: here);
            if (!now) {
              expect(onPage(tester, line(kMrFreeCapMessage)), isTrue,
                  reason: '$here: no row, and the line is cut');
            }
            // A notice off the screen is one over captions scrolled away: the
            // row is never somewhere it cannot be seen.
            if (now && !rowShown(tester)) {
              expect(deck, isTrue, reason: here);
            }
            expect(caught(tester), isEmpty, reason: here);
          });
          await tester.pumpWidget(const SizedBox());
        }
        expect(comes, greaterThan(heights.length), reason: 'the row moved');
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  });

  // 4: a take cut while the app is not in front is said when the app is.
  group('a cut take is announced when the app is resumed', () {
    void lifecycle(WidgetTester tester, List<AppLifecycleState> states) {
      for (final state in states) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
    }

    const away = [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ];
    const back = [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ];

    testWidgets('once, not while it is in the background', (tester) async {
      final semantics = tester.ensureSemantics();
      window(tester, const Size(360, 640), 2.0);
      await pumpHome(tester);
      await start(tester);
      lifecycle(tester, away);
      await endTake(tester, reason: kMrFreeCapReason);
      expect(said, isEmpty, reason: 'announced into the background');

      lifecycle(tester, back);
      await shown(tester);
      expect(said, [kMrFreeCapMessage]);

      // Once: another trip to the background says nothing more.
      lifecycle(tester, away);
      lifecycle(tester, back);
      await shown(tester);
      expect(said, [kMrFreeCapMessage]);

      // In front, a cut take is said as its card comes, as before.
      await saveTake(tester, reason: 'low_space');
      await shown(tester);
      expect(said, [kMrFreeCapMessage, kLowSpaceMessage]);
      // The purchase checks that come with the resumes end.
      await tester.pump(const Duration(seconds: 15));
      expect(caught(tester), isEmpty);
      semantics.dispose();
    });

    testWidgets('not if the card is gone when the app is back', (tester) async {
      window(tester, const Size(360, 640), 2.0);
      await pumpHome(tester);
      await start(tester);
      lifecycle(tester, away);
      await endTake(tester, reason: kMrFreeCapReason);
      // A new take replaces the card before the app is back.
      await emit(tester, {'type': 'record', 'recording': true});
      lifecycle(tester, back);
      await shown(tester);
      expect(said, isEmpty);
      // The purchase check that comes with a resume ends.
      await tester.pump(const Duration(seconds: 15));
      expect(caught(tester), isEmpty);
    });
  });
}
