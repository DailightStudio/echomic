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

const _players = [
  MethodChannel('xyz.luan/audioplayers'),
  MethodChannel('xyz.luan/audioplayers.global'),
];
const _playerEvents = EventChannel('xyz.luan/audioplayers.global/events');

const _deck = Key('controlDeck');
const _pill = Key('micLivePill');

/// Regression tests for `.agent_handoff/ui_fixes_109_round21.md` (the
/// reviewer's attack tests of round 20: B1, B2 failed at 74bf59e).
///
/// The rules they pin:
/// - A release is only waited for on a notice that times out by itself. A
///   notice with an action stays until swiped: a debt on it is settled at the
///   end of the tap's window, not when (if ever) the user swipes it.
/// - A lost-take notice that hides the notice a release waits for takes the
///   hold over: the close of the hidden notice is not a moment to settle at
///   (not even a tap's own late take end), the lost-take notice's close is.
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
  Future<void> Function()? onStop;
  // The MR's share-in events (a notice that times out by itself comes of them).
  MockStreamHandlerEventSink? importSink;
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
    onStop = null;
    importSink = null;
    said.clear();
    recordClock = () => mono;
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      audioCalls.add(call.method);
      switch (call.method) {
        case 'stop':
          await onStop?.call();
          return null;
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
    messenger.setMockStreamHandler(_importEvents,
        MockStreamHandler.inline(onListen: (args, events) {
      importSink = events;
    }));
    // The recordings list owns an audioplayers player.
    for (final c in _players) {
      messenger.setMockMethodCallHandler(c, (_) async => null);
    }
    messenger.setMockStreamHandler(
        _playerEvents, MockStreamHandler.inline(onListen: (_, __) {}));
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
    for (final c in _players) {
      messenger.setMockMethodCallHandler(c, null);
    }
    messenger.setMockStreamHandler(_playerEvents, null);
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

  /// The frames a notice takes to come: the card is laid out, the frame is
  /// done, and the row is given to the notice in the next one.
  Future<void> shown(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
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

  Map<String, Object?> blipEnd([String path = '/tmp/x.m4a', int ms = 0]) => {
        'type': 'record',
        'recording': false,
        'reason': 'error',
        'path': path,
        'durationMs': ms
      };

  /// A cut take with its card, then Record: the hold with no card, a take
  /// recording, in a session.
  Future<void> holdAndRecording(WidgetTester tester) async {
    await start(tester);
    await saveTake(tester, reason: kMrFreeCapReason);
    await shown(tester);
    await emit(tester, {'type': 'record', 'recording': true});
    await shown(tester);
    expect(find.byKey(card), findsNothing);
  }

  /// The lost bar replaced by the Stop tap's own lapse notice: owed, waiting
  /// on the (persistent: it has an action) lapse notice.
  Future<DateTime Function()> lapseWait(WidgetTester tester) async {
    final t0 = DateTime(2026, 12, 21, 12);
    var clock = t0;
    Premium.now = () => clock;
    await Premium.grantTrial(Premium.trialLength);
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await holdAndRecording(tester);
    await tester.tap(recordIcon());
    await tester.pump();
    await emit(tester, blipEnd('/tmp/c.wav', 300));
    await shown(tester);
    clock = t0.add(const Duration(minutes: 16));
    await tester.tap(startStop());
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(recordingLostMessage('error')), findsNothing);
    expect(find.text('체험이 끝나 기본 스타일로 돌아왔어요'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    return () => clock;
  }

  const tooLarge = '파일이 너무 커요';
  const lapse = '체험이 끝나 기본 스타일로 돌아왔어요';

  /// The lost bar of a Record stop, hidden inside the next Record tap's window
  /// by a notice that times out by itself (a share-in that failed): owed, and
  /// waiting for that notice. A take is recording, a session is running.
  Future<void> mrNoticeWait(WidgetTester tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await holdAndRecording(tester);
    await tester.tap(recordIcon()); // stop take 1
    await tester.pump();
    await emit(tester, blipEnd('/tmp/c.wav', 300)); // lost bar A
    await shown(tester);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(recordIcon()); // start take 2: a window
    await tester.pump();
    await emit(tester, {'type': 'record', 'recording': true});
    importSink!.success({'type': 'import_error', 'code': 'too_large'});
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(recordingLostMessage('error')), findsNothing);
    expect(find.text(tooLarge), findsOneWidget);
    expect(captions(tester), isNot(reference(1.0, 350)), reason: 'held');
  }

  // B1: the debt waits on the MR's notice. The next Record stop's own late end
  // is lost: its lost bar hides that notice, whose close settled the debt 250
  // ms after the tap's own take end. The new lost bar has the hold now.
  testWidgets('B1 a tap-owned late end settles nothing via the notice it hid',
      (tester) async {
    await mrNoticeWait(tester);
    await tester.pump(const Duration(milliseconds: 700)); // window over
    final at = buttons(tester);
    await tester.tap(recordIcon()); // stop take 2: its end comes late
    await settle(tester);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text(tooLarge), findsOneWidget, reason: 'still up');
    expect(buttons(tester), at, reason: 'held before the end');
    await emit(tester, blipEnd('/tmp/d.wav', 300)); // the tap's own end
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(buttons(tester), at,
          reason: 'moved ${i * 100} ms after the Record stop tap\'s own end');
    }
    expect(find.text(recordingLostMessage('error')), findsOneWidget);
    // The lost bar times out: nothing on screen explains the hold any more.
    await tester.pump(const Duration(seconds: 6));
    await shown(tester);
    expect(captions(tester), reference(1.0, 350), reason: 'hold leaked');
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
  });

  // B1, the same through the lapse notice (the reviewer's attack as it was).
  // Since B2 nothing waits on that notice, so the hold is gone by the time the
  // late end comes; either way nothing moves at the tap's own end.
  testWidgets('B1 lapse notice: a late end moves nothing', (tester) async {
    SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'echoTone': 0.5});
    await lapseWait(tester);
    await tester.tap(startStop()); // start again
    await settle(tester);
    await emit(tester, {'type': 'state', 'running': true});
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(recordIcon());
    await settle(tester);
    await emit(tester, {'type': 'record', 'recording': true});
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(lapse), findsOneWidget);
    final at = buttons(tester);
    await tester.tap(recordIcon()); // stop: its end comes late
    await settle(tester);
    for (var i = 0; i < 25; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(buttons(tester), at, reason: 'moved before the end');
    await emit(tester, blipEnd('/tmp/d.wav', 300)); // the tap's own end
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(buttons(tester), at, reason: 'moved at the tap\'s own end');
    }
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
    Premium.reset();
    Premium.now = DateTime.now;
  });

  // B2: the debt does not wait on a notice that never times out (the lapse
  // notice has an action: it stays until swiped, and the user may never). It
  // waits for the notice's own span (6 s): the captions are back long before
  // the user swipes, and stay so on a resume.
  //
  // The span, not the end of the tap's window (600 ms): round 20 found that a
  // settle there broke the round-18 tests that watch 600-1000 ms after a tap.
  // They encode the invariant (the buttons do not move on account of a tap,
  // the notice that the tap's own lapse put up included), not an incidental
  // time, so the first non-tap moment of a debt on such a notice is when its
  // meant time on screen is up. Every sweep is at max move 0.
  testWidgets('B2 a persistent notice is waited for by its span, not by swipe',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'echoTone': 0.5});
    await lapseWait(tester); // 2.4 s after the tap
    expect(find.text(lapse), findsOneWidget);
    expect(captions(tester), isNot(reference(1.0, 350)), reason: 'not yet');
    await tester.pump(const Duration(seconds: 5)); // past its 6 s
    await shown(tester);
    expect(find.text(lapse), findsOneWidget, reason: 'still up: not swiped');
    expect(captions(tester), reference(1.0, 350),
        reason: 'held for a notice that never times out');
    for (var i = 0; i < 120; i++) {
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
    }
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 1));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await shown(tester);
    expect(find.text(lapse), findsOneWidget, reason: 'never swiped');
    expect(captions(tester), reference(1.0, 350));
    // Drain what is pending (the notice's own timers, the trial's).
    tester
        .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
        .hideCurrentSnackBar(reason: SnackBarClosedReason.swipe);
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
    Premium.reset();
    Premium.now = DateTime.now;
  });

  // B2, the other side: a notice that times out by itself is waited for, and
  // the hold goes when it does (not at the window's end, under it).
  testWidgets('B2 a notice that times out is waited for, then released',
      (tester) async {
    await mrNoticeWait(tester);
    final at = buttons(tester);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text(tooLarge), findsOneWidget);
    expect(buttons(tester), at, reason: 'moved under the notice');
    await tester.pump(const Duration(seconds: 4)); // it times out
    await shown(tester);
    expect(find.text(tooLarge), findsNothing);
    expect(captions(tester), reference(1.0, 350));
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
  });
}
