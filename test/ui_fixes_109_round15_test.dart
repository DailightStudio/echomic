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

const _deck = Key('controlDeck');
const _pill = Key('micLivePill');

/// Regression tests for `.agent_handoff/ui_fixes_109_round15.md`.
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

  double textScale(WidgetTester tester, Finder of) =>
      MediaQuery.textScalerOf(tester.element(of)).scale(100) / 100;

  Finder deckIcon(IconData a, IconData b) => inDeck(
      find.byWidgetPredicate((w) => w is Icon && (w.icon == a || w.icon == b)));
  Finder startStop() => deckIcon(Icons.play_arrow_rounded, Icons.stop_rounded);

  const card = Key('savedCard');
  const notice = Key('savedCutNotice');

  /// The frames a notice takes to come: the card is laid out, the frame is
  /// done, and the row is given to the notice in the next one.
  Future<void> shown(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// The height of the row: 6 dp and a line of the pill, at most at 1.3x.
  double rowDp(double scale) =>
      6 +
      TextScaler.linear(min(scale, kPinnedTextScaleMax))
          .scale(18)
          .ceilToDouble();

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

  bool rowShown() => find.byKey(notice).evaluate().isNotEmpty;

  /// The captions of a window with no take, from round 13 (4e50180).
  String reference(double scale, int h) {
    final steps = scale == 1.0
        ? const [(300, 'none'), (336, 'names at 1.0x'), (348, 'both at 1.0x')]
        : const [
            (300, 'none'),
            (342, 'names at 1.0x'),
            (354, 'both at 1.0x'),
            (384, 'both at 1.3x'),
          ];
    return steps.lastWhere((s) => s.$1 <= h).$2;
  }

  /// The deck's two buttons, as they are now.
  (Offset, Offset) buttons(WidgetTester tester) =>
      (recordAt(tester), stopAt(tester));

  void lifecycle(WidgetTester tester, List<AppLifecycleState> states) {
    for (final state in states) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  /// A button of the saved card.
  Finder cardButton(IconData icon) => find.descendant(
      of: find.byKey(card), matching: find.widgetWithIcon(IconButton, icon));

  void press(WidgetTester tester, Finder button) =>
      tester.widget<IconButton>(button).onPressed!();

  // 1: Start/Stop and Record never move on a tap of themselves. The hold on
  // the captions is not released by Record, Stop or the next Start.
  group('the buttons do not move on a tap of themselves', () {
    for (final (width, height, scale) in [
      (360.0, 350.0, 1.0),
      (360.0, 360.0, 1.0),
      (320.0, 400.0, 1.3),
      (360.0, 380.0, 1.3),
    ]) {
      testWidgets('${width}x$height at ${scale}x', (tester) async {
        window(tester, Size(width, height), scale);
        await pumpHome(tester);
        await start(tester);
        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        final at = buttons(tester);
        final moves = <String>[];
        Future<void> step(String what) async {
          await shown(tester);
          final now = buttons(tester);
          if (now != at) {
            moves
                .add('$what: record ${now.$1 - at.$1}, stop ${now.$2 - at.$2}');
          }
        }

        // Record: the card goes with the row.
        await emit(tester, {'type': 'record', 'recording': true});
        await step('Record');
        // The end of the take: its own card.
        await emit(tester, {
          'type': 'record',
          'recording': false,
          'reason': 'user',
          'path': '/tmp/b.wav',
          'durationMs': 83000
        });
        await step('end of take');
        // Stop of the session.
        await stop(tester);
        await step('Stop');
        // Start again, and Stop again.
        await start(tester);
        await step('Start');
        await stop(tester);
        await step('Stop again');
        expect(moves, isEmpty);
        expect(caught(tester), isEmpty);
      });
    }

    testWidgets('a take with no file: Record, Stop, Start', (tester) async {
      window(tester, const Size(360, 350), 1.0);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester, reason: kMrFreeCapReason);
      await shown(tester);
      final at = buttons(tester);
      await emit(tester, {'type': 'record', 'recording': true});
      await emit(tester, {'type': 'record', 'recording': false});
      await shown(tester);
      expect(buttons(tester), at);
      await stop(tester);
      await shown(tester);
      expect(buttons(tester), at);
      await start(tester);
      await shown(tester);
      expect(buttons(tester), at);
    });
  });

  // 1: the captions are given back when the card goes by something else: it
  // is closed or shared.
  group('the captions come back when the card is closed', () {
    for (final (height, scale) in [(350.0, 1.0), (360.0, 1.0), (380.0, 1.3)]) {
      for (final live in [false, true]) {
        testWidgets('360x$height at ${scale}x, ${live ? 'live' : 'idle'}',
            (tester) async {
          window(tester, Size(360, height), scale);
          await pumpHome(tester);
          await start(tester);
          final empty = captions(tester);
          await saveTake(tester, reason: kMrFreeCapReason);
          await shown(tester);
          expect(rowShown(), isTrue);
          expect(captions(tester), isNot(empty),
              reason: 'the row took captions');
          // Record, a take of the singer's own, Stop: held through all.
          await emit(tester, {'type': 'record', 'recording': true});
          await saveTake(tester);
          await shown(tester);
          if (!live) await stop(tester);
          await shown(tester);
          expect(captions(tester), isNot(empty));
          press(tester, cardButton(Icons.close_rounded));
          await shown(tester);
          expect(find.byKey(card), findsNothing);
          expect(captions(tester),
              live ? empty : reference(scale, height.round()));
          expect(caught(tester), isEmpty);
        });
      }
    }

    testWidgets('the card is closed while its row is there', (tester) async {
      window(tester, const Size(360, 350), 1.0);
      await pumpHome(tester);
      final empty = captions(tester);
      await start(tester);
      await saveTake(tester, reason: kMrFreeCapReason);
      await shown(tester);
      await stop(tester);
      await shown(tester);
      expect(rowShown(), isTrue);
      expect(captions(tester), isNot(empty));
      press(tester, cardButton(Icons.close_rounded));
      await shown(tester);
      expect(rowShown(), isFalse);
      expect(captions(tester), empty);
    });

    // Round 16: the card is still there after Share, so is the hold (the next
    // Record would move the buttons otherwise); closing it gives them back.
    testWidgets('sharing the card keeps the hold until it is closed',
        (tester) async {
      window(tester, const Size(360, 350), 1.0);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester, reason: kMrFreeCapReason);
      await shown(tester);
      await emit(tester, {'type': 'record', 'recording': true});
      await saveTake(tester);
      await stop(tester);
      await shown(tester);
      expect(captions(tester), isNot(reference(1.0, 350)));
      press(tester, cardButton(Icons.ios_share_rounded));
      await shown(tester);
      expect(captions(tester), isNot(reference(1.0, 350)));
      press(tester, cardButton(Icons.close_rounded));
      await shown(tester);
      expect(captions(tester), reference(1.0, 350));
      await tester.pump(const Duration(seconds: 6));
      caught(tester);
    });
  });

  // 2: the row's bound follows from the sizes: what the captions give up
  // (`_CutRow.given`) is at most twice the row. The deck is as much shorter
  // than that of the same window with no take as the captions gave up.
  testWidgets('the captions give up at most twice the row', (tester) async {
    var rows = 0;
    var most = 0.0;
    for (final scale in [1.0, 1.3, 2.0]) {
      final rowH = rowDp(scale);
      for (var h = 330; h <= 420; h += 6) {
        window(tester, Size(360, h.toDouble()), scale);
        await pumpHome(tester);
        await start(tester);
        final whole = tester.getSize(find.byKey(_deck)).height;
        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        final given = whole - tester.getSize(find.byKey(_deck)).height;
        if (rowShown()) {
          rows++;
          most = max(most, given);
        }
        expect(given, lessThanOrEqualTo(2 * rowH),
            reason: '360x$h at ${scale}x gave up $given, row $rowH');
        expect(given, greaterThanOrEqualTo(0));
        await tester.pumpWidget(const SizedBox());
      }
    }
    expect(rows, greaterThan(10), reason: 'the sweep has rows in it');
    expect(most, greaterThan(0));
  }, timeout: const Timeout(Duration(minutes: 5)));

  // 3: a cut take that arrives while the app is inactive (not paused: a
  // dialog, the shade) is not announced then, and once when it is back.
  testWidgets('a cut while inactive is said once on resume', (tester) async {
    final semantics = tester.ensureSemantics();
    window(tester, const Size(360, 640), 2.0);
    await pumpHome(tester);
    await start(tester);
    lifecycle(tester, [AppLifecycleState.inactive]);
    await endTake(tester, reason: kMrFreeCapReason);
    expect(said, isEmpty, reason: 'announced while inactive');

    lifecycle(tester, [AppLifecycleState.resumed]);
    await shown(tester);
    expect(said, [kMrFreeCapMessage]);

    lifecycle(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    await shown(tester);
    expect(said, [kMrFreeCapMessage], reason: 'once');
    await tester.pump(const Duration(seconds: 15));
    expect(caught(tester), isEmpty);
    semantics.dispose();
  });
}
