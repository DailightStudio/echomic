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

/// What the home screen is showing in a matrix cell.
enum _Show {
  idle,
  idleSaved,
  // A session the system ended: the red hint line under the hero.
  stoppedHint,
  live,
  liveSaved,
  // A take in progress: the REC timer under the record button.
  recording,
  // The same with an MR loaded on the free plan: the 72 dp ring around the
  // record button, "0:45 / 1:00" and "15초 남음".
  recordingMr,
  // On the phone speaker with the echo above its cap: the route tip in the
  // settings and the cap note in the deck.
  speaker,
}

extension on _Show {
  bool get live => index >= _Show.live.index;
  bool get recording => this == _Show.recording || this == _Show.recordingMr;
}

/// Regression tests for `.agent_handoff/ui_fixes_109_round5.md`.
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

  /// A window resize, with the banner's re-pick (it waits for the resize to
  /// settle, then asks the plugin for a size).
  Future<void> resize(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 100));
    }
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

  /// The home screen with the ad slot sized, showing [show].
  Future<void> pumpHome(WidgetTester tester, [_Show show = _Show.idle]) async {
    await tester.pumpWidget(const EchomicApp());
    await tester.pump(const Duration(milliseconds: 50));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(tester.getSize(find.byType(AdBanner)).height, greaterThan(0),
        reason: 'the ad slot is present');
    if (show == _Show.idle) return;
    await emit(tester, {'type': 'state', 'running': true});
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byKey(const Key('pinnedMix')), findsOneWidget);
    switch (show) {
      case _Show.idle || _Show.live:
        break;
      case _Show.liveSaved:
        await saveTake(tester);
      case _Show.idleSaved:
        await saveTake(tester);
        await emit(tester, {'type': 'state', 'running': false});
        await tester.pump(const Duration(milliseconds: 800));
      case _Show.stoppedHint:
        await emit(tester,
            {'type': 'state', 'running': false, 'reason': 'background'});
        await tester.pump(const Duration(milliseconds: 800));
        expect(find.text('앱 화면을 연 채로 시작을 눌러 주세요.'), findsOneWidget);
      case _Show.recording || _Show.recordingMr:
        final mr = show == _Show.recordingMr;
        if (mr) {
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
        }
        await emit(tester, {'type': 'record', 'recording': true});
        mono = const Duration(seconds: 45);
        await emit(tester, {
          'type': 'level',
          'rms': 0.1,
          if (mr) 'mrState': 2,
          if (mr) 'mrPos': 45000,
        });
        expect(inDeck(find.text('0:45')), findsOneWidget);
        expect(inDeck(find.text('/ 1:00')), mr ? findsOneWidget : findsNothing);
        expect(inDeck(find.text('15초 남음')), mr ? findsOneWidget : findsNothing);
        final ring = inDeck(find.byType(CircularProgressIndicator));
        expect(ring, mr ? findsOneWidget : findsNothing);
        if (mr) expect(tester.getSize(ring), const Size(72, 72));
      case _Show.speaker:
        route = {'output': 'speaker', 'mode': 'speaker_aec'};
        await emit(tester, {'type': 'route', ...route});
        await tester.pump(const Duration(milliseconds: 800));
        await settle(tester);
        tester
            .widget<Slider>(inDeck(
                find.byWidgetPredicate((w) => w is Slider && w.max == 0.8)))
            .onChanged!(0.8);
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const Key('speakerEarphoneTip')), findsOneWidget);
        expect(find.byKey(const Key('speakerCapNote')), findsOneWidget);
    }
    expect(find.byKey(const Key('liveStage')),
        show.live ? findsOneWidget : findsNothing);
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

  Finder stop() => inDeck(find.byIcon(Icons.stop_rounded));

  /// 1: the "마이크 사용 중" row is on screen, in no scroll view, between the
  /// app bar and the page.
  Rect expectPillOnScreen(WidgetTester tester) {
    final pill = find.byKey(_pill);
    expect(pill, findsOneWidget);
    expect(find.ancestor(of: pill, matching: find.byType(Scrollable)),
        findsNothing,
        reason: 'the mic indicator must not be able to scroll away');
    final rect = tester.getRect(pill);
    final window = tester.view.physicalSize / tester.view.devicePixelRatio;
    expect(rect.width, greaterThan(0));
    expect(rect.height, greaterThan(0));
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(rect.right, lessThanOrEqualTo(window.width));
    expect(rect.top,
        greaterThanOrEqualTo(tester.getRect(find.byType(AppBar)).bottom));
    expect(
        rect.bottom, lessThanOrEqualTo(tester.getRect(find.byKey(_page)).top));
    expect(
        tester
            .widget<Text>(
                find.descendant(of: pill, matching: find.byType(Text)).first)
            .data,
        anyOf('마이크 사용 중', '녹음 중'));
    return rect;
  }

  /// The rule of round 4 (nothing overflows; the chrome is pinned around at
  /// least [kMinScrollArea] of settings, or everything scrolls in one scroll
  /// view with every control reachable), and while the mic is live the
  /// indicator is on screen wherever the page is scrolled to. (Round 10: a
  /// saved take's card takes its height from that area while it is shown, and
  /// is whole when the chrome is pinned.)
  Future<void> expectFits(WidgetTester tester, _Show show) async {
    expect(caught(tester), isEmpty);
    final body = tester.getRect(find.byKey(_page));
    final start = inDeck(
        find.byIcon(show.live ? Icons.stop_rounded : Icons.play_arrow_rounded));
    final record = inDeck(find.byIcon(
        show.recording ? Icons.check_rounded : Icons.fiber_manual_record));
    final pill = show.live ? expectPillOnScreen(tester) : null;
    if (!show.live) expect(find.byKey(_pill), findsNothing);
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
      if (show.live) {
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
        if (pill != null) expect(expectPillOnScreen(tester), pill);
      }
      // ... and scrolls up to the very top of the page.
      final page = position(tester, _page);
      page.jumpTo(page.maxScrollExtent);
      await tester.pump();
      final first = show.live
          ? find.byKey(const Key('liveStage'))
          : find.byKey(_settings);
      expect(tester.getRect(first).top, greaterThanOrEqualTo(body.top));
      expect(tester.getRect(first).top, lessThan(body.bottom));
      if (pill != null) expect(expectPillOnScreen(tester), pill);
    }
    // The lines that come and go with the state are reachable too.
    for (final line in [
      if (show == _Show.stoppedHint) find.text('앱 화면을 연 채로 시작을 눌러 주세요.'),
      if (show == _Show.speaker) find.byKey(const Key('speakerEarphoneTip')),
      if (show == _Show.speaker) find.byKey(const Key('speakerCapNote')),
    ]) {
      await tester.ensureVisible(line);
      await tester.pump();
      // All of it on screen, or (taller than the scroll area) as much of it
      // as there is room for.
      final rect = tester.getRect(line);
      expect(rect.intersect(body).height,
          rect.height < body.height ? rect.height : body.height);
    }
    expect(caught(tester), isEmpty);
  }

  const phones = {
    '360x640': (Size(360, 640), 24.0, 48.0),
    'S23 360x780': (Size(360, 780), 24.0, 48.0),
    'iPhone SE 375x667': (Size(375, 667), 20.0, 0.0),
    'iPhone mini 375x812': (Size(375, 812), 50.0, 34.0),
    '411x914': (Size(411, 914), 24.0, 48.0),
    'iPhone Pro Max 430x932': (Size(430, 932), 59.0, 34.0),
    'split screen 360x420': (Size(360, 420), 24.0, 48.0),
    'narrow 300x500': (Size(300, 500), 24.0, 48.0),
  };
  // 6: Android 16 ignores the portrait lock on sw600dp and up.
  const landscape = {
    'tablet landscape 1280x800': (Size(1280, 800), 24.0, 24.0),
    'foldable landscape 900x700': (Size(900, 700), 24.0, 24.0),
  };
  const scales = [1.0, 1.3, 2.0, 3.1];

  // 1, 6, 7: the round 4 matrix with the states it left out, the landscape
  // windows, and the mic indicator checked in every cell where the mic is live.
  group('home fits', () {
    for (final w in {...phones, ...landscape}.entries) {
      for (final scale in scales) {
        for (final show in _Show.values) {
          // Round 4 has the idle states on the phones.
          if (phones.containsKey(w.key) &&
              (show == _Show.idle || show == _Show.idleSaved)) {
            continue;
          }
          testWidgets('${w.key} at ${scale}x, ${show.name}', (tester) async {
            window(tester, w.value.$1, scale,
                top: w.value.$2, bottom: w.value.$3);
            await pumpHome(tester, show);
            await expectFits(tester, show);
          });
        }
      }
    }
  });

  group('the Stop button stays where it is when the chrome is unpinned', () {
    // 2: unpinned, the chrome was drawn by plan 0 (the system scale without a
    // cap), so at large text the deck grew and Stop jumped when a card came.
    // (Round 6: the plan draws what is above the buttons, not the buttons.)
    // Round 8: the chrome is drawn as it was while pinned, by the plan at the
    // system scale without a cap too: neither the text nor the sliders change
    // as the card comes.
    // Round 10: and it stays pinned. The card takes its height from the
    // settings; where the plan there was has no room for it a smaller one
    // draws the chrome, and Stop is where it was all the same.
    for (final name in ['S23 360x780', 'iPhone SE 375x667']) {
      for (final scale in scales) {
        testWidgets('$name at ${scale}x: a saved take, then dismissed',
            (tester) async {
          final w = phones[name]!;
          window(tester, w.$1, scale, top: w.$2, bottom: w.$3);
          await pumpHome(tester, _Show.live);
          expect(pinned(tester), isTrue);
          final before = tester.getRect(stop());
          final mix = tester.getRect(find.byKey(const Key('pinnedMix')));
          final drawn = textScale(tester, find.byKey(const Key('pinnedMix')));
          // The iPhone SE pins the live chrome at 2.0x as the system asks.
          if (name == 'iPhone SE 375x667' && scale == 2.0) expect(drawn, 2.0);
          final room = tester.getSize(find.byKey(_settings)).height;
          await saveTake(tester);
          expect(pinned(tester), isTrue);
          expect(tester.getRect(stop()), before);
          final now = textScale(tester, find.byKey(const Key('pinnedMix')));
          for (final chrome in ['liveStage', 'savedCard', 'pinnedMix']) {
            expect(textScale(tester, find.byKey(Key(chrome))), now,
                reason: chrome);
          }
          final card = tester.getRect(find.byKey(const Key('savedCard')));
          if (now == drawn) {
            // Room for the card: nothing but the settings gave way.
            expect(card.height, lessThanOrEqualTo(room));
            expect(tester.getRect(find.byKey(const Key('pinnedMix'))), mix);
          } else {
            expect(now, lessThan(drawn));
          }
          final page = tester.getRect(find.byKey(_page));
          expect(card.top, greaterThanOrEqualTo(page.top));
          expect(tester.getRect(find.byKey(const Key('liveStage'))).top,
              greaterThanOrEqualTo(page.top));
          await tester.tap(find.byTooltip('닫기'));
          await tester.pump();
          expect(pinned(tester), isTrue);
          expect(tester.getRect(stop()), before);
          expect(tester.getRect(find.byKey(const Key('pinnedMix'))), mix);
          expect(textScale(tester, find.byKey(const Key('pinnedMix'))), drawn);
          expect(caught(tester), isEmpty);
        });
      }
    }

    testWidgets(
        'chrome that was never pinned is drawn by the most compact plan',
        (tester) async {
      window(tester, const Size(360, 420), 3.1);
      await pumpHome(tester, _Show.live);
      expect(pinned(tester), isFalse);
      for (final chrome in ['liveStage', 'pinnedMix']) {
        expect(textScale(tester, find.byKey(Key(chrome))), 1.0, reason: chrome);
      }
      // The buttons are drawn one way, pinned or not (round 6).
      expect(textScale(tester, inDeck(find.text('끝내기'))), kPinnedTextScaleMax);
      // The settings keep the size the user asked for.
      expect(
          textScale(
              tester,
              find
                  .descendant(
                      of: find.byKey(_settings), matching: find.byType(Text))
                  .first),
          3.1);
      // A card does not change that: no plan pins this chrome without it.
      await saveTake(tester);
      for (final chrome in ['liveStage', 'savedCard', 'pinnedMix']) {
        expect(textScale(tester, find.byKey(Key(chrome))), 1.0, reason: chrome);
      }
    });

    testWidgets('a plan is not carried over to another window', (tester) async {
      window(tester, const Size(430, 932), 3.1, top: 59, bottom: 34);
      await pumpHome(tester, _Show.live);
      expect(pinned(tester), isTrue);
      expect(textScale(tester, find.byKey(const Key('pinnedMix'))), 3.1);
      await resize(tester, const Size(360, 420));
      expect(pinned(tester), isFalse);
      expect(textScale(tester, find.byKey(const Key('pinnedMix'))), 1.0);
      expect(caught(tester), isEmpty);
    });
  });

  group('the settings keep their place', () {
    // 3: laid out unpinned the settings cannot scroll, and their offset was
    // gone for good.
    // Round 10: the card no longer unpins them here (the next test does, with
    // the window). They are shorter while it shows, where they were.
    testWidgets('across a saved take and its dismissal', (tester) async {
      window(tester, const Size(360, 780), 1.0);
      await pumpHome(tester, _Show.live);
      expect(pinned(tester), isTrue);
      position(tester, _settings).jumpTo(150);
      await tester.pump();
      final row = tester.getRect(find.text('고급 설정'));
      await saveTake(tester);
      expect(pinned(tester), isTrue);
      expect(position(tester, _settings).pixels, 150);
      expect(position(tester, _page).pixels, 0);
      await tester.tap(find.byTooltip('닫기'));
      await tester.pump();
      expect(pinned(tester), isTrue);
      expect(position(tester, _settings).pixels, 150);
      expect(tester.getRect(find.text('고급 설정')), row);
    });

    testWidgets('less what the page was scrolled up while unpinned',
        (tester) async {
      window(tester, const Size(360, 780), 1.0);
      await pumpHome(tester, _Show.live);
      position(tester, _settings).jumpTo(150);
      await tester.pump();
      await resize(tester, const Size(360, 420));
      expect(pinned(tester), isFalse);
      expect(position(tester, _page).pixels, 0);
      // The page is reversed: 60 is 60 dp up from the bottom.
      position(tester, _page).jumpTo(60);
      await tester.pump();
      await resize(tester, const Size(360, 780));
      expect(pinned(tester), isTrue);
      expect(position(tester, _settings).pixels, 90);
      expect(position(tester, _page).pixels, 0);
      expect(caught(tester), isEmpty);
    });

    testWidgets('a page that was never pinned maps onto the settings',
        (tester) async {
      window(tester, const Size(360, 420), 1.0);
      await pumpHome(tester, _Show.live);
      expect(pinned(tester), isFalse);
      // At the top of the page: pinned, the settings start at their top too.
      final page = position(tester, _page);
      page.jumpTo(page.maxScrollExtent);
      await tester.pump();
      await resize(tester, const Size(360, 780));
      expect(pinned(tester), isTrue);
      expect(position(tester, _settings).pixels, 0);
    });

    // Every plan that did not fit used to lay the settings out unbounded on the
    // way to the one that did, which reset their offset on each rebuild.
    testWidgets('when a rebuild tries plans that do not fit', (tester) async {
      window(tester, const Size(360, 780), 2.0);
      await pumpHome(tester, _Show.live);
      expect(pinned(tester), isTrue);
      expect(textScale(tester, find.byKey(const Key('pinnedMix'))),
          kPinnedTextScaleMax,
          reason: 'the plan before this one was tried and did not fit');
      position(tester, _settings).jumpTo(120);
      await tester.pump();
      await emit(tester, {'type': 'record', 'recording': true});
      expect(pinned(tester), isTrue);
      expect(position(tester, _settings).pixels, 120);
    });
  });

  group('the settings are the primary scroll view', () {
    // 4: the page took the route's PrimaryScrollController too, so the iOS
    // status-bar tap (scroll to 0) sent the reversed page to its bottom.
    testWidgets('the page has a controller of its own', (tester) async {
      window(tester, const Size(360, 780), 1.0);
      await pumpHome(tester, _Show.live);
      final primary =
          PrimaryScrollController.of(tester.element(find.byKey(_page)));
      expect(primary.positions, [position(tester, _settings)]);
    });

    testWidgets('a status-bar tap scrolls the settings to the top',
        (tester) async {
      window(tester, const Size(375, 812), 1.0, top: 50, bottom: 34);
      await pumpHome(tester, _Show.live);
      expect(pinned(tester), isTrue);
      position(tester, _settings).jumpTo(200);
      await tester.pump();
      tester.simulateStatusBarTap();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(position(tester, _settings).pixels, 0);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    // Round 6: unpinned, the tap scrolls the page, to its top (reversed: its
    // max extent), from wherever it is. Round 7: not during a session (Stop
    // stays within reach), so this is the idle page in a short window.
    for (final from in ['top', 'bottom']) {
      testWidgets(
          'a status-bar tap sends the unpinned page to its top, from the $from',
          (tester) async {
        window(tester, const Size(375, 400), 1.0, top: 20, bottom: 0);
        await pumpHome(tester, _Show.idle);
        expect(pinned(tester), isFalse);
        final page = position(tester, _page);
        expect(page.pixels, 0);
        page.jumpTo(page.maxScrollExtent);
        await tester.pump();
        final top = tester.getRect(find.byKey(_deck));
        if (from == 'bottom') {
          page.jumpTo(0);
          await tester.pump();
        }
        tester.simulateStatusBarTap();
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        expect(page.pixels, page.maxScrollExtent);
        expect(page.pixels, greaterThan(0));
        expect(tester.getRect(find.byKey(_deck)), top);
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
    }
  });

  group('banner re-pick', () {
    int count(String method) => adCalls.where((m) => m == method).length;

    // 5: a resize that picks the size already on screen dropped the banner and
    // asked for a new one.
    testWidgets('the same size keeps the banner that is there', (tester) async {
      window(tester, const Size(360, 640), 1.0);
      await pumpHome(tester);
      expect(tester.getSize(find.byType(AdBanner)), const Size(320, 50));
      expect(count('loadBannerAd'), 1);
      await resize(tester, const Size(400, 640));
      expect(tester.getSize(find.byType(AdBanner)), const Size(320, 50));
      expect(count('loadBannerAd'), 1);
      expect(count('disposeAd'), 0);
    });

    testWidgets('a new size still replaces it', (tester) async {
      window(tester, const Size(360, 640), 1.0);
      await pumpHome(tester);
      expect(count('loadBannerAd'), 1);
      await resize(tester, const Size(300, 640));
      expect(tester.getSize(find.byType(AdBanner)), const Size(300, 50));
      expect(count('loadBannerAd'), 2);
      expect(count('disposeAd'), 1);
    });
  });
}
