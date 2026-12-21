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

/// Regression tests for `.agent_handoff/ui_fixes_109_round6.md`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  MockStreamHandlerEventSink? sink;
  MockStreamHandlerEventSink? importSink;
  var route = <String, Object?>{};
  final adCalls = <String>[];
  var mono = Duration.zero;

  final ump = MethodChannel('plugins.flutter.io/google_mobile_ads/ump',
      StandardMethodCodec(UserMessagingCodec()));
  final ads = MethodChannel('plugins.flutter.io/google_mobile_ads',
      StandardMethodCodec(AdMessageCodec()));

  setUp(() {
    Ads.resetForTesting();
    route = {};
    adCalls.clear();
    mono = Duration.zero;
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
    messenger.setMockStreamHandler(_importEvents,
        MockStreamHandler.inline(onListen: (args, events) {
      importSink = events;
    }));
    // A real banner slot: consent allows ads and the plugin sizes the banner
    // (112 dp large anchored on a tall screen, 50 dp otherwise).
    messenger.setMockMethodCallHandler(ump, (call) async {
      return call.method == 'ConsentInformation#canRequestAds' ? true : null;
    });
    messenger.setMockMethodCallHandler(ads, (call) async {
      adCalls.add(call.method);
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

  /// The home screen, idle, with the ad slot sized.
  Future<void> pumpHome(WidgetTester tester) async {
    await tester.pumpWidget(const EchomicApp());
    await tester.pump(const Duration(milliseconds: 50));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(tester.getSize(find.byType(AdBanner)).height, greaterThan(0),
        reason: 'the ad slot is present');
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

  /// The buttons are where they were at [was], within 1 dp, and on screen:
  /// the whole 84 dp Start/Stop disc inside the page's viewport without
  /// scrolling (round 7 A), under the mic row when there is one (round 7 B).
  void expectUnmoved(
      WidgetTester tester, ({Offset start, Offset record}) was, String when) {
    final now = buttons(tester);
    expect((now.start - was.start).distance, lessThanOrEqualTo(1),
        reason: 'Start/Stop moved by ${now.start - was.start} $when');
    expect((now.record - was.record).distance, lessThanOrEqualTo(1),
        reason: 'record moved by ${now.record - was.record} $when');
    expect(startStop().hitTestable(), findsOneWidget, reason: when);
    final page = tester.getRect(find.byKey(_page));
    final disc = Rect.fromCircle(center: now.start, radius: 42);
    expect(position(tester, _page).pixels, 0, reason: when);
    expect(disc.top, greaterThanOrEqualTo(page.top),
        reason: 'the Start/Stop disc is cut off at the top $when');
    expect(disc.bottom, lessThanOrEqualTo(page.bottom), reason: when);
    final pill = find.byKey(_pill);
    if (pill.evaluate().isNotEmpty) {
      final rect = tester.getRect(pill);
      final screen = Offset.zero & tester.view.physicalSize;
      expect(rect.height, greaterThan(0), reason: when);
      expect(rect.top, greaterThanOrEqualTo(tester.view.padding.top),
          reason: 'the mic row is under the status bar $when');
      expect(rect.left, greaterThanOrEqualTo(screen.left), reason: when);
      expect(rect.right, lessThanOrEqualTo(screen.right), reason: when);
      expect(rect.bottom, lessThanOrEqualTo(page.top),
          reason: 'the page covers the mic row $when');
      expect(pill.hitTestable(), findsOneWidget, reason: when);
    }
    expect(caught(tester), isEmpty, reason: when);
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
    'tablet landscape 1280x800': (Size(1280, 800), 24.0, 24.0),
    'foldable landscape 900x700': (Size(900, 700), 24.0, 24.0),
    // Round 7 A: split-screen windows shorter than the deck with two lines of
    // captions under the buttons. The top of Stop was cut off (15 to 30 dp).
    'short 360x360': (Size(360, 360), 24.0, 48.0),
    'short 360x330': (Size(360, 330), 24.0, 24.0),
    'short 411x300': (Size(411, 300), 24.0, 0.0),
    // Round 7 B: around the height where the live chrome stops being pinned.
    '360x700': (Size(360, 700), 24.0, 48.0),
    '360x720': (Size(360, 720), 24.0, 48.0),
    '393x700': (Size(393, 700), 24.0, 48.0),
    '360x667': (Size(360, 667), 24.0, 48.0),
    '393x640': (Size(393, 640), 24.0, 48.0),
  };
  const scales = [1.0, 1.3, 2.0, 3.1];

  void open(WidgetTester tester, String name, double scale) {
    final w = windows[name]!;
    window(tester, w.$1, scale, top: w.$2, bottom: w.$3);
  }

  // 4: a session and a half in every window at every text size. The deck's
  // scale was picked by what fitted, so it changed with the state (idle fits
  // more than live), and a caption that wrapped in one state only (시작 후 가능)
  // moved the row of buttons above it.
  group('the buttons stay where they are', () {
    for (final name in windows.keys) {
      for (final scale in scales) {
        testWidgets('$name at ${scale}x', (tester) async {
          open(tester, name, scale);
          await pumpHome(tester);
          final idle = buttons(tester);
          await start(tester);
          expectUnmoved(tester, idle, 'on Start');
          await emit(tester, {'type': 'record', 'recording': true});
          expectUnmoved(tester, idle, 'when a take starts');
          await emit(tester, {
            'type': 'record',
            'recording': false,
            'reason': 'user',
            'path': '/tmp/a.wav',
            'durationMs': 83000
          });
          expect(find.byKey(const Key('savedCard')), findsOneWidget);
          expectUnmoved(tester, idle, 'when the saved card appears');
          await dismissSaved(tester);
          expectUnmoved(tester, idle, 'when the saved card is dismissed');
          await stop(tester);
          expectUnmoved(tester, idle, 'on Stop');
          await start(tester);
          await saveTake(tester);
          await stop(tester);
          expectUnmoved(tester, idle, 'on Stop with a saved take');
          await start(tester);
          expectUnmoved(tester, idle, 'on Start with a saved take');
          await stop(tester);
          await dismissSaved(tester);
          expectUnmoved(tester, idle, 'when the saved card is dismissed, idle');
        });
      }
    }

    // The record caption of a take is taller than 녹음 (larger figures, and a
    // second line under the free MR limit).
    for (final (name, scale) in [
      ('S23 360x780', 1.3),
      ('narrow 300x500', 3.1)
    ]) {
      testWidgets('$name at ${scale}x: a take under the free MR limit',
          (tester) async {
        open(tester, name, scale);
        await pumpHome(tester);
        final idle = buttons(tester);
        importSink!.success({
          'type': 'imported',
          'id': 'a.mp3',
          'file': '/mr/a.mp3',
          'title': 'Song',
          'durationMs': 90000,
          'bytes': 10,
        });
        await settle(tester);
        await settle(tester);
        // Past the "MR을 불러왔어요" snackbar.
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(find.byType(SnackBar), findsNothing);
        await start(tester);
        await emit(tester, {'type': 'record', 'recording': true});
        mono = const Duration(seconds: 45);
        await emit(tester,
            {'type': 'level', 'rms': 0.1, 'mrState': 2, 'mrPos': 45000});
        expect(inDeck(find.text('0:45')), findsOneWidget);
        expect(inDeck(find.text('/ 1:00')), findsOneWidget);
        expect(inDeck(find.text('15초 남음')), findsOneWidget);
        expectUnmoved(tester, idle, 'in a take under the free MR limit');
      });
    }

    // 누르는 동안 wraps where 고정됨 does not.
    testWidgets('narrow 300x500 at 1.3x: the auto-tune latch', (tester) async {
      open(tester, 'narrow 300x500', 1.3);
      await pumpHome(tester);
      await start(tester);
      final live = buttons(tester);
      await tester.tap(find.byIcon(Icons.push_pin_outlined));
      await tester.pump();
      expect(inDeck(find.text('고정됨')), findsOneWidget);
      expectUnmoved(tester, live, 'when auto-tune is latched');
    });
  });

  // 1: idle was pinned by plan 0 (the system scale, no cap) where live only
  // fitted capped, so Start made the deck's captions smaller and moved the
  // buttons down (108 to 171 dp at 3.1x).
  group('the deck is drawn at one text scale, idle and live', () {
    for (final name in [
      '360x640',
      'S23 360x780',
      'iPhone SE 375x667',
      '411x914'
    ]) {
      for (final scale in scales) {
        testWidgets('$name at ${scale}x', (tester) async {
          open(tester, name, scale);
          final drawn =
              scale < kPinnedTextScaleMax ? scale : kPinnedTextScaleMax;
          await pumpHome(tester);
          for (final text in ['녹음', '시작', '시작 후 가능', '오토튠', '누르는 동안']) {
            expect(textScale(tester, inDeck(find.text(text))), drawn,
                reason: 'idle: $text');
          }
          final idle = tester.getRect(startStop());
          await start(tester);
          for (final text in ['녹음', '끝내기', '오토튠', '누르는 동안']) {
            expect(textScale(tester, inDeck(find.text(text))), drawn,
                reason: 'live: $text');
          }
          expect(tester.getRect(startStop()), idle);
          // The settings keep the size the user asked for.
          expect(
              textScale(
                  tester,
                  find
                      .descendant(
                          of: find.byKey(_settings),
                          matching: find.byType(Text))
                      .first),
              scale);
        });
      }
    }

    // What is above the buttons still goes down to 1.0 to stay pinned.
    testWidgets('the plans draw the cards and the sliders, not the buttons',
        (tester) async {
      // Only the plan at 1.0 pins the chrome here. (Round 9: a saved take's
      // card that fits no longer brings the plan down; it is drawn by the
      // plan there was.)
      window(tester, const Size(360, 725), 3.1);
      await pumpHome(tester);
      await start(tester);
      expect(pinned(tester), isTrue);
      await saveTake(tester);
      for (final chrome in ['liveStage', 'savedCard', 'pinnedMix']) {
        expect(textScale(tester, find.byKey(Key(chrome))), 1.0, reason: chrome);
      }
      expect(textScale(tester, inDeck(find.text('끝내기'))), kPinnedTextScaleMax);
    });
  });

  // 2: with the live card gone a saved take's idle screen was pinned by plan
  // 0 again, the deck at the system scale: Start sat 55 dp above where Stop
  // had been.
  group('Stop with a saved take', () {
    for (final name in ['S23 360x780', 'iPhone SE 375x667']) {
      testWidgets('$name at 2.0x: Start is where Stop was', (tester) async {
        open(tester, name, 2.0);
        await pumpHome(tester);
        await start(tester);
        await saveTake(tester);
        final live = buttons(tester);
        await stop(tester);
        expect(find.byKey(const Key('savedCard')), findsOneWidget);
        expectUnmoved(tester, live, 'on Stop with a saved take');
      });
    }

    // The plan is no longer remembered for the height left under the mic row
    // (which goes with the session), but idle, where every plan fits, still
    // does not pick how live chrome that scrolls is drawn.
    testWidgets('idle does not pick the plan of chrome that scrolls',
        (tester) async {
      open(tester, 'narrow 300x500', 3.1);
      await pumpHome(tester);
      expect(pinned(tester), isTrue);
      await start(tester);
      expect(pinned(tester), isFalse);
      for (final chrome in ['liveStage', 'pinnedMix']) {
        expect(textScale(tester, find.byKey(Key(chrome))), 1.0, reason: chrome);
      }
    });
  });

  // 3: unpinned, the settings (the primary scroll view) cannot scroll, so the
  // tap did nothing. Round 7 E: it still does nothing during a session, where
  // the top of the page is a screen away from Stop.
  group('a status-bar tap', () {
    Future<void> tap(WidgetTester tester) async {
      tester.simulateStatusBarTap();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
    }

    // Too short for the idle chrome to be pinned.
    void openShort(WidgetTester tester) =>
        window(tester, const Size(375, 400), 1.0, top: 20, bottom: 0);

    testWidgets('scrolls the unpinned page to its top', (tester) async {
      openShort(tester);
      await pumpHome(tester);
      expect(pinned(tester), isFalse);
      final page = position(tester, _page);
      // It opens at the bottom (reversed: 0), the settings' top above the window.
      expect(page.pixels, 0);
      final body = tester.getRect(find.byKey(_page));
      expect(tester.getRect(find.byKey(_settings)).top, lessThan(body.top));
      await tap(tester);
      expect(page.maxScrollExtent, greaterThan(0));
      expect(page.pixels, page.maxScrollExtent);
      expect(tester.getRect(find.byKey(_settings)).top, body.top);
      expect(caught(tester), isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    // Round 10: a saved take no longer unpins the iPhone SE's chrome
    // (375x667). 375x540 is too short for the live chrome, with or without.
    testWidgets('leaves the unpinned page alone during a session',
        (tester) async {
      for (final short in [false, true]) {
        short
            ? openShort(tester)
            : window(tester, const Size(375, 540), 1.0, top: 20, bottom: 0);
        await pumpHome(tester);
        await start(tester);
        await saveTake(tester);
        expect(pinned(tester), isFalse);
        final page = position(tester, _page);
        expect(page.maxScrollExtent, greaterThan(0));
        final stop = tester.getRect(startStop());
        tester.simulateStatusBarTap();
        for (var i = 0; i < 80; i++) {
          await tester.pump(const Duration(milliseconds: 25));
          expect(page.pixels, 0);
          expect(tester.getRect(startStop()), stop);
        }
        expect(startStop().hitTestable(), findsOneWidget);
        expect(caught(tester), isEmpty);
        await tester.pumpWidget(const SizedBox());
        Ads.resetForTesting();
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('leaves the pinned page alone', (tester) async {
      open(tester, 'iPhone mini 375x812', 1.0);
      await pumpHome(tester);
      await start(tester);
      expect(pinned(tester), isTrue);
      position(tester, _settings).jumpTo(200);
      await tester.pump();
      final deck = tester.getRect(find.byKey(_deck));
      await tap(tester);
      expect(position(tester, _settings).pixels, 0);
      expect(position(tester, _page).pixels, 0);
      expect(tester.getRect(find.byKey(_deck)), deck);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('does not scroll the page under another screen',
        (tester) async {
      openShort(tester);
      await pumpHome(tester);
      expect(pinned(tester), isFalse);
      final navigator = Navigator.of(tester.element(find.byKey(_page)));
      navigator.push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: SizedBox.expand())));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tap(tester);
      navigator.pop();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(position(tester, _page).pixels, 0);
      // In front again, it does.
      await tap(tester);
      final page = position(tester, _page);
      expect(page.pixels, page.maxScrollExtent);
      expect(page.pixels, greaterThan(0));
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });
}
