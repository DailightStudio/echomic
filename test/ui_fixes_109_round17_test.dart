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
// share_plus: a share that went through (no notice comes of it).
const _share = MethodChannel('dev.fluttercommunity.plus/share');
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

/// Regression tests for `.agent_handoff/ui_fixes_109_round17.md`.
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
  var shares = 0;
  // The platform refuses the share: its notice comes (round 20).
  var shareFails = false;
  Future<void> Function()? onStop;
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
    shares = 0;
    shareFails = false;
    onStop = null;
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
    messenger.setMockMethodCallHandler(_share, (call) async {
      if (call.method == 'share') {
        shares++;
        if (shareFails) throw PlatformException(code: 'share_failed');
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
    messenger.setMockMethodCallHandler(_share, null);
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
  const notice = Key('savedCutNotice');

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

  /// Opens the list from the card and comes back.
  Future<void> listAndBack(WidgetTester tester) async {
    press(tester, cardButton(Icons.queue_music_rounded));
    await frames(tester);
    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await frames(tester);
    await shown(tester);
    await frames(tester);
    // Each player of the list listens on a channel of its own, which no mock
    // can name: its missing plugin is thrown, and is not what is tested.
    caught(tester);
  }

  /// How far either button moved over [action].
  Future<double> moved(
      WidgetTester tester, Future<void> Function() action) async {
    final before = buttons(tester);
    await action();
    await shown(tester);
    final after = buttons(tester);
    final d =
        max((after.$1 - before.$1).distance, (after.$2 - before.$2).distance);
    // Float noise of the layout (1e-13 dp at 2.0x) is not a move.
    return d < 1e-6 ? 0 : d;
  }

  const cutWhere = [
    (360.0, 350.0, 1.0),
    (360.0, 360.0, 1.0),
    (320.0, 400.0, 1.3),
    (360.0, 380.0, 1.3),
  ];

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

  // 1: the session's Stop tap ends the take: its end is the tap's, whether
  // native sends it during the stop or from its poll after the reply.
  for (final (w, h, s) in cutWhere) {
    for (final whenEnd in ['afterReply', 'duringStop', 'none']) {
      testWidgets('X session Stop tap, take end $whenEnd ${w}x$h@$s',
          (tester) async {
        window(tester, Size(w, h), s);
        await pumpHome(tester);
        await holdAndRecording(tester);
        final end = blipEnd();
        if (whenEnd == 'duringStop') onStop = () async => sink!.success(end);
        final at = buttons(tester);
        await tester.tap(startStop());
        await settle(tester);
        await tester.pump(const Duration(milliseconds: 10));
        if (whenEnd == 'afterReply') await emit(tester, end);
        await shown(tester);
        expect(buttons(tester), at,
            reason: 'buttons moved after a tap on Stop');
        // The take's end that never came does not hold the captions for good.
        await tester.pump(const Duration(seconds: 12));
        caught(tester);
      });
    }
  }

  testWidgets('X an end later than the guard is not the tap\'s',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await holdAndRecording(tester);
    await tester.tap(startStop());
    await settle(tester);
    await tester.pump(const Duration(seconds: 3));
    await emit(tester, blipEnd());
    await shown(tester);
    // The Stop tap owns its take's end however late the reply is (round 18),
    // and up to 4 s ([_kStopEndBound], round 19) after it: this end, 3 s after
    // the reply, is still the tap's, and the hold waits for a moment that is
    // no tap. An end that never comes stops owning anything after those 4 s
    // (round 19, L3).
    expect(captions(tester), isNot(reference(1.0, 350)));
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
  });

  // 2: a session that ends with no tap of ours gives back a hold with no card;
  // so does the lost-take notice going.
  testWidgets('Y blip by tap, then the session is lost on its own (unplug)',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await holdAndRecording(tester);
    await tester.tap(recordIcon());
    await tester.pump();
    await emit(tester, blipEnd('/tmp/c.wav', 300));
    await shown(tester);
    expect(captions(tester), isNot(reference(1.0, 350)), reason: 'held');
    expect(find.byType(SnackBar), findsOneWidget);
    await emit(tester, {'type': 'state', 'running': false, 'reason': 'unplug'});
    await tester.pump(const Duration(milliseconds: 800));
    expect(captions(tester), reference(1.0, 350),
        reason: 'back at the session end, not 5 s later');
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
  });

  testWidgets('Y a session stopped in the notification gives the hold back',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await holdAndRecording(tester);
    await emit(tester, {'type': 'state', 'running': false, 'reason': 'user'});
    await tester.pump(const Duration(milliseconds: 800));
    await shown(tester);
    expect(captions(tester), reference(1.0, 350));
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
  });

  testWidgets('Y the lost-take notice going gives the hold back',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await holdAndRecording(tester);
    await tester.tap(recordIcon());
    await tester.pump();
    await emit(tester, blipEnd('/tmp/c.wav', 300));
    await shown(tester);
    expect(captions(tester), isNot(reference(1.0, 350)), reason: 'held');
    await tester.pump(const Duration(seconds: 8));
    await shown(tester);
    expect(find.byType(SnackBar), findsNothing);
    expect(captions(tester), reference(1.0, 350));
    caught(tester);
  });

  testWidgets('Y a card keeps its hold through the session ending',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await start(tester);
    await saveTake(tester, reason: kMrFreeCapReason);
    await shown(tester);
    final held = captions(tester);
    await emit(tester, {'type': 'state', 'running': false, 'reason': 'unplug'});
    await tester.pump(const Duration(milliseconds: 800));
    await shown(tester);
    expect(find.byKey(card), findsOneWidget);
    expect(captions(tester), held);
    caught(tester);
  });

  // 3: a resume while a Start is in progress (the permission dialog closed)
  // is a tap's: the next moment that is no tap gives the captions back.
  testWidgets('Z resume while a Start is in progress keeps the hold',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await holdAndRecording(tester);
    await tester.tap(recordIcon());
    await tester.pump();
    await emit(tester, blipEnd('/tmp/c.wav', 300));
    await shown(tester);
    await tester.tap(startStop()); // Stop of the session, idle after it
    await settle(tester);
    await shown(tester);
    final held = captions(tester);
    expect(held, isNot(reference(1.0, 350)));
    final at = buttons(tester);
    startGate = Completer<void>();
    await tester.tap(startStop()); // Start, held at the engine
    await settle(tester);
    lifecycle(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    await tester.pump(const Duration(milliseconds: 100));
    expect(captions(tester), held, reason: 'a Start is a tap');
    expect(buttons(tester), at);
    startGate!.complete();
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(captions(tester), held);
    // Round 18: the Start's own settle window (600 ms) is over.
    await tester.pump(const Duration(seconds: 1));
    lifecycle(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    await shown(tester);
    expect(captions(tester), reference(1.0, 350),
        reason: 'the next resume is no tap');
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
  });

  // The sweep of round 16, with every Stop and Start a tap of the real button
  // and the end of a take that Stop ends sent after the stop has replied.
  // The last one with a share the platform refuses: its notice is waited for.
  for (final (second, failing) in [
    ('user', false),
    ('cut', false),
    ('blip', false),
    ('blip', true),
  ]) {
    testWidgets(
        'sweep (taps): the take buttons never move, second take $second'
        '${failing ? ', share fails' : ''}', (tester) async {
      shareFails = failing;
      final moves = <String>[];
      var most = 0.0;
      var rows = 0;
      var taps = 0;
      var skipped = 0;
      for (final scale in [1.0, 1.3, 2.0]) {
        for (final w in [320.0, 360.0, 393.0, 430.0]) {
          for (var h = 336; h <= 400; h += 8) {
            window(tester, Size(w, h.toDouble()), scale);
            await pumpHome(tester);
            await start(tester);
            await saveTake(tester, reason: kMrFreeCapReason);
            await shown(tester);
            // Off screen (a page that scrolls) the real button cannot be tapped.
            if (startStop().hitTestable().evaluate().isEmpty) {
              skipped++;
              await tester.pumpWidget(const SizedBox());
              continue;
            }
            if (rowShown()) rows++;

            Future<void> tap(String what, Future<void> Function() go) async {
              final d = await moved(tester, go);
              taps++;
              most = max(most, d);
              if (d != 0) moves.add('${w}x$h@$scale $what: $d');
            }

            /// Notices queue (a failed share has one): wait them all out, and
            /// any route (the list) that is still on its way off.
            Future<void> noSnackBar() async {
              for (var i = 0; i < 20; i++) {
                await tester.pump(const Duration(seconds: 2));
                await frames(tester);
                if (find.byType(SnackBar).evaluate().isEmpty &&
                    !tester
                        .state<NavigatorState>(find.byType(Navigator).first)
                        .canPop()) {
                  return;
                }
              }
              fail('notices never went');
            }

            Future<void> shareAndList(String after) async {
              if (find.byKey(card).evaluate().isEmpty) return;
              final d = await moved(tester, () async {
                final share = cardButton(Icons.ios_share_rounded);
                if (share.evaluate().isNotEmpty) {
                  final before = shares;
                  press(tester, share);
                  // The share reads its file before it reaches the platform:
                  // some turns of the real event loop, more under load. Its
                  // failure notice used to come over a later tap; it goes
                  // through now, and the sweep waits for it to arrive.
                  for (var i = 0; i < 200 && shares == before; i++) {
                    await settle(tester);
                  }
                  expect(shares, before + 1,
                      reason: 'the share reached the platform');
                  await settle(tester);
                  if (failing) {
                    // Its notice queues behind the one on screen: wait for it
                    // to be shown, so it never comes over a later tap.
                    final notice = find.text('공유할 수 없습니다.');
                    for (var i = 0; i < 40 && notice.evaluate().isEmpty; i++) {
                      await settle(tester);
                      await tester.pump(const Duration(milliseconds: 500));
                    }
                    expect(notice, findsOneWidget,
                        reason: 'the failed share said so');
                  }
                }
                await shown(tester);
                if (cardButton(Icons.queue_music_rounded)
                    .evaluate()
                    .isNotEmpty) {
                  await listAndBack(tester);
                }
                // The notice lies over Stop at large text: out of the way
                // of the next tap.
                if (failing) await noSnackBar();
              });
              most = max(most, d);
              if (d != 0) {
                moves.add('${w}x$h@$scale share/list after $after: $d');
              }
            }

            /// Record: the real button, then the engine's event.
            Future<void> record() async {
              await tester.tap(recordIcon());
              await tester.pump();
              await emit(tester, {'type': 'record', 'recording': true});
            }

            /// The real Stop button, the end of the take after the reply.
            Future<void> stopTap(Map<String, Object?> end) async {
              final stops = audioCalls.where((c) => c == 'stop').length;
              await tester.tap(startStop());
              // The tap is the engine's call; under load it takes turns of the
              // real event loop to get there.
              for (var i = 0;
                  i < 50 &&
                      audioCalls.where((c) => c == 'stop').length == stops;
                  i++) {
                await settle(tester);
              }
              expect(audioCalls.where((c) => c == 'stop').length, stops + 1,
                  reason: 'the Stop tap reached the engine');
              await settle(tester);
              await tester.pump(const Duration(milliseconds: 10));
              await emit(tester, end);
            }

            /// The real Start button. A lost-take notice lies over it at large
            /// text sizes: it is waited out, and the hold goes with it (a moment
            /// that is no tap, measured by the taps after).
            Future<void> startTap() async {
              await tester.tap(startStop());
              // Start is some twenty calls to the engine, each a turn of the
              // real event loop.
              for (var i = 0;
                  i < 10 && find.byKey(_pill).evaluate().isEmpty;
                  i++) {
                await frames(tester);
              }
              expect(find.byKey(_pill), findsOneWidget,
                  reason: 'Start at ${w}x$h@$scale');
            }

            await shareAndList('cut');
            await tap('Record', record);
            await tap(
                'Stop',
                () => stopTap(second == 'blip'
                    ? blipEnd('/tmp/c.wav', 300)
                    : {
                        'type': 'record',
                        'recording': false,
                        'reason': second == 'cut' ? kMrFreeCapReason : 'user',
                        'path': '/tmp/b.wav',
                        'durationMs': 83000
                      }));
            await shareAndList(second);
            await noSnackBar();
            await tap('Start', startTap);
            await shareAndList('Start');
            await tap('Record2', record);
            // A cut by the engine: not a tap.
            await emit(tester, {
              'type': 'record',
              'recording': false,
              'reason': kMrFreeCapReason,
              'path': '/tmp/d.wav',
              'durationMs': 83000
            });
            await shown(tester);
            await shareAndList('cut2');
            await tap('Record3', record);
            await tap('Stop2', () => stopTap(blipEnd('/tmp/e.wav', 300)));
            await shareAndList('Stop2');
            await noSnackBar();
            await tap('Start2', startTap);
            await tap('Stop3', () async {
              await tester.tap(startStop());
              await settle(tester);
            });
            await shareAndList('Stop3');
            await tester.pump(const Duration(seconds: 12));
            caught(tester);
            await tester.pumpWidget(const SizedBox());
          }
        }
      }
      // ignore: avoid_print
      print(
          'second=$second failing=$failing: rows=$rows taps=$taps skipped=$skipped max move=$most\n'
          '${moves.take(40).join('\n')}');
      expect(rows, greaterThan(10));
      expect(moves, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 30)));
  }
}
