import 'dart:async';
import 'dart:math';

import 'package:echomic/ads.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
import 'package:echomic/mr.dart';
import 'package:echomic/premium.dart';
import 'package:echomic/premium_sheet.dart';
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

/// Tests for `.agent_handoff/ui_caption_hold_plan.md` (caption hold removed,
/// cut notice placed by fit). The rules they pin:
/// - The buttons move only when the window, the inset or the text scale
///   changes: no take, tap, notice or timer moves them.
/// - A cut card's notice is drawn above the page where it fits with the
///   captions as they are, else in the captions' own box, covering them.
/// - A tap that started on a button never opens what the deck notice opens.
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
        _importEvents, MockStreamHandler.inline(onListen: (_, __) {}));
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

  const lapse = '체험이 끝나 기본 스타일로 돌아왔어요';
  const noticeKey = Key('savedCutNotice');

  Map<String, Object?> userEnd([int ms = 83000]) => {
        'type': 'record',
        'recording': false,
        'reason': 'user',
        'path': '/tmp/u.wav',
        'durationMs': ms
      };

  /// A failed take that kept its file: a card with a reason.
  Map<String, Object?> errorEnd() => {
        'type': 'record',
        'recording': false,
        'reason': 'error',
        'path': '/tmp/b.wav',
        'durationMs': 83000
      };

  /// A take the free limit cut: its notice leads to Premium.
  Map<String, Object?> capEnd() => {
        'type': 'record',
        'recording': false,
        'reason': kMrFreeCapReason,
        'path': '/tmp/m.wav',
        'durationMs': 83000
      };

  /// The Record button's own circle: what a tap on it can hit.
  Finder recordDisc() =>
      find.ancestor(of: recordIcon(), matching: find.byType(InkWell)).first;

  /// The card's close button, pressed where it is: the card may be scrolled
  /// above the window, and scrolling to it would move the page.
  Future<void> closeCard(WidgetTester tester) async {
    tester
        .widget<IconButton>(find.descendant(
            of: find.byKey(card),
            matching: find.widgetWithIcon(IconButton, Icons.close_rounded)))
        .onPressed!();
    await tester.pump(const Duration(milliseconds: 600));
  }

  /// A session running with a take recording and no card.
  Future<void> recording(WidgetTester tester) async {
    await start(tester);
    await tester.tap(recordIcon());
    await settle(tester);
    await emit(tester, {'type': 'record', 'recording': true});
    await tester.pump(const Duration(seconds: 2));
  }

  /// A session with a cut take, then Record: a take recording, no card.
  Future<void> cutThenRecording(WidgetTester tester) async {
    await start(tester);
    await saveTake(tester, reason: kMrFreeCapReason);
    await shown(tester);
    await emit(tester, {'type': 'record', 'recording': true});
    await shown(tester);
    expect(find.byKey(card), findsNothing);
  }

  /// The lost bar of a Record stop replaced by the Stop tap's own lapse notice.
  Future<DateTime Function()> lapseWait(WidgetTester tester) async {
    final t0 = DateTime(2026, 12, 21, 12);
    var clock = t0;
    Premium.now = () => clock;
    await Premium.grantTrial(Premium.trialLength);
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await cutThenRecording(tester);
    await tester.tap(recordIcon());
    await tester.pump();
    await emit(tester, blipEnd('/tmp/c.wav', 300));
    await shown(tester);
    clock = t0.add(const Duration(minutes: 16));
    await tester.tap(startStop());
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(lapse), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    return () => clock;
  }

  void swipeNotice(WidgetTester tester) => tester
      .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
      .hideCurrentSnackBar(reason: SnackBarClosedReason.swipe);

  /// Where the cut notice is drawn, 360 dp wide, from the plan's section 3.
  /// Null where the plan leaves it open (the row, or no notice once the card's
  /// line is whole).
  String? placeFor(double scale, int h) {
    if (scale == 1.0) {
      if (h <= 331) return 'none';
      if (h <= 334) return 'row';
      if (h <= 370) return 'deck';
      return null;
    }
    if (h <= 340) return 'none';
    if (h <= 382) return 'deck';
    if (h == 383) return 'row';
    if (h <= 413) return 'deck';
    return null;
  }

  String placeNow(WidgetTester tester) {
    final notice = find.byKey(noticeKey);
    if (notice.evaluate().isEmpty) return 'none';
    final deck = tester.getRect(find.byKey(_deck));
    final r = tester.getRect(notice);
    // In the captions' box: under the Start/Stop disc, inside the deck.
    final inside = r.left >= deck.left - 0.5 &&
        r.right <= deck.right + 0.5 &&
        r.top >= tester.getRect(startStop()).bottom - 0.5 &&
        r.bottom <= deck.bottom + 0.5;
    return inside ? 'deck' : 'row';
  }

  /// T1: the tap's own take end brings a cut card (Record).
  testWidgets('T1 own take end brings a cut card: nothing moves',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await recording(tester);
    final at = buttons(tester);
    await tester.tap(recordIcon()); // stop it: the tap
    await tester.pump();
    await emit(tester, errorEnd());
    for (var i = 1; i <= 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      expect(buttons(tester), at, reason: 'moved ${i * 50} ms after the end');
    }
    expect(find.byKey(card), findsOneWidget);
    await tester.pump(const Duration(seconds: 12));
    expect(caught(tester), isEmpty);
  });

  /// T1b: the same through the session's Stop.
  testWidgets('T1b take end brought by the session Stop: nothing moves',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await recording(tester);
    final at = buttons(tester);
    await tester.tap(startStop());
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 50));
    await emit(tester, errorEnd());
    await emit(tester, {'type': 'state', 'running': false});
    for (var i = 1; i <= 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      expect(buttons(tester), at, reason: 'moved ${i * 50} ms after the end');
    }
    await tester.pump(const Duration(seconds: 12));
    expect(caught(tester), isEmpty);
  });

  /// T2: placement sweep.
  for (final scale in [1.0, 1.3]) {
    testWidgets('T2 placement sweep at ${scale}x', (tester) async {
      final bad = <String>[];
      for (var h = 300; h <= 430; h++) {
        window(tester, Size(360, h.toDouble()), scale);
        await tester.pumpWidget(const SizedBox());
        await pumpHome(tester);
        await start(tester);
        final at0 = buttons(tester);
        final caps0 = captions(tester);
        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        final want = placeFor(scale, h);
        final got = placeNow(tester);
        if (buttons(tester) != at0) {
          bad.add('$h: buttons moved ${buttons(tester)} from $at0');
        }
        if (want == null ? got == 'deck' : got != want) {
          bad.add('$h: notice $got, want ${want ?? 'row or none'}');
        }
        if (got == 'deck') {
          final r = tester.getRect(find.byKey(noticeKey));
          if (captions(tester) != 'none') {
            bad.add('$h: notice in the deck, captions ${captions(tester)}');
          }
          if (r.top < tester.getRect(startStop()).bottom - 0.5) {
            bad.add('$h: notice ${r.top} above the Start/Stop disc');
          }
          // Room for a finger between Record's circle and the notice.
          final gap = r.top - tester.getRect(recordDisc()).bottom;
          if (gap < 11.5) bad.add('$h: notice $gap under the Record circle');
        } else if (captions(tester) != caps0) {
          bad.add('$h: captions ${captions(tester)}, want $caps0');
        }
        await closeCard(tester);
        if (buttons(tester) != at0 || captions(tester) != caps0) {
          bad.add('$h: after closing: ${captions(tester)}, want $caps0');
        }
        if (find.byKey(noticeKey).evaluate().isNotEmpty) {
          bad.add('$h: notice stays after the card is closed');
        }
        expect(caught(tester), isEmpty, reason: 'exception at $h');
      }
      expect(bad, isEmpty, reason: bad.join('\n'));
    });
  }

  /// T3: a resume during the lapse notice's wait.
  testWidgets('T3 resume during the wait: captions as without a take',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'echoTone': 0.5});
    await lapseWait(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(milliseconds: 200));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await shown(tester);
    final c = captions(tester);
    swipeNotice(tester);
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
    Premium.reset();
    Premium.now = DateTime.now;
    expect(c, reference(1.0, 350));
  });

  /// T4: a later Start tap after the lapse notice.
  testWidgets('T4 Start tap after the lapse notice: nothing moves',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'echoTone': 0.5});
    await lapseWait(tester);
    await tester.pump(const Duration(milliseconds: 3300));
    final at = buttons(tester);
    await tester.tap(startStop());
    await settle(tester);
    await emit(tester, {'type': 'state', 'running': true});
    var moved = -1;
    for (var i = 1; i <= 40; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (moved < 0 && buttons(tester) != at) moved = i * 50;
    }
    swipeNotice(tester);
    await tester.pump(const Duration(seconds: 12));
    caught(tester);
    Premium.reset();
    Premium.now = DateTime.now;
    expect(moved, -1, reason: 'moved after the Start tap');
  });

  /// T5: one sequence sweep.
  for (final (size, scale) in [
    (const Size(360, 350), 1.0),
    (const Size(320, 400), 1.3),
  ]) {
    for (final kind in ['user', 'error', 'blip']) {
      testWidgets(
          'T5 sequence $kind at ${size.width.toInt()}x'
          '${size.height.toInt()}', (tester) async {
        Map<String, Object?> end() => switch (kind) {
              'user' => userEnd(),
              'error' => errorEnd(),
              _ => blipEnd('/tmp/x.m4a', 300),
            };
        window(tester, size, scale);
        await pumpHome(tester);
        await start(tester);
        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        final at = buttons(tester);
        var worst = 0.0;
        final log = <String>[];

        Future<void> tapThen(
            String what, Finder f, List<Map<String, Object?>> events) async {
          await tester.tap(f);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          for (final e in events) {
            await emit(tester, e);
          }
          for (var i = 0; i < 100; i++) {
            await tester.pump(const Duration(milliseconds: 50));
            final now = buttons(tester);
            final d = max((now.$1 - at.$1).distance, (now.$2 - at.$2).distance);
            if (d > worst) {
              worst = d;
              log.add('$what +${(i + 1) * 50} ms: moved $d');
            }
          }
        }

        final rec = {'type': 'record', 'recording': true};
        final up = {'type': 'state', 'running': true};
        final down = {'type': 'state', 'running': false};
        await tapThen('Record', recordIcon(), [rec]);
        await tapThen('Record', recordIcon(), [end()]);
        await tapThen('Stop', startStop(), [down]);
        await tapThen('Start', startStop(), [up]);
        await tapThen('Record', recordIcon(), [rec]);
        await tapThen('Stop', startStop(), [end(), down]);
        await tester.pump(const Duration(seconds: 12));
        expect(caught(tester), isEmpty);
        expect(worst, 0, reason: log.join('\n'));
      });
    }
  }

  /// T6: a double tap at the lower edge of Record while the first tap's take
  /// end brings the notice. The notice is under the button's circle, never
  /// over it, so neither tap can open what it opens.
  testWidgets('T6 double tap at the lower edge of Record opens nothing',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await recording(tester);
    final disc = tester.getRect(recordDisc());
    final edge = Offset(disc.center.dx, disc.bottom - 1);
    audioCalls.clear();
    await tester.tapAt(edge); // the first tap stops the take
    await settle(tester);
    expect(audioCalls, contains('stopRecording'));
    await emit(tester, capEnd());
    await tester.pump(const Duration(milliseconds: 50));
    expect(placeNow(tester), 'deck', reason: 'the notice is up by now');
    expect(tester.getRect(find.byKey(noticeKey)).top, greaterThan(disc.bottom));
    await tester.tapAt(edge); // the second tap, in the same place
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(PremiumSheet), findsNothing);
    // The notice itself does open it: the check above can fail.
    await tester.tap(find.byKey(noticeKey));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(PremiumSheet), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 12));
    expect(caught(tester), isEmpty);
  });

  /// T7: the place is judged anew once the card has gone: a later cut card in
  /// a window that has grown meanwhile never shows in the deck, not for one
  /// frame.
  testWidgets('T7 no stale deck notice for a later cut card', (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await start(tester);
    await saveTake(tester, reason: kMrFreeCapReason);
    await shown(tester);
    expect(placeNow(tester), 'deck');
    await closeCard(tester);
    window(tester, const Size(360, 700), 1.0);
    await frames(tester);
    final caps = captions(tester);
    expect(caps, isNot('none'));
    // The first frame with the new card: [emit] pumps one.
    await saveTake(tester, reason: kMrFreeCapReason);
    expect(captions(tester), caps);
    await tester.pump(const Duration(seconds: 12));
    expect(caught(tester), isEmpty);
  });

  const reoffer = '노래가 끝났어요. 광고를 보면 15분 동안 프리미엄을 써 볼 수 있어요';

  /// Runs the entrance of a notice just shown; its time on screen starts here.
  Future<void> noticeIn(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
  }

  /// A trial that ends while stopped: the lapse notice.
  Future<void> lapseNotice(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'echoTone': 0.5});
    var clock = DateTime(2026, 12, 21, 12);
    Premium.now = () => clock;
    addTearDown(() => Premium.now = DateTime.now);
    await Premium.grantTrial(Premium.trialLength);
    await pumpHome(tester);
    clock = clock.add(const Duration(minutes: 16));
    Premium.refresh();
    await tester.pump();
    await noticeIn(tester);
  }

  /// The Premium sheet closed mid-song, then the song's end: the re-offer.
  Future<void> reofferNotice(WidgetTester tester) async {
    RewardedUnlock.available.value = true;
    await pumpHome(tester);
    // Through the button: the sheet arms the offer only while the engine runs.
    await tester.tap(startStop());
    await tester.pump();
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 800));
    await tester.tap(find.byTooltip('프리미엄'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byTooltip('닫기'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(startStop());
    await tester.pump();
    await settle(tester);
    await noticeIn(tester);
  }

  // The two notices with a paid action. A SnackBar with an action persists
  // unless told not to, which left their durations dead.
  for (final (name, show, text, action, seconds) in [
    ('lapse', lapseNotice, lapse, '프리미엄', 6),
    ('re-offer', reofferNotice, reoffer, '광고 보고 15분', 8),
  ]) {
    testWidgets('T8 the $name notice closes by itself after ${seconds}s',
        (tester) async {
      await show(tester);
      expect(find.text(text), findsOneWidget);
      await tester.pump(Duration(seconds: seconds - 1));
      expect(find.text(text), findsOneWidget, reason: 'closed early');
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(text), findsNothing);
    });

    testWidgets('T8 the $name action works before the notice closes',
        (tester) async {
      await show(tester);
      await tester.pump(Duration(seconds: seconds - 1));
      expect(find.byType(PremiumSheet), findsNothing);
      await tester.tap(find.widgetWithText(SnackBarAction, action));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(PremiumSheet), findsOneWidget);
      await tester
          .pump(const Duration(seconds: 12)); // the sheet's price lookup
    });
  }

  /// X1: a lost-take notice queued behind the Stop tap's own lapse notice.
  testWidgets('X1 a lost notice queued behind the lapse notice still shows',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'echoTone': 0.5});
    final t0 = DateTime(2026, 12, 21, 12);
    var clock = t0;
    Premium.now = () => clock;
    addTearDown(() => Premium.now = DateTime.now);
    await Premium.grantTrial(Premium.trialLength);
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await cutThenRecording(tester);
    await tester.tap(recordIcon()); // stop take 1
    await tester.pump();
    await emit(tester, blipEnd('/tmp/c.wav', 300));
    await shown(tester);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(recordIcon()); // take 2
    await settle(tester);
    await emit(tester, {'type': 'record', 'recording': true});
    await tester.pump(const Duration(milliseconds: 800));
    final lost = find.text(recordingLostMessage('error'));
    expect(lost, findsOneWidget, reason: 'take 1 notice still up');
    clock = t0.add(const Duration(minutes: 16));
    await tester.tap(startStop()); // Stop while recording: the lapse notice
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 50));
    await emit(tester, blipEnd('/tmp/d.wav', 300)); // take 2 is lost too
    var lapseSeen = false, lostSeen = false;
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(seconds: 1));
      lapseSeen |= find.text(lapse).evaluate().isNotEmpty;
      lostSeen |= lost.evaluate().isNotEmpty;
    }
    expect(lapseSeen, isTrue);
    expect(lostSeen, isTrue, reason: 'the lost-take notice never showed');
    caught(tester);
  });
}
