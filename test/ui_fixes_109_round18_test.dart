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

const _players = [
  MethodChannel('xyz.luan/audioplayers'),
  MethodChannel('xyz.luan/audioplayers.global'),
];
const _playerEvents = EventChannel('xyz.luan/audioplayers.global/events');

const _deck = Key('controlDeck');
const _pill = Key('micLivePill');

/// Regression tests for `.agent_handoff/ui_fixes_109_round18.md`.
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

  // A: the lost-take notice is closed by the Stop tap itself (a trial that
  // lapsed shows its own notice with hideCurrentSnackBar).
  for (final via in ['stop', 'start', 'control']) {
    testWidgets('A lost bar hidden by the $via tap (trial lapsed)',
        (tester) async {
      final t0 = DateTime(2026, 12, 21, 12);
      var clock = t0;
      Premium.now = () => clock;
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, 'echoTone': 0.5});
      await Premium.grantTrial(Premium.trialLength);
      window(tester, const Size(360, 350), 1.0);
      await pumpHome(tester);
      await holdAndRecording(tester);
      await tester.tap(recordIcon());
      await tester.pump();
      await emit(tester, blipEnd('/tmp/c.wav', 300));
      await shown(tester);
      final held = captions(tester);
      expect(held, reference(1.0, 350), reason: 'no hold');
      expect(find.byType(SnackBar), findsOneWidget);
      if (via == 'start') {
        // Stop first (a tap, no lapse yet), the bar still up.
        await tester.tap(startStop());
        await settle(tester);
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(recordingLostMessage('error')), findsOneWidget);
        expect(captions(tester), held);
      }
      if (via != 'control') clock = t0.add(const Duration(minutes: 16));
      final at = buttons(tester);
      final c0 = captions(tester);
      await tester.tap(startStop());
      final log = <String>[];
      for (var i = 0; i < 20; i++) {
        await settle(tester);
        await tester.pump(const Duration(milliseconds: 50));
        final b = buttons(tester);
        log.add('${(i + 1) * 50}ms caps=${captions(tester)} '
            'rec=${(b.$1 - at.$1).dy.toStringAsFixed(1)} '
            'stop=${(b.$2 - at.$2).dy.toStringAsFixed(1)} '
            'lost=${find.text(recordingLostMessage('error')).evaluate().length}');
      }
      // ignore: avoid_print
      print('A $via: before caps=$c0\n${log.join('\n')}');
      expect(buttons(tester), at, reason: 'buttons moved after a tap on $via');
      await tester.pump(const Duration(seconds: 12));
      caught(tester);
      Premium.reset();
      Premium.now = DateTime.now;
    });
  }

  // B: the native stop takes longer than the 2 s guard (slow close): its end
  // comes right after the reply.
  testWidgets('B slow stop (2.5 s), end right after the reply', (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await holdAndRecording(tester);
    final gate = Completer<void>();
    onStop = () => gate.future;
    final at = buttons(tester);
    await tester.tap(startStop());
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 2500));
    gate.complete();
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 50));
    await emit(tester, blipEnd());
    await shown(tester);
    final b = buttons(tester);
    // ignore: avoid_print
    print('B moved rec=${b.$1 - at.$1} stop=${b.$2 - at.$2}');
    expect(b, at, reason: 'buttons moved ~50 ms after the stop reply');
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
  });

  // The sweep with the lost-take notice up and a trial that lapses at the tap:
  // each take tap (Record, the session's Stop, Start) at 3 widths x 2 scales x
  // 5 heights moves nothing.
  testWidgets('sweep (notice up, trial lapse): the take buttons never move',
      (tester) async {
    final t0 = DateTime(2026, 12, 21, 12);
    final moves = <String>[];
    var most = 0.0;
    var taps = 0;
    var covered = 0;
    for (final scale in [1.0, 1.3]) {
      for (final w in [320.0, 360.0, 430.0]) {
        for (var h = 336; h <= 400; h += 16) {
          for (final kind in ['record', 'stop', 'start']) {
            var clock = t0;
            Premium.now = () => clock;
            SharedPreferences.setMockInitialValues(
                {'guideShown': true, 'echoTone': 0.5});
            await Premium.grantTrial(Premium.trialLength);
            window(tester, Size(w, h.toDouble()), scale);
            await pumpHome(tester);
            final empty = captions(tester);
            await holdAndRecording(tester);
            await tester.tap(recordIcon());
            await tester.pump();
            await emit(tester, blipEnd('/tmp/c.wav', 300));
            await shown(tester);
            // No card is left: the captions are as before the take.
            if (captions(tester) != empty) covered++;
            if (find.byType(SnackBar).evaluate().isEmpty) {
              await tester.pumpWidget(const SizedBox());
              continue;
            }
            if (startStop().hitTestable().evaluate().isEmpty) {
              await tester.pumpWidget(const SizedBox());
              continue;
            }
            if (kind == 'start') {
              await tester.tap(startStop());
              await settle(tester);
              await tester.pump(const Duration(milliseconds: 300));
            }
            clock = t0.add(const Duration(minutes: 16));
            final d = await moved(tester, () async {
              await tester.tap(kind == 'record' ? recordIcon() : startStop());
              await settle(tester);
              if (kind == 'record') {
                await emit(tester, {'type': 'record', 'recording': true});
              }
            });
            taps++;
            most = max(most, d);
            if (d != 0) moves.add('${w}x$h@$scale $kind: $d');
            await tester.pump(const Duration(seconds: 12));
            caught(tester);
            await tester.pumpWidget(const SizedBox());
            Premium.reset();
            Premium.now = DateTime.now;
          }
        }
      }
    }
    Premium.reset();
    Premium.now = DateTime.now;
    // ignore: avoid_print
    print('lapse sweep: taps=$taps covered=$covered max move=$most\n'
        '${moves.take(40).join('\n')}');
    expect(taps, greaterThan(20));
    expect(covered, 0);
    expect(moves, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 30)));
}
