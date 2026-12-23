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

/// Regression tests for `.agent_handoff/ui_fixes_109_round12.md`.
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

  /// Where the thumb goes: the centres of Start/Stop and of record, on screen.
  ({Offset start, Offset record}) buttons(WidgetTester tester) => (
        start: tester.getCenter(startStop()),
        record: tester.getCenter(
            deckIcon(Icons.fiber_manual_record, Icons.check_rounded)),
      );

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
  const link = Key('savedPremiumLink');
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
    // A notice just come swallows presses for a moment (ui_caption_hold_test).
    await tester.pump(const Duration(milliseconds: 600));
  }

  /// What the home screen has below the pill: the notice's row, and the page.
  Rect area(WidgetTester tester) => tester.getRect(find.byKey(box));

  bool lineWhole(WidgetTester tester, String says) {
    final at = tester.getRect(line(says));
    final a = area(tester);
    return at.top >= a.top - 0.01 && at.bottom <= a.bottom + 0.01;
  }

  Rect disc(WidgetTester tester) =>
      Rect.fromCircle(center: tester.getCenter(startStop()), radius: 42);

  /// Drawn where the singer can see it: whole in the box below the pill.
  bool onScreen(WidgetTester tester, Finder what) {
    final at = tester.getRect(what);
    final a = area(tester);
    return at.top >= a.top - 0.01 && at.bottom <= a.bottom + 0.01;
  }

  /// The mic row itself, the full width of the window.
  Finder pillRow() =>
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_MicLivePill');

  /// What the mic row says besides '마이크 사용 중', whole on screen.
  void expectPillSays(WidgetTester tester, String says, String when) {
    final at =
        find.descendant(of: find.byKey(_pill), matching: find.text(says));
    expect(at, findsOneWidget, reason: when);
    final words = tester.getRect(at);
    final screen = Offset.zero & tester.view.physicalSize;
    expect(screen.contains(words.topLeft), isTrue, reason: when);
    expect(
        screen.contains(words.bottomRight - const Offset(0.01, 0.01)), isTrue,
        reason: when);
    expect(
        find.descendant(
            of: find.byKey(_pill),
            matching: find.textContaining(RegExp('^(마이크 사용 중|녹음 중)\$'))),
        findsOneWidget,
        reason: when);
  }

  /// The pill's own words: hit at its middle, which a shorter line has a gap
  /// at, says nothing about them.
  Finder pillName() =>
      find.descendant(of: find.byKey(_pill), matching: find.text('마이크 사용 중'));

  const shortOf = {
    kMrFreeCapMessage: kMrFreeCapShort,
    kLowSpaceMessage: '공간 부족, 여기까지 저장',
    '오류로 중단됐어요': '오류로 중단됐어요',
  };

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

  String captions(WidgetTester tester) {
    final name = inDeck(find.text('끝내기'));
    final any = name.evaluate().isNotEmpty ? name : inDeck(find.text('시작'));
    if (any.evaluate().isEmpty) return 'none';
    final subs = inDeck(find.text('누르는 동안')).evaluate().isNotEmpty;
    return '${subs ? 'both' : 'names'} at ${textScale(tester, any)}x';
  }

  /// Why the take was cut can be read, whatever the window: on its card where
  /// the line is whole in the box, else in the row above the page or over the
  /// deck's captions, whole on screen; and during a session in the mic row,
  /// which is where a user who scrolled away from the other two reads it.
  /// Returns whether a notice on screen says it.
  bool expectReadable(WidgetTester tester, String says, String when) {
    expect(find.byType(SnackBar), findsNothing, reason: when);
    final a = area(tester);
    final screen = Offset.zero & tester.view.physicalSize;
    final whole = lineWhole(tester, says);
    // Round 13: no row where Stop would not be whole under it (the page, less
    // the row, under 97 dp): the line is on the card, as far as it is.
    final row = 6 +
        TextScaler.linear(min(tester.platformDispatcher.textScaleFactor, 1.3))
            .scale(18)
            .ceilToDouble();
    final live = find.byKey(_pill).evaluate().isNotEmpty;
    final room = a.height - (live ? 0 : row) - row >= 97;
    if (live) expectPillSays(tester, shortOf[says]!, when);
    if (find.byKey(notice).evaluate().isEmpty) {
      // No notice for a cut line only with no room for a row and no captions
      // to draw it over.
      if (!whole) {
        expect(room, isFalse, reason: when);
        expect(captions(tester), 'none', reason: when);
      }
      return false;
    }
    expect(whole, isFalse, reason: when);
    // Over the captions of a page scrolled away: nobody sees it, the mic row
    // is what says it.
    if (!onScreen(tester, find.byKey(notice))) {
      expect(live, isTrue, reason: when);
      return false;
    }
    final inTheDeck = inDeck(find.byKey(notice)).evaluate().isNotEmpty;
    final bar = tester.getRect(find.byKey(notice));
    // Over the captions the words may be short, and then are labelled in full.
    final text = find.descendant(
        of: find.byKey(notice),
        matching: find.byWidgetPredicate(
            (w) => w is Text && (w.semanticsLabel ?? w.data) == says));
    expect(text, findsOneWidget, reason: when);
    if (!inTheDeck) expect(tester.widget<Text>(text).data, says, reason: when);
    expect(textScale(tester, text), lessThanOrEqualTo(kPinnedTextScaleMax),
        reason: when);
    expect(bar.top, greaterThanOrEqualTo(screen.top), reason: when);
    expect(bar.bottom, lessThanOrEqualTo(screen.bottom), reason: when);
    expect(bar.left, greaterThanOrEqualTo(screen.left), reason: when);
    expect(bar.right, lessThanOrEqualTo(screen.right), reason: when);
    final words = tester.getRect(text);
    expect(words.left, greaterThanOrEqualTo(bar.left), reason: when);
    expect(words.right, lessThanOrEqualTo(bar.right), reason: when);
    expect(find.byKey(notice).hitTestable(), findsOneWidget, reason: when);
    if (inTheDeck) {
      // Over the captions, under Stop.
      expect(captions(tester), 'none', reason: when);
      expect(bar.top, greaterThanOrEqualTo(tester.getRect(startStop()).bottom),
          reason: when);
    } else {
      // Under the pill, over the page.
      expect(room, isTrue, reason: when);
      expect(bar.top, a.top, reason: when);
      expect(bar.top,
          greaterThanOrEqualTo(tester.getRect(find.byKey(_pill)).bottom),
          reason: when);
      expect(bar.bottom, tester.getRect(find.byKey(_page)).top, reason: when);
    }
    expect(pillName().hitTestable(), findsOneWidget, reason: when);
    return true;
  }

  /// What the notice must keep clear of, whatever is on screen of it.
  void expectClear(WidgetTester tester, String when) {
    final bar = tester.getRect(find.byKey(notice));
    final things = <String, Finder>{
      'the sliders': inDeck(find.byType(Slider)),
      'the speaker note': find.byKey(const Key('speakerCapNote')),
      'the card': find.byKey(card),
      'the link': find.byKey(link),
      'the buttons of the card': find.descendant(
          of: find.byKey(card), matching: find.byType(IconButton)),
      'Stop': startStop(),
      'the pill': find.byKey(_pill),
      'the deck': find.byKey(_deck),
    };
    // What the page clips away is not drawn, so not under the notice.
    final page = tester.getRect(find.byKey(_page));
    for (final MapEntry(:key, :value) in things.entries) {
      for (var i = 0; i < value.evaluate().length; i++) {
        var other = tester.getRect(value.at(i));
        if (key != 'the pill') other = other.intersect(page);
        if (other.width < 0 || other.height < 0) continue;
        expect(bar.overlaps(other), isFalse,
            reason: '$when: the notice is over $key');
      }
    }
    expect(disc(tester).overlaps(bar), isFalse, reason: '$when: over Stop');
  }

  // 1: the notice was a snackbar whose margin came from where the buttons
  // were when the card came: negative on a page that was scrolled (an assert
  // in SnackBar's padding). A row of the layout has no margin.
  group('a take cut while the page is scrolled', () {
    for (final (size, scale) in [
      (const Size(360, 640), 1.3),
      (const Size(360, 640), 2.0),
      (const Size(360, 640), 3.1),
      (const Size(360, 720), 1.3),
      (const Size(360, 720), 2.0),
      (const Size(360, 720), 3.1),
      (const Size(360, 480), 1.0),
      (const Size(360, 350), 1.0),
      (const Size(360, 400), 1.3),
    ]) {
      final name = '${size.width.round()}x${size.height.round()} at ${scale}x';
      testWidgets(name, (tester) async {
        window(tester, size, scale);
        await pumpHome(tester);
        await start(tester);
        final page = position(tester, _page);
        final most = page.maxScrollExtent;
        // Where the singer may have left it: all the way up, half, a little.
        for (final at in [most, most / 2, 10.0]) {
          if (most == 0) break;
          page.jumpTo(at);
          await tester.pump();
          await saveTake(tester, reason: kMrFreeCapReason);
          await shown(tester);
          expect(caught(tester), isEmpty, reason: '$name at $at');
          expectReadable(tester, kMrFreeCapMessage, '$name at $at');
          // A notice over the captions is inside the deck by design.
          if (find.byKey(notice).evaluate().isNotEmpty &&
              inDeck(find.byKey(notice)).evaluate().isEmpty) {
            expectClear(tester, '$name at $at');
          }
          await saveTake(tester, reason: 'low_space');
          await shown(tester);
          expectReadable(tester, kLowSpaceMessage, '$name at $at');
          expect(caught(tester), isEmpty, reason: '$name at $at');
        }
      });
    }

    testWidgets('a tap on the notice brings the card in', (tester) async {
      window(tester, const Size(360, 640), 2.0);
      await pumpHome(tester);
      await start(tester);
      final page = position(tester, _page);
      expect(page.maxScrollExtent, greaterThan(0));
      page.jumpTo(page.maxScrollExtent);
      await tester.pump();
      await saveTake(tester, reason: 'low_space');
      await shown(tester);
      expect(find.byKey(notice), findsOneWidget);
      await tester.tap(find.byKey(notice));
      await shown(tester);
      await shown(tester);
      expect(find.byKey(notice), findsNothing);
      expect(lineWhole(tester, kLowSpaceMessage), isTrue);
      expect(caught(tester), isEmpty);
    });
  });

  // ui_notice_fixes part 2 item 2: scrolled in a window that draws the notice
  // over the captions, neither it nor the card's line was on screen, so a user
  // could sing on believing it records. The mic row says it.
  group('a cut take is said in the mic row', () {
    const idle = '녹음 버튼을 누를 때만 저장됩니다';
    for (final (size, scale) in [
      (const Size(360, 350), 1.0),
      (const Size(360, 400), 1.3),
      (const Size(360, 325), 1.0),
    ]) {
      final name = '${size.width.round()}x${size.height.round()} at ${scale}x';
      testWidgets(name, (tester) async {
        window(tester, size, scale);
        await pumpHome(tester);
        await start(tester);
        final row = tester.getRect(pillRow());
        final page = position(tester, _page);
        expect(page.maxScrollExtent, greaterThan(0), reason: name);
        void says(String what) {
          expectPillSays(tester, what, name);
          expect(tester.getRect(pillRow()), row, reason: name);
        }

        Future<void> close() async {
          tester
              .widget<IconButton>(find.descendant(
                  of: find.byKey(card),
                  matching: find.ancestor(
                      of: find.byIcon(Icons.close_rounded),
                      matching: find.byType(IconButton))))
              .onPressed!();
          await shown(tester);
          expect(find.byKey(card), findsNothing, reason: name);
        }

        says(idle);
        page.jumpTo(page.maxScrollExtent);
        await tester.pump();
        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        says(kMrFreeCapShort);
        await close();
        says(idle);

        await saveTake(tester, reason: 'low_space');
        await shown(tester);
        says('공간 부족, 여기까지 저장');
        await emit(tester, {'type': 'record', 'recording': true});
        await shown(tester);
        says('이 기기에만 저장됩니다');
        await saveTake(tester);
        await shown(tester);
        says(idle);
        expect(caught(tester), isEmpty, reason: name);
      });
    }
  });

  // 2 and 5: the snackbar lay over the sliders, the speaker note, Stop and the
  // card's link, and its semantics node spanned Stop.
  group('the notice covers nothing and is read once', () {
    for (final (name, size, scale, speaker) in [
      ('360x440 at 1.0x', const Size(360, 440), 1.0, false),
      ('360x500 at 2.0x', const Size(360, 500), 2.0, false),
      ('360x510 at 3.1x on the speaker', const Size(360, 510), 3.1, true),
      ('390x480 at 1.3x on the speaker', const Size(390, 480), 1.3, true),
      ('320x500 at 1.3x on the speaker', const Size(320, 500), 1.3, true),
    ]) {
      testWidgets(name, (tester) async {
        final semantics = tester.ensureSemantics();
        window(tester, size, scale);
        await pumpHome(tester);
        await start(tester);
        if (speaker) await onSpeaker(tester);
        final before = buttons(tester);
        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        expect(expectReadable(tester, kMrFreeCapMessage, name), isTrue);
        expectClear(tester, name);
        expect(buttons(tester), before);
        // The sliders and the buttons are still the thumb's.
        expect(startStop().hitTestable(), findsOneWidget, reason: name);
        for (final slider in inDeck(find.byType(Slider)).evaluate()) {
          expect(find.byWidget(slider.widget).hitTestable(), findsOneWidget,
              reason: name);
        }

        // One node says it, and none spans Stop. (Round 13: read out once as
        // the card comes, by an announcement: no live region says it.)
        expect(tester.getSemantics(find.byKey(notice)),
            isSemantics(label: kMrFreeCapMessage, isButton: true));
        expect(tester.getSemantics(find.byKey(notice)),
            isNot(isSemantics(isLiveRegion: true)));
        expect(tester.getSemantics(line(kMrFreeCapMessage)),
            isNot(isSemantics(isLiveRegion: true)));
        var live = 0;
        void walk(SemanticsNode node) {
          if (node.flagsCollection.isLiveRegion &&
              node.label.contains(kMrFreeCapMessage)) {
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
        expect(live, 0, reason: name);
        Rect global(SemanticsNode node) {
          var rect = node.rect;
          for (SemanticsNode? n = node; n != null; n = n.parent) {
            if (n.transform != null) {
              rect = MatrixUtils.transformRect(n.transform!, rect);
            }
          }
          return rect;
        }

        final spans = global(tester.getSemantics(find.byKey(notice)));
        final stopRect = global(tester.getSemantics(startStop()));
        expect(spans.overlaps(stopRect), isFalse, reason: name);
        expect(caught(tester), isEmpty, reason: name);
        semantics.dispose();
      });
    }
  });

  // 3: the snackbar followed the singer onto the recordings screen, was
  // placed once for a window that then changed, and stayed over the card
  // after Stop.
  group('the notice is part of the layout', () {
    testWidgets('a route pushed over the screen leaves nothing of it',
        (tester) async {
      window(tester, const Size(360, 480), 2.0);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester, reason: kMrFreeCapReason);
      await shown(tester);
      expect(find.byKey(notice), findsOneWidget);
      final navigator = Navigator.of(tester.element(find.byKey(_page)));
      navigator.push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('other screen'))));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('other screen'), findsOneWidget);
      expect(find.byKey(notice), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text(kMrFreeCapMessage), findsNothing);
      navigator.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await shown(tester);
      expect(expectReadable(tester, kMrFreeCapMessage, 'back'), isTrue);
      expect(caught(tester), isEmpty);
    });

    testWidgets('a window that changes sizes it again', (tester) async {
      window(tester, const Size(360, 480), 2.0);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester, reason: kMrFreeCapReason);
      var said = 0, onCard = 0;
      for (final height in [480.0, 900.0, 440.0, 700.0, 465.0, 780.0, 480.0]) {
        await resize(tester, Size(360, height));
        await shown(tester);
        final took = expectReadable(tester, kMrFreeCapMessage, '${height}dp');
        took ? said++ : onCard++;
        if (took) expectClear(tester, '${height}dp');
        expect(caught(tester), isEmpty, reason: '${height}dp');
      }
      expect(said, greaterThan(0));
      expect(onCard, greaterThan(0));
    });

    testWidgets('the text size changing sizes it again', (tester) async {
      window(tester, const Size(360, 500), 1.0);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester, reason: kMrFreeCapReason);
      var said = 0;
      for (final scale in [1.0, 3.1, 1.3, 2.0, 1.0]) {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        await resize(tester, const Size(360, 500));
        await shown(tester);
        if (expectReadable(tester, kMrFreeCapMessage, '${scale}x')) said++;
        expect(caught(tester), isEmpty, reason: '${scale}x');
      }
      expect(said, greaterThan(0));
    });

    testWidgets('Stop leaves it off the card, and closing the card ends it',
        (tester) async {
      var gone = 0;
      for (final (size, scale) in [
        (const Size(360, 400), 1.0),
        (const Size(360, 440), 2.0),
        (const Size(360, 465), 3.1),
        (const Size(390, 780), 1.3),
      ]) {
        final name =
            '${size.width.round()}x${size.height.round()} at ${scale}x';
        window(tester, size, scale);
        await relaunch(tester);
        await start(tester);
        await saveTake(tester, reason: 'low_space');
        await shown(tester);
        if (size.height < 480) {
          expect(find.byKey(notice), findsOneWidget, reason: 'live $name');
        }
        await stop(tester);
        await shown(tester);
        if (expectReadable(tester, kLowSpaceMessage, 'idle $name')) {
          expectClear(tester, 'idle $name');
          // The notice brings the card in to close it.
          await tester.tap(find.byKey(notice));
          await shown(tester);
          await shown(tester);
        } else {
          gone++;
        }
        await tester.tap(find
            .descendant(of: find.byKey(card), matching: find.byTooltip('닫기'))
            .hitTestable());
        await shown(tester);
        expect(find.byKey(notice), findsNothing, reason: name);
        expect(find.byKey(card), findsNothing, reason: name);
        expect(caught(tester), isEmpty, reason: name);
      }
      // Idle the deck is shorter and the line is on the page again.
      expect(gone, greaterThan(0));
    });
  });

  // The way to Premium at the sizes the link is largest: the line where it is
  // whole, else the notice, the same way.
  group('the way to Premium', () {
    for (final scale in [1.3, 3.1]) {
      for (final height in [440.0, 480.0, 560.0, 780.0]) {
        testWidgets('at ${height.round()} dp and ${scale}x', (tester) async {
          final semantics = tester.ensureSemantics();
          window(tester, Size(360, height), scale);
          await pumpHome(tester);
          await start(tester);
          await saveTake(tester, reason: kMrFreeCapReason);
          await shown(tester);
          final name = '${height.round()} dp at ${scale}x';
          if (expectReadable(tester, kMrFreeCapMessage, name)) {
            expectClear(tester, name);
            await tester.tap(find.byKey(notice));
          } else {
            final a = area(tester);
            final target = tester.getRect(find.byKey(link));
            expect(target.height, greaterThanOrEqualTo(48), reason: name);
            expect(target.width, greaterThanOrEqualTo(48), reason: name);
            expect(target.top, greaterThanOrEqualTo(a.top), reason: name);
            expect(target.bottom, lessThanOrEqualTo(a.bottom), reason: name);
            expect(find.byKey(link).hitTestable(), findsOneWidget,
                reason: name);
            final says = tester.getRect(line(kMrFreeCapMessage));
            expect(target.top, lessThanOrEqualTo(says.top), reason: name);
            expect(target.bottom, greaterThanOrEqualTo(says.bottom),
                reason: name);
            await tester.tap(find.byKey(link));
          }
          await tester.pump();
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pump(const Duration(milliseconds: 500));
          expect(find.byKey(const Key('premiumHeadline')), findsOneWidget,
              reason: name);
          expect(caught(tester), isEmpty, reason: name);
          semantics.dispose();
        });
      }
    }
  });

  // 4: under 480 dp the snackbar was dropped (115 of 320 cases said nothing,
  // the line a scroll away), 320x465 at 1.3x among them.
  group('a cut take says why in windows under 480 dp', () {
    const scales = [1.0, 1.15, 1.3, 2.0, 3.1];
    const heights = [360.0, 400.0, 440.0, 465.0, 479.0];
    const takes = [
      (kMrFreeCapReason, kMrFreeCapMessage),
      ('low_space', kLowSpaceMessage),
      ('error', '오류로 중단됐어요'),
    ];
    for (final phone in phones) {
      final (width, top, bottom) = phone;
      testWidgets('${width.round()} wide', (tester) async {
        var said = 0, onCard = 0, cases = 0;
        for (final scale in scales) {
          for (final height in heights) {
            final when = '${width.round()}x${height.round()} at ${scale}x';
            window(tester, Size(width, height), scale,
                top: top, bottom: bottom);
            await relaunch(tester);
            await start(tester);
            for (final (kind, says) in takes) {
              cases++;
              await saveTake(tester, reason: kind);
              await shown(tester);
              expectReadable(tester, says, '$kind, $when') ? said++ : onCard++;
              expect(caught(tester), isEmpty, reason: '$kind, $when');
            }
            await tester.pumpWidget(const SizedBox());
          }
        }
        expect(said + onCard, cases);
        expect(said, greaterThan(0));
      });
    }

    testWidgets('320x465 at 1.3x', (tester) async {
      window(tester, const Size(320, 465), 1.3);
      await pumpHome(tester);
      await start(tester);
      await saveTake(tester, reason: kMrFreeCapReason);
      await shown(tester);
      expect(expectReadable(tester, kMrFreeCapMessage, '320x465'), isTrue);
      expectClear(tester, '320x465');
      expect(caught(tester), isEmpty);
    });
  });

  // The constants of the row: what it takes and what it keeps around the line.
  group('the row of the notice', () {
    for (final scale in [1.0, 1.3, 3.1]) {
      testWidgets('is the pill\'s height and a margin at ${scale}x',
          (tester) async {
        window(tester, const Size(360, 440), scale);
        await pumpHome(tester);
        await start(tester);
        await saveTake(tester, reason: kMrFreeCapReason);
        await shown(tester);
        expect(expectReadable(tester, kMrFreeCapMessage, '$scale'), isTrue);
        final bar = tester.getRect(find.byKey(notice));
        final text = tester.getRect(find.descendant(
            of: find.byKey(notice), matching: find.text(kMrFreeCapMessage)));
        final pill = tester.getRect(find.byKey(_pill));
        final one = TextScaler.linear(min(scale, kPinnedTextScaleMax))
            .scale(18)
            .ceilToDouble();
        // The pill's row has 4 above and 2 under; this one 3 and 3.
        expect(bar.height, one + 6, reason: '$scale');
        expect(text.top - bar.top, greaterThanOrEqualTo(3), reason: '$scale');
        expect(bar.bottom - text.bottom, greaterThanOrEqualTo(3),
            reason: '$scale');
        final icons = find.descendant(
            of: find.byKey(notice), matching: find.byType(Icon));
        expect(icons, findsNWidgets(2));
        expect(tester.getRect(icons.first).left - bar.left, 20,
            reason: '$scale');
        expect(text.left - tester.getRect(icons.first).right, 6,
            reason: '$scale');
        expect(bar.right - tester.getRect(icons.last).right, 12,
            reason: '$scale');
        // The line stands on the pill's left edge.
        expect(pill.left, greaterThanOrEqualTo(bar.left), reason: '$scale');
      });
    }

    // The captions under the buttons give way to the row: with it taken from
    // the page, the Stop disc is still whole above them, in every window.
    testWidgets('keeps Stop whole in every window where the row is taken',
        (tester) async {
      var rowTaken = 0, windows = 0;
      for (final scale in [1.0, 1.3, 2.0, 3.1]) {
        window(tester, const Size(360, 600), scale);
        await pumpHome(tester);
        await start(tester);
        await saveTake(tester, reason: kMrFreeCapReason);
        for (var height = 360.0; height <= 600; height += 3) {
          final when = '360x${height.round()} at ${scale}x';
          tester.view.physicalSize = Size(360, height);
          await tester.pump();
          await shown(tester);
          windows++;
          expectReadable(tester, kMrFreeCapMessage, when);
          if (find.byKey(notice).evaluate().isNotEmpty) {
            rowTaken++;
            final page = tester.getRect(find.byKey(_page));
            expect(disc(tester).top, greaterThanOrEqualTo(page.top),
                reason: when);
            expect(disc(tester).bottom, lessThanOrEqualTo(page.bottom),
                reason: when);
            expect(position(tester, _page).pixels, 0, reason: when);
          }
          expect(caught(tester), isEmpty, reason: when);
        }
      }
      expect(rowTaken, greaterThan(windows ~/ 4));
    });
  });
}
