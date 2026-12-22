import 'dart:async';
import 'dart:math';

import 'package:echomic/ads.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
import 'package:echomic/mr.dart';
import 'package:echomic/premium.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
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

/// Regression tests for `.agent_handoff/ui_fixes_109_round13.md`.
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

  double textScale(WidgetTester tester, Finder of) =>
      MediaQuery.textScalerOf(tester.element(of)).scale(100) / 100;

  Finder deckIcon(IconData a, IconData b) => inDeck(
      find.byWidgetPredicate((w) => w is Icon && (w.icon == a || w.icon == b)));
  Finder startStop() => deckIcon(Icons.play_arrow_rounded, Icons.stop_rounded);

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
  const notice = Key('savedCutNotice');
  const box = Key('homeBox');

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

  /// The page, less the row, shows Stop over the deck's bottom inset (84 + 12
  /// + 1) with the captions gone: the least a row can be given.
  bool room(WidgetTester tester, double scale) =>
      area(tester).height - rowDp(scale) >= 97;

  bool discWhole(WidgetTester tester) {
    final p = pageRect(tester);
    final d = disc(tester);
    return d.top >= p.top - 0.01 && d.bottom <= p.bottom + 0.01;
  }

  /// Where the reason of a cut take is, live: `row`, `card` or `limit` (no
  /// room for a row, the line not whole on the card). Every window is one.
  String where(WidgetTester tester, String says, double scale, String when) {
    final shown = find.byKey(notice).evaluate().isNotEmpty;
    final whole = onPage(tester, line(says));
    expect(find.byType(SnackBar), findsNothing, reason: when);
    if (shown) {
      expect(room(tester, scale), isTrue, reason: '$when: a row without room');
      expect(whole, isFalse, reason: '$when: the row and the line on the page');
      expect(discWhole(tester), isTrue, reason: '$when: Stop cut by the row');
      expect(pageRect(tester).top, area(tester).top + rowDp(scale),
          reason: when);
      return 'row';
    }
    if (whole) return 'card';
    expect(room(tester, scale), isFalse, reason: '$when: no row, and room');
    return 'limit';
  }

  String captions(WidgetTester tester) {
    final name = inDeck(find.text('끝내기'));
    final any = name.evaluate().isNotEmpty ? name : inDeck(find.text('시작'));
    if (any.evaluate().isEmpty) return 'none';
    final subs = inDeck(find.text('누르는 동안')).evaluate().isNotEmpty;
    return '${subs ? 'both' : 'names'} at ${textScale(tester, any)}x';
  }

  // 1 and 3: the captions made room for the row whether it was there or not:
  // 42 windows 336-414 dp tall lost them with no cut take at all. They are
  // what they were before the row (4e50180, recorded over this sweep) and
  // give way only while the row is there.
  group('without a cut take the captions are those of 4e50180', () {
    const reference = [
      (1.0, [(300, 'none'), (336, 'names at 1.0x'), (348, 'both at 1.0x')]),
      (
        1.3,
        [
          (300, 'none'),
          (342, 'names at 1.0x'),
          (354, 'both at 1.0x'),
          (384, 'both at 1.3x'),
        ]
      ),
      (
        2.0,
        [
          (300, 'none'),
          (342, 'names at 1.0x'),
          (354, 'both at 1.0x'),
          (384, 'both at 1.3x'),
        ]
      ),
      (
        3.1,
        [
          (300, 'none'),
          (342, 'names at 1.0x'),
          (354, 'both at 1.0x'),
          (384, 'both at 1.3x'),
        ]
      ),
    ];
    for (final (scale, steps) in reference) {
      testWidgets('360 wide, 300 to 900 dp at ${scale}x, idle and live',
          (tester) async {
        window(tester, const Size(360, 900), scale);
        await pumpHome(tester);
        for (var h = 300; h <= 900; h += 6) {
          final when = '360x$h at ${scale}x';
          await resize(tester, Size(360, h.toDouble()));
          final want = steps.lastWhere((s) => s.$1 <= h).$2;
          expect(captions(tester), want, reason: 'idle $when');
          await start(tester);
          expect(captions(tester), want, reason: 'live $when');
          await stop(tester);
          expect(find.byKey(notice), findsNothing, reason: when);
        }
      });
    }
  });

  // 1 and 3: Stop is whole at every dp with the row, and the row is not given
  // where it could not be (the disclosed limit): a window whose page, less the
  // row, is under 97 dp says why on the card, if it can, and aloud.
  group('Stop is whole under the row at every dp from 300 to 600', () {
    for (final (scale, limit, card) in [
      (1.0, 331, 476),
      (1.3, 343, 513),
      (2.0, 343, 513),
      (3.1, 343, 513),
    ]) {
      testWidgets('360 wide at ${scale}x', (tester) async {
        window(tester, const Size(360, 600), scale);
        await pumpHome(tester);
        await start(tester);
        await saveTake(tester, reason: kMrFreeCapReason);
        final seen = <String, List<int>>{};
        for (var h = 300; h <= 600; h++) {
          final when = '360x$h at ${scale}x';
          tester.view.physicalSize = Size(360, h.toDouble());
          await tester.pump();
          await shown(tester);
          final at = where(tester, kMrFreeCapMessage, scale, when);
          seen.putIfAbsent(at, () => []).add(h);
          if (area(tester).height >= 97) {
            expect(discWhole(tester), isTrue, reason: when);
          }
          // It stays so: no row that comes and goes, no captions that follow.
          final before =
              (find.byKey(notice).evaluate().length, captions(tester));
          for (var i = 0; i < 4; i++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(
              (find.byKey(notice).evaluate().length, captions(tester)), before,
              reason: when);
          expect(position(tester, _page).pixels, 0, reason: when);
          expect(caught(tester), isEmpty, reason: when);
        }
        // The windows that do not show the row (the limit), the windows
        // that do, and those where the card says it.
        expect(seen.map((k, v) => MapEntry(k, (v.first, v.last, v.length))), {
          'limit': (300, limit, limit - 299),
          'row': (limit + 1, card - 1, card - 1 - limit),
          'card': (card, 600, 600 - card + 1),
        });
      });
    }
  });

  group('with the speaker note, the deck is taller', () {
    for (final scale in [1.0, 3.1]) {
      testWidgets('360 wide at ${scale}x, every 2 dp from 300 to 700',
          (tester) async {
        window(tester, const Size(360, 700), scale);
        await pumpHome(tester);
        await start(tester);
        await onSpeaker(tester);
        await saveTake(tester, reason: kMrFreeCapReason);
        final seen = <String>{};
        for (var h = 300; h <= 700; h += 2) {
          final when = '360x$h at ${scale}x on the speaker';
          tester.view.physicalSize = Size(360, h.toDouble());
          await tester.pump();
          await shown(tester);
          seen.add(where(tester, kMrFreeCapMessage, scale, when));
          if (area(tester).height >= 97) {
            expect(discWhole(tester), isTrue, reason: when);
          }
          final before = find.byKey(notice).evaluate().length;
          for (var i = 0; i < 4; i++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(find.byKey(notice).evaluate().length, before, reason: when);
          expect(caught(tester), isEmpty, reason: when);
        }
        expect(seen, containsAll(['row', 'limit']));
      });
    }
  });

  // 2: the every-dp sweep of round 8 (the captions change where the page has
  // 1 dp too little for a row of them), with the row shown: `inset.bottom - 1`
  // in the caption budget cut the top of the Stop disc by 1 dp at those
  // heights. Live, the page less the row is 97 dp from the window `from` up
  // by the row's height; under it the row is not given (the limit).
  group(
      'the Stop disc is whole at every height the captions change at, '
      'with the row', () {
    for (final (scale, from) in [(1.0, 308.0), (1.3, 314.0)]) {
      final row = rowDp(scale);
      for (final (width, part) in [(360.0, 0.0), (360.57, 0.43)]) {
        testWidgets(
            'every dp from ${from + part} to ${390 + row + part} at ${scale}x, '
            '$width dp wide', (tester) async {
          final seen = <String>{};
          var rows = 0, limit = 0;
          for (var height = from + part; height <= 390 + row + part; height++) {
            final when = '${width}x$height at ${scale}x';
            window(tester, Size(width, height), scale);
            Ads.resetForTesting();
            await pumpHome(tester);
            await start(tester);
            await saveTake(tester, reason: kMrFreeCapReason);
            await shown(tester);
            expect(area(tester).height, moreOrLessEquals(97 + height - from),
                reason: when);
            expect(discWhole(tester), isTrue, reason: when);
            // The row from the window that has 97 dp under it, and only then.
            final has = find.byKey(notice).evaluate().isNotEmpty;
            expect(has, height - from >= row, reason: when);
            expect(where(tester, kMrFreeCapMessage, scale, when),
                has ? 'row' : 'limit',
                reason: when);
            has ? rows++ : limit++;
            if (has) {
              expect(pageRect(tester).height,
                  moreOrLessEquals(area(tester).height - row),
                  reason: when);
            }
            seen.add(captions(tester));
            expect(caught(tester), isEmpty, reason: when);
            await tester.pumpWidget(const SizedBox());
          }
          expect(limit, row.round(), reason: 'windows without the row');
          expect(rows, greaterThan(70));
          expect(seen.containsAll(['none', 'names at 1.0x', 'both at 1.0x']),
              isTrue);
        });
      }
    }
  });

  /// The announcements that say why a take was cut.
  group('why a take was cut is announced once, as its card comes', () {
    int liveNodes(WidgetTester tester, String says) {
      var live = 0;
      void walk(SemanticsNode node) {
        if (node.flagsCollection.isLiveRegion && node.label.contains(says)) {
          live++;
        }
        node.visitChildren((child) {
          walk(child);
          return true;
        });
      }

      walk(tester
          .renderObject(find.byType(Scaffold).first)
          .owner!
          .semanticsOwner!
          .rootSemanticsNode!);
      return live;
    }

    testWidgets('once per take, not by the page scrolling or a route popped',
        (tester) async {
      final semantics = tester.ensureSemantics();
      window(tester, const Size(360, 640), 2.0);
      await pumpHome(tester);
      await start(tester);
      expect(said, isEmpty);
      await saveTake(tester, reason: kMrFreeCapReason);
      await shown(tester);
      expect(said, [kMrFreeCapMessage]);
      expect(liveNodes(tester, kMrFreeCapMessage), 0);

      // The line crosses the edges of the page, the row comes and goes.
      final page = position(tester, _page);
      expect(page.maxScrollExtent, greaterThan(0));
      final seen = <bool>{};
      for (final at in [
        page.maxScrollExtent,
        0.0,
        page.maxScrollExtent / 2,
        0.0
      ]) {
        page.jumpTo(at);
        await tester.pump();
        await shown(tester);
        seen.add(find.byKey(notice).evaluate().isNotEmpty);
        expect(liveNodes(tester, kMrFreeCapMessage), 0);
      }
      expect(seen, {true, false}, reason: 'the row came and went');
      expect(said, [kMrFreeCapMessage]);

      // A route pushed over the screen and popped.
      final navigator = Navigator.of(tester.element(find.byKey(_page)));
      navigator.push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('other screen'))));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      navigator.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await shown(tester);
      expect(said, [kMrFreeCapMessage]);

      // The next take is announced once, the singer's own stop never.
      await saveTake(tester, reason: 'low_space');
      await shown(tester);
      expect(said, [kMrFreeCapMessage, kLowSpaceMessage]);
      await saveTake(tester);
      await shown(tester);
      expect(said, [kMrFreeCapMessage, kLowSpaceMessage]);
      expect(caught(tester), isEmpty);
      semantics.dispose();
    });

    testWidgets('also where the card says it', (tester) async {
      final semantics = tester.ensureSemantics();
      window(tester, const Size(390, 844), 1.0, top: 47, bottom: 34);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester, reason: 'low_space');
      await shown(tester);
      expect(find.byKey(notice), findsNothing);
      expect(said, [kLowSpaceMessage]);
      expect(liveNodes(tester, kLowSpaceMessage), 0);
      semantics.dispose();
    });
  });

  // 5: the split the commit claims, exactly: of the 450 cases under 480 dp
  // that used to be dropped, how many are said in the row, how many on the
  // card, how many by neither (the limit: the 430 dp wide phone with 59 and 34
  // dp of bars, 360 dp tall, from 1.3x up).
  testWidgets('450 cut takes under 480 dp: the row, the card, the limit',
      (tester) async {
    const scales = [1.0, 1.15, 1.3, 2.0, 3.1];
    const heights = [360.0, 400.0, 440.0, 465.0, 479.0];
    const takes = [
      (kMrFreeCapReason, kMrFreeCapMessage),
      ('low_space', kLowSpaceMessage),
      ('error', '오류로 중단됐어요'),
    ];
    final got = <String, Map<String, int>>{};
    final limited = <String>[];
    for (final (width, top, bottom) in phones) {
      final of = got['${width.round()}'] = {'row': 0, 'card': 0, 'limit': 0};
      for (final scale in scales) {
        for (final height in heights) {
          final when = '${width.round()}x${height.round()} at ${scale}x';
          window(tester, Size(width, height), scale, top: top, bottom: bottom);
          await relaunch(tester);
          await start(tester);
          for (final (kind, says) in takes) {
            await saveTake(tester, reason: kind);
            await shown(tester);
            final at = where(tester, says, scale, '$kind, $when');
            of[at] = of[at]! + 1;
            if (at == 'limit') limited.add('$kind, $when');
            expect(caught(tester), isEmpty, reason: '$kind, $when');
          }
          await tester.pumpWidget(const SizedBox());
        }
      }
    }
    expect(got, {
      '320': {'row': 71, 'card': 4, 'limit': 0},
      '360': {'row': 68, 'card': 7, 'limit': 0},
      '375': {'row': 30, 'card': 45, 'limit': 0},
      '390': {'row': 71, 'card': 4, 'limit': 0},
      '411': {'row': 62, 'card': 13, 'limit': 0},
      '430': {'row': 66, 'card': 0, 'limit': 9},
    });
    expect(limited.length, 9);
    expect(limited.every((c) => c.contains('430x360 at')), isTrue,
        reason: '$limited');
    var total = 0;
    for (final v in got.values) {
      total += v.values.reduce((a, b) => a + b);
    }
    expect(total, 450);
  }, timeout: const Timeout(Duration(minutes: 5)));
}
