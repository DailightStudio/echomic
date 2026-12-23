import 'dart:async';
import 'dart:math';

import 'package:echomic/ads.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
import 'package:echomic/mr.dart';
import 'package:echomic/premium.dart';
import 'package:echomic/premium_sheet.dart';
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

  /// The Stop tap's own lapse notice, up after the lost bar of a Record stop.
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
    expect(find.text(lapse), findsNothing, reason: 'behind the lost take');
    await tester.pump(const Duration(seconds: 5)); // the lost bar closes
    await shown(tester);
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

  Rect captionBox(WidgetTester tester) => tester.getRect(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_CaptionFit'));

  double pageAt(WidgetTester tester) => tester
      .state<ScrollableState>(find
          .descendant(
              of: find.byKey(const Key('homePage')),
              matching: find.byType(Scrollable))
          .first)
      .position
      .pixels;

  /// The Start/Stop disc ([startStop] is the icon in its middle).
  Rect disc(WidgetTester tester) =>
      Rect.fromCircle(center: stopAt(tester), radius: 42);

  /// The point of the notice nearest to the Start/Stop disc: where a press
  /// aimed at the disc's edge (or just under it) lands.
  Offset aimed(WidgetTester tester) {
    final r = tester.getRect(find.byKey(noticeKey));
    final x = stopAt(tester).dx;
    return Offset(x, placeNow(tester) == 'deck' ? r.top + 1 : r.bottom - 1);
  }

  /// A take ends and its notice comes, one frame after the card.
  Future<void> noticeComes(
      WidgetTester tester, Map<String, Object?> end) async {
    await emit(tester, end);
    await tester.pump();
    expect(find.byKey(noticeKey), findsOneWidget);
  }

  Future<void> expectOpens(WidgetTester tester, bool premium) async {
    await tester.pump(const Duration(milliseconds: 600));
    if (premium) {
      expect(find.byType(PremiumSheet), findsOneWidget);
    } else {
      expect(pageAt(tester), greaterThan(0), reason: 'the card was not shown');
    }
  }

  Future<void> expectNothingOpened(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(PremiumSheet), findsNothing);
    expect(pageAt(tester), 0, reason: 'the page scrolled: Stop left');
  }

  Future<void> done(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 12));
    expect(caught(tester), isEmpty);
  }

  /// T6b: the points of the review: the captions' box just under the Stop disc,
  /// and the row just above it. A press aimed at Stop within 50 ms of the
  /// notice does nothing; the same press later is the notice's.
  for (final (w, h, scale, place) in [
    (360.0, 350.0, 1.3, 'deck'),
    (360.0, 340.0, 1.0, 'deck'),
    (360.0, 360.0, 1.0, 'deck'),
    (360.0, 371.0, 1.0, 'row'),
    (360.0, 375.0, 1.0, 'row'),
    (360.0, 333.0, 1.0, 'row'),
    (360.0, 383.0, 1.3, 'row'),
    (360.0, 414.0, 1.3, 'row'),
  ]) {
    for (final premium in [true, false]) {
      testWidgets(
          'T6b a press as the notice comes: ${w.toInt()}x${h.toInt()} at '
          '${scale}x, ${premium ? 'free limit' : 'error'}', (tester) async {
        window(tester, Size(w, h), scale);
        await pumpHome(tester);
        await recording(tester);
        await noticeComes(tester, premium ? capEnd() : errorEnd());
        expect(placeNow(tester), place);
        await tester.pump(const Duration(milliseconds: 50));
        final at = aimed(tester);
        final d = disc(tester);
        expect(at.dy < d.top ? d.top - at.dy : at.dy - d.bottom, lessThan(12),
            reason: 'the point is by the disc');
        await tester.tapAt(at);
        await settle(tester);
        await expectNothingOpened(tester);
        await tester.tapAt(at); // 650 ms after it came
        await settle(tester);
        await expectOpens(tester, premium);
        await done(tester);
      });
    }
  }

  /// T9: judged by the down, not by the up.
  testWidgets('T9 a press is judged by where in time it went down',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await recording(tester);
    await noticeComes(tester, capEnd());
    await tester.pump(const Duration(milliseconds: 590));
    final held = await tester.startGesture(aimed(tester));
    await tester.pump(const Duration(milliseconds: 200));
    await held.up(); // 790 ms: down too early
    await settle(tester);
    await expectNothingOpened(tester);
    await tester.tapAt(aimed(tester));
    await settle(tester);
    await expectOpens(tester, true);
    await done(tester);
  });

  testWidgets('T9b a press that goes down after 600 ms opens', (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await recording(tester);
    await noticeComes(tester, capEnd());
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tapAt(aimed(tester));
    await settle(tester);
    await expectOpens(tester, true);
    await done(tester);
  });

  testWidgets('T9c a screen reader is never held off', (tester) async {
    final semantics = tester.ensureSemantics();
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await recording(tester);
    await noticeComes(tester, capEnd());
    final node = tester.getSemantics(find.byKey(noticeKey));
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await settle(tester);
    await expectOpens(tester, true);
    semantics.dispose();
    await done(tester);
  });

  testWidgets('T9d new words hold presses off again', (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await start(tester);
    await saveTake(tester, reason: 'low_space');
    await shown(tester);
    await tester.pump(const Duration(seconds: 1));
    // Another take, whole, between two frames: the notice stays where it is and
    // only its words change.
    sink!.success({'type': 'record', 'recording': true});
    await emit(tester, capEnd());
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(aimed(tester));
    await settle(tester);
    await expectNothingOpened(tester);
    await done(tester);
  });

  testWidgets('T9e a new place holds presses off again', (tester) async {
    window(tester, const Size(360, 334), 1.0);
    await pumpHome(tester);
    await start(tester);
    await saveTake(tester, reason: kMrFreeCapReason);
    await shown(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(placeNow(tester), 'row');
    window(tester, const Size(360, 335), 1.0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(placeNow(tester), 'deck');
    await tester.tapAt(aimed(tester));
    await settle(tester);
    await expectNothingOpened(tester);
    await done(tester);
  });

  /// What the last layout took from the top of the page for the row. A
  /// finder cannot tell: it reads the state the frame's end has left.
  double rowTaken(WidgetTester tester) =>
      tester.getRect(find.byKey(const Key('homePage'))).top -
      tester.getRect(find.byKey(const Key('homeBox'))).top;

  /// How much of the Stop disc is above the page: under the row, or cut off.
  double stopCut(WidgetTester tester) => max(0,
      tester.getRect(find.byKey(const Key('homePage'))).top - disc(tester).top);

  /// T10: row or captions is decided in the frame that resizes the window.
  for (final (from, to, scale, row) in [
    (334.0, 335.0, 1.0, false),
    (335.0, 334.0, 1.0, true),
    (383.0, 384.0, 1.3, false),
    (384.0, 383.0, 1.3, true),
  ]) {
    testWidgets('T10 resize ${from.toInt()} to ${to.toInt()} at ${scale}x',
        (tester) async {
      window(tester, Size(360, from), scale);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester, reason: kMrFreeCapReason);
      await shown(tester);
      window(tester, Size(360, to), scale);
      await tester.pump(); // one frame
      expect(rowTaken(tester), row ? greaterThan(0) : 0);
      expect(stopCut(tester), 0);
      expect(caught(tester), isEmpty);
    });
  }

  /// T10b: the window grows and shrinks 1 dp a frame with the notice up.
  for (final width in [320.0, 360.0]) {
    for (final scale in [1.0, 1.3, 2.0]) {
      testWidgets('T10b 1 dp a frame, ${width.toInt()} wide at ${scale}x',
          (tester) async {
        final heights = [
          for (var h = 330; h <= 420; h++) h,
          for (var h = 419; h >= 330; h--) h,
        ];
        final bad = <String>[];
        final none = <((Offset, Offset), double)>[];
        for (final take in [false, true]) {
          window(tester, Size(width, 330), scale);
          await tester.pumpWidget(const SizedBox());
          await pumpHome(tester);
          await start(tester);
          if (take) {
            await saveTake(tester, reason: kMrFreeCapReason);
            await shown(tester);
          }
          for (var i = 0; i < heights.length; i++) {
            window(tester, Size(width, heights[i].toDouble()), scale);
            await tester.pump();
            final when = '${heights[i]} (frame $i)';
            if (!take) {
              none.add((buttons(tester), stopCut(tester)));
              continue;
            }
            if (buttons(tester) != none[i].$1) bad.add('$when: a button moved');
            if (stopCut(tester) > none[i].$2 + 0.01) {
              bad.add('$when: the row is over ${stopCut(tester)} dp of Stop');
            }
          }
        }
        expect(bad, isEmpty, reason: bad.join('\n'));
        expect(caught(tester), isEmpty);
      });
    }
  }

  /// T10c: the page scrolls a few dp a frame with the notice up. The buttons
  /// are where they are with no take, moved by the scroll alone.
  for (final width in [320.0, 360.0]) {
    for (final scale in [1.0, 1.3, 2.0]) {
      testWidgets('T10c scroll, ${width.toInt()} wide at ${scale}x',
          (tester) async {
        final bad = <String>[];
        for (final h in [330, 335, 350, 371, 383, 400, 420]) {
          window(tester, Size(width, h.toDouble()), scale);
          await tester.pumpWidget(const SizedBox());
          await pumpHome(tester);
          await start(tester);
          final at0 = buttons(tester);
          await saveTake(tester, reason: kMrFreeCapReason);
          await shown(tester);
          final page = tester
              .state<ScrollableState>(find
                  .descendant(
                      of: find.byKey(const Key('homePage')),
                      matching: find.byType(Scrollable))
                  .first)
              .position;
          for (var s = 0.0; s <= min(150, page.maxScrollExtent); s += 3) {
            page.jumpTo(s);
            await tester.pump();
            final moved = (
              buttons(tester).$1 - Offset(0, s) - at0.$1,
              buttons(tester).$2 - Offset(0, s) - at0.$2
            );
            if (moved.$1.distance > 0.01 || moved.$2.distance > 0.01) {
              bad.add('$h at $s: $moved');
            }
          }
        }
        expect(bad, isEmpty, reason: bad.join('\n'));
        expect(caught(tester), isEmpty);
      });
    }
  }

  /// T11: over the captions the notice is inside their box, and they are not
  /// painted under it.
  for (final (w, scale) in [(360.0, 1.0), (360.0, 1.3), (320.0, 2.0)]) {
    testWidgets('T11 the deck notice fits the box, ${w.toInt()} at ${scale}x',
        (tester) async {
      window(tester, Size(w, 350), scale);
      await pumpHome(tester);
      await start(tester);
      final fit = find.byWidgetPredicate(
          (widget) => widget.runtimeType.toString() == '_CaptionFit');
      expect(tester.renderObject(fit), isNot(paintsNothing));
      await saveTake(tester, reason: kMrFreeCapReason);
      await shown(tester);
      expect(placeNow(tester), 'deck');
      final box = captionBox(tester);
      final notice = tester.getRect(find.byKey(noticeKey));
      expect(notice.top, greaterThanOrEqualTo(box.top - 0.01));
      expect(notice.bottom, lessThanOrEqualTo(box.bottom + 0.01));
      expect(notice.left, greaterThanOrEqualTo(box.left - 0.01));
      expect(notice.right, lessThanOrEqualTo(box.right + 0.01));
      expect(tester.renderObject(fit), paintsNothing);
      await done(tester);
    });
  }

  Finder noticeText() =>
      find.descendant(of: find.byKey(noticeKey), matching: find.byType(Text));

  /// How large the notice's text is drawn, against its own size.
  double drawnScale(WidgetTester tester) =>
      tester.getRect(noticeText()).height / tester.getSize(noticeText()).height;

  const full = {
    'mr_free_cap': kMrFreeCapMessage,
    'low_space': kLowSpaceMessage,
    'no_space': '저장 공간이 부족해 중단됐어요',
    'cap': '최대 시간에 도달해 저장했어요',
    'error': '오류로 중단됐어요',
  };
  const short = {
    'mr_free_cap': '반주 녹음 무료 60초까지',
    'low_space': '공간 부족, 여기까지 저장',
    'no_space': '저장 공간 부족으로 중단',
    'cap': '최대 시간까지 저장',
  };

  Map<String, Object?> endOf(String why) => switch (why) {
        'no_space' => {...errorEnd(), 'reason': 'no_space'},
        'error' => errorEnd(),
        _ => {...userEnd(), 'reason': why},
      };

  /// T12: the short words over the captions where the full ones would be drawn
  /// under 0.85 of their size; the card and a screen reader keep the full ones.
  for (final why in full.keys) {
    for (final (w, h, scale, place) in [
      (360.0, 350.0, 1.0, 'deck'),
      (600.0, 350.0, 1.0, 'deck'),
      (360.0, 375.0, 1.0, 'row'),
      (280.0, 350.0, 1.0, 'deck'),
      (320.0, 350.0, 1.3, 'deck'),
    ]) {
      testWidgets(
          'T12 the words of $why at ${w.toInt()}x${h.toInt()} at ${scale}x',
          (tester) async {
        final semantics = tester.ensureSemantics();
        window(tester, Size(w, h), scale);
        await pumpHome(tester);
        await start(tester);
        await emit(tester, {'type': 'record', 'recording': true});
        await emit(tester, endOf(why));
        await shown(tester);
        expect(placeNow(tester), place);
        final drawn = tester.widget<Text>(noticeText()).data!;
        // The card keeps the full reason, and so does a screen reader.
        expect(
            find.descendant(
                of: find.byKey(card), matching: find.text(full[why]!)),
            findsOneWidget);
        expect(tester.getSemantics(find.byKey(noticeKey)).label, full[why]);
        if (drawn == full[why]) {
          if (place == 'deck' && short[why] != null) {
            expect(drawnScale(tester), greaterThanOrEqualTo(0.85));
          }
        } else {
          expect(place, 'deck', reason: 'the row keeps the full words');
          expect(drawn, short[why]);
          expect(drawnScale(tester), greaterThanOrEqualTo(0.7));
        }
        if (w == 600) expect(drawn, full[why]);
        if (w <= 360 && place == 'deck' && why == 'mr_free_cap') {
          expect(drawn, short[why], reason: 'the full words are drawn small');
        }
        semantics.dispose();
        await done(tester);
      });
    }
  }

  /// T13: back from the recordings list.
  for (final (size, shownIn) in [
    (const Size(360, 350), 'deck'),
    (const Size(360, 375), 'row'),
  ]) {
    testWidgets(
        'T14 the keyboard reaches only the notice shown, in the $shownIn',
        (tester) async {
      window(tester, size, 1.0);
      await pumpHome(tester);
      await recording(tester);
      await noticeComes(tester, capEnd());
      expect(placeNow(tester), shownIn);
      // The row's instance and the captions' one are both built.
      final all = find.byKey(noticeKey, skipOffstage: false);
      expect(all, findsNWidgets(2));
      var reached = 0;
      for (final e in all.evaluate()) {
        final inside = find.descendant(
            of: find.byElementPredicate((x) => x == e, skipOffstage: false),
            matching: find.byType(Padding, skipOffstage: false),
            skipOffstage: false);
        if (Focus.of(tester.element(inside.first)).canRequestFocus) reached++;
      }
      expect(reached, 1);
      await done(tester);
    });
  }

  testWidgets('T13 back from the list: notice and buttons as they were',
      (tester) async {
    window(tester, const Size(360, 350), 1.0);
    await pumpHome(tester);
    await start(tester);
    await saveTake(tester, reason: kMrFreeCapReason);
    await emit(tester, {'type': 'state', 'running': false});
    await tester.pump(const Duration(milliseconds: 800));
    await shown(tester);
    final at = buttons(tester);
    final was = (placeNow(tester), captions(tester));
    tester
        .widget<IconButton>(find.descendant(
            of: find.byKey(card),
            matching:
                find.widgetWithIcon(IconButton, Icons.queue_music_rounded)))
        .onPressed!();
    await frames(tester);
    expect(find.byKey(noticeKey), findsNothing);
    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await frames(tester);
    await shown(tester);
    expect(find.byKey(card), findsOneWidget);
    expect(buttons(tester), at);
    expect((placeNow(tester), captions(tester)), was);
    // Each player of the list listens on a channel of its own, which no mock
    // can name: its missing plugin is thrown, and is not what is tested.
    caught(tester);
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

  /// X1: a lost-take notice behind the Stop tap's own lapse notice. The lost
  /// take comes first; the lapse notice waits for it
  /// (`.agent_handoff/ui_notice_fixes.md` step 3, item 3).
  testWidgets('X1 a lost notice behind the lapse notice shows at once',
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
    expect(lapseSeen, isTrue, reason: 'it waits behind the lost take');
    expect(lostSeen, isTrue, reason: 'the lost-take notice never showed');
    caught(tester);
  });
}
