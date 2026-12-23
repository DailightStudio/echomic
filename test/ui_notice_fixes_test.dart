import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:echomic/ads.dart';
import 'package:echomic/analytics.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
import 'package:echomic/mr.dart';
import 'package:echomic/notice.dart';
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
const _player = MethodChannel('xyz.luan/audioplayers');
const _players = MethodChannel('xyz.luan/audioplayers.global');
const _playerEvents = EventChannel('xyz.luan/audioplayers.global/events');
const _wakelock =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';

const _lapse = '체험이 끝나 기본 스타일로 돌아왔어요';
const _reoffer = '프리미엄을 15분 써 볼 수 있어요';
const _undo = '고급 설정을 기본값으로 되돌렸어요';
const _mic = '설정에서 마이크 권한을 허용해 주세요';
const _music = '설정에서 음악 접근을 허용해 주세요';
const _startFailed = '녹음을 시작하지 못했습니다. 다시 시도해 주세요.';
final _lost = recordingLostMessage('error');

/// Regression tests for `.agent_handoff/ui_notice_fixes.md` part 1: how long a
/// notice is on screen with nothing over it, not only that it is in the tree.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  MockStreamHandlerEventSink? sink;
  MockStreamHandlerEventSink? importSink;
  var micStatus = 1;
  var recordStarts = true;
  var lostDuringStop = false;
  var songs = <String, Object?>{};
  final banners = <int>[]; // ids of the banners asked for
  int? interstitial; // id of the interstitial asked for
  Completer<void>? micGate; // holds the permission answer back

  final ump = MethodChannel('plugins.flutter.io/google_mobile_ads/ump',
      StandardMethodCodec(UserMessagingCodec()));
  final ads = MethodChannel('plugins.flutter.io/google_mobile_ads',
      StandardMethodCodec(AdMessageCodec()));

  void lose() {
    sink!.success({'type': 'record', 'recording': true});
    sink!.success({
      'type': 'record',
      'recording': false,
      'reason': 'error',
      'path': '/tmp/none.wav',
      'durationMs': 300
    });
  }

  setUp(() {
    Ads.resetForTesting();
    micStatus = 1;
    recordStarts = true;
    lostDuringStop = false;
    banners.clear();
    interstitial = null;
    micGate = null;
    songs = {'granted': false, 'permanentlyDenied': true, 'items': []};
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      switch (call.method) {
        case 'routeInfo':
          return <String, Object?>{};
        case 'start':
        case 'mrSupported':
          return true;
        case 'startRecording':
          return recordStarts;
        case 'stop':
          if (lostDuringStop) lose();
          return null;
        case 'mrState':
          return {'state': 0, 'positionMs': 0, 'durationMs': 0};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_import, (call) async {
      if (call.method == 'list') return <Object?>[];
      if (call.method == 'deviceSongs') return songs;
      return null;
    });
    messenger.setMockMethodCallHandler(
        _peaks, (call) async => {'error': 'unreadable'});
    messenger.setMockMethodCallHandler(_permissions, (call) async {
      if (call.method == 'requestPermissions') {
        await micGate?.future;
        return {for (final id in call.arguments as List) id: micStatus};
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
    // The recordings page makes a player of its own.
    for (final channel in [_player, _players]) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        // Each player has an event channel of its own: unanswered, its error
        // lands in whichever test is running by then.
        if (channel == _player && call.method == 'create') {
          final id = (call.arguments as Map)['playerId'];
          messenger.setMockStreamHandler(
              EventChannel('xyz.luan/audioplayers/events/$id'),
              MockStreamHandler.inline(onListen: (args, events) {}));
        }
        return null;
      });
    }
    messenger.setMockStreamHandler(
        _playerEvents, MockStreamHandler.inline(onListen: (args, events) {}));
    // A real banner slot, as on a device: it moves Stop up the screen.
    messenger.setMockMethodCallHandler(ump, (call) async {
      return call.method == 'ConsentInformation#canRequestAds' ? true : null;
    });
    messenger.setMockMethodCallHandler(ads, (call) async {
      switch (call.method) {
        case 'MobileAds#initialize':
          return InitializationStatus({});
        case 'loadBannerAd':
          banners.add((call.arguments as Map)['adId'] as int);
          return null;
        case 'loadInterstitialAd':
          interstitial = (call.arguments as Map)['adId'] as int;
          return null;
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
    MrController.available = false;
    Premium.reset();
    Premium.now = DateTime.now;
    Ads.removed.value = false;
    RewardedUnlock.available.value = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in [
      _audio,
      _import,
      _peaks,
      _permissions,
      _player,
      _players,
      ump,
      ads,
    ]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    messenger.setMockStreamHandler(_playerEvents, null);
    messenger.setMockMessageHandler(_wakelock, null);
    messenger.setMockStreamHandler(_events, null);
    messenger.setMockStreamHandler(_importEvents, null);
  });

  void window(WidgetTester tester, Size size, double textScale) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 48);
    tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 48);
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }

  /// Runs a route or notice transition.
  Future<void> moved(WidgetTester tester) async {
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
  }

  Future<void> pumpHome(WidgetTester tester,
      {Size size = const Size(360, 800), double textScale = 1.0}) async {
    window(tester, size, textScale);
    await tester.pumpWidget(const EchomicApp());
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Finder deckIcon(IconData icon) => find.descendant(
      of: find.byKey(const Key('controlDeck')), matching: find.byIcon(icon));

  Future<void> tapStart(WidgetTester tester) async {
    await tester.tap(deckIcon(Icons.play_arrow_rounded));
    await moved(tester);
  }

  Future<void> tapStop(WidgetTester tester) async {
    await tester.tap(deckIcon(Icons.stop_rounded));
    await moved(tester);
  }

  Future<void> tapRecord(WidgetTester tester) async {
    await tester.tap(deckIcon(Icons.fiber_manual_record));
    await moved(tester);
  }

  /// A lost take, reported by the engine.
  Future<void> loseTake(WidgetTester tester) async {
    lose();
    await settle(tester);
    await settle(tester);
  }

  /// A tuned melody long enough to be scored.
  Future<void> sing(WidgetTester tester) async {
    for (var n = 0; n < 13; n++) {
      for (var f = 0; f < 44; f++) {
        final voiced = f < 40;
        sink!.success({
          'type': 'level',
          'rms': voiced ? 0.2 : 0.0,
          'hz': voiced ? 440 * math.pow(2, (n % 12 - 9) / 12) : 0.0,
        });
      }
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
    await tester.pump();
  }

  Finder sheet() => find.byKey(const Key('pitchScoreSheet'));

  Future<void> closeScore(WidgetTester tester) async {
    await tester.tap(find.text('확인'));
    await moved(tester);
    expect(sheet(), findsNothing);
  }

  /// The seconds, of the next [seconds], in which each of [texts] is on screen
  /// with nothing over it.
  Future<List<double>> seen(WidgetTester tester, List<String> texts,
      {int seconds = 60}) async {
    final n = List.filled(texts.length, 0);
    for (var i = 0; i < seconds * 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      for (var t = 0; t < texts.length; t++) {
        if (find.text(texts[t]).hitTestable().evaluate().isNotEmpty) n[t]++;
      }
    }
    final s = [for (final c in n) c / 10];
    debugPrint('NOTICE ${[
      for (var t = 0; t < texts.length; t++)
        '${texts[t].substring(0, 6)}=${s[t]}'
    ]}');
    return s;
  }

  Matcher about(num seconds) => inInclusiveRange(seconds - 1, seconds + 0.5);

  /// A running trial, which [_end] ends.
  DateTime clock = DateTime(2026, 12, 21, 12);
  Future<void> trial() async {
    SharedPreferences.setMockInitialValues(
        {'guideShown': true, 'echoTone': 0.5});
    clock = DateTime(2026, 12, 21, 12);
    Premium.now = () => clock;
    await Premium.grantTrial(Premium.trialLength);
  }

  void end() => clock = clock.add(const Duration(minutes: 16));

  testWidgets('the lapse notice of a Stop waits for the score sheet',
      (tester) async {
    await trial();
    await pumpHome(tester);
    await tapStart(tester);
    await sing(tester);
    end();
    await tapStop(tester);
    expect(sheet(), findsOneWidget);
    final under = await seen(tester, [_lapse], seconds: 10);
    await closeScore(tester);
    final after = await seen(tester, [_lapse]);
    expect(under.single, 0);
    expect(after.single, about(6));
  });

  testWidgets('a trial ending under the score sheet is said after it',
      (tester) async {
    await trial();
    await pumpHome(tester);
    await tapStart(tester);
    await sing(tester);
    await tapStop(tester);
    end();
    Premium.refresh();
    await tester.pump();
    await seen(tester, [_lapse], seconds: 10);
    await closeScore(tester);
    expect((await seen(tester, [_lapse])).single, about(6));
  });

  for (final during in [true, false]) {
    testWidgets(
        'a take lost ${during ? 'by the Stop' : 'under the score sheet'} '
        'is said after the sheet', (tester) async {
      await pumpHome(tester);
      await tapStart(tester);
      await sing(tester);
      lostDuringStop = during;
      await tapStop(tester);
      expect(sheet(), findsOneWidget);
      if (!during) await loseTake(tester);
      final under = await seen(tester, [_lost], seconds: 10);
      await closeScore(tester);
      final after = await seen(tester, [_lost]);
      expect(under.single, 0);
      expect(after.single, about(5));
    });
  }

  testWidgets('a Stop that loses the take and ends the trial says both',
      (tester) async {
    await trial();
    await pumpHome(tester);
    await tapStart(tester);
    await sing(tester);
    end();
    lostDuringStop = true;
    await tapStop(tester);
    await seen(tester, [_lost, _lapse], seconds: 10);
    await closeScore(tester);
    final first = await seen(tester, [_lost, _lapse], seconds: 3);
    final rest = await seen(tester, [_lost, _lapse]);
    expect(first[0], greaterThan(2), reason: 'the lost take comes first');
    expect(first[0] + rest[0], about(5));
    expect(first[1] + rest[1], about(6));
  });

  /// Opens the advanced section (once) with the reset button on screen. Fixed
  /// pumps: nothing settles while the mic is live.
  Future<void> openAdvanced(WidgetTester tester) async {
    if (find.text('기본값으로 되돌리기').evaluate().isEmpty) {
      await tester.ensureVisible(find.text('고급 설정'));
      await moved(tester);
      await tester.tap(find.text('고급 설정'));
      await moved(tester);
    }
    await tester.ensureVisible(find.text('기본값으로 되돌리기'));
    await moved(tester);
  }

  Future<void> resetAdvanced(WidgetTester tester) async {
    await openAdvanced(tester);
    await tester.tap(find.text('기본값으로 되돌리기'));
    await moved(tester);
  }

  SwitchListTile boost(WidgetTester tester) =>
      tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, '증폭'));

  testWidgets('the undo bar closes by itself after 8 s', (tester) async {
    await pumpHome(tester);
    await resetAdvanced(tester);
    expect((await seen(tester, [_undo])).single, about(8));
  });

  testWidgets(
      'the microphone permission bar closes after 8 s, and a second '
      'one replaces it', (tester) async {
    micStatus = 4;
    await pumpHome(tester);
    await tapStart(tester);
    await tapStart(tester);
    expect((await seen(tester, [_mic])).single, about(8));
  });

  testWidgets('the music permission bar closes after 8 s', (tester) async {
    await pumpHome(tester);
    await tester.ensureVisible(find.text('MR 넣기'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('MR 넣기'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('내 폰 노래'));
    await moved(tester);
    await moved(tester);
    expect((await seen(tester, [_music])).single, about(8));
  });

  testWidgets('a record start that fails is said over the undo bar',
      (tester) async {
    recordStarts = false;
    await pumpHome(tester);
    await tapStart(tester);
    await resetAdvanced(tester);
    await tapRecord(tester);
    final s = await seen(tester, [_startFailed, _undo]);
    expect(s[0], about(3));
    expect(s[1], about(8), reason: 'the undo bar follows');
  });

  testWidgets('a lost take is said over two permission bars', (tester) async {
    micStatus = 4;
    await pumpHome(tester);
    await tapStart(tester);
    await tapStart(tester);
    await loseTake(tester);
    await moved(tester);
    expect((await seen(tester, [_lost])).single, about(5));
  });

  testWidgets('an undo dropped while its bar is queued never shows',
      (tester) async {
    micStatus = 4;
    await pumpHome(tester);
    await tapStart(tester);
    await tapStart(tester);
    await openAdvanced(tester);
    await tester.tap(find.text('기본값으로 되돌리기'));
    await tester.pump(); // the bar before it has not left
    boost(tester).onChanged!(true);
    await tester.pump();
    final error = tester.takeException();
    final s = await seen(tester, [_undo]);
    expect(error, isNull);
    expect(s.single, 0);
    expect(boost(tester).value, isTrue);
  });

  for (final touched in [false, true]) {
    testWidgets(
        'the undo bar does not silence an unread lost take'
        '${touched ? ', and can be dropped behind it' : ''}', (tester) async {
      await pumpHome(tester);
      await openAdvanced(tester);
      await loseTake(tester);
      await moved(tester);
      await resetAdvanced(tester);
      if (touched) {
        boost(tester).onChanged!(true);
        await tester.pump();
      }
      final error = tester.takeException();
      final s = await seen(tester, [_lost, _undo]);
      expect(error, isNull);
      // About a second of it went by while the reset was tapped.
      expect(s[0], greaterThan(3));
      expect(s[1], touched ? 0 : about(8));
    });
  }

  Future<void> openRecordings(WidgetTester tester) async {
    await tester.tap(find.byTooltip('녹음 목록'));
    await moved(tester);
    await moved(tester);
  }

  Future<void> actionOpensSheet(WidgetTester tester, String label) async {
    await openRecordings(tester);
    await tester.tap(find.widgetWithText(SnackBarAction, label));
    await moved(tester);
    expect(find.byType(PremiumSheet), findsOneWidget);
    await tester.pump(const Duration(seconds: 12)); // the price lookup
  }

  testWidgets('the lapse action opens Premium on the recordings page',
      (tester) async {
    await trial();
    await pumpHome(tester);
    end();
    Premium.refresh();
    await moved(tester);
    await actionOpensSheet(tester, '프리미엄');
  });

  testWidgets('the re-offer action opens Premium on the recordings page',
      (tester) async {
    RewardedUnlock.available.value = true;
    await pumpHome(tester);
    await tapStart(tester);
    await tester.tap(find.byTooltip('프리미엄'));
    await moved(tester);
    await tester.tap(find.byTooltip('닫기'));
    await moved(tester);
    await tapStop(tester);
    expect(find.text(_reoffer), findsOneWidget);
    await actionOpensSheet(tester, '광고 보기');
  });

  // How far the re-offer bar reaches up over the Stop button (a disc of 42 dp
  // around its centre), in px, in a 360x350 window.
  for (final scale in [1.0, 1.3, 2.0]) {
    testWidgets('the re-offer bar over Stop at 360x350@$scale', (tester) async {
      RewardedUnlock.available.value = true;
      await pumpHome(tester, size: const Size(360, 350), textScale: scale);
      await tapStart(tester);
      await tester.tap(find.byTooltip('프리미엄'));
      await moved(tester);
      await tester.tap(find.byTooltip('닫기'));
      await moved(tester);
      final stop = deckIcon(Icons.stop_rounded);
      final disc = Rect.fromCircle(center: tester.getCenter(stop), radius: 42);
      await tapStop(tester);
      final bar = tester.getRect(find.byType(SnackBar));
      final px = (disc.bottom - bar.top) * tester.view.devicePixelRatio;
      debugPrint('REOFFER overlap @$scale = ${px.round()} px');
      expect(px, lessThanOrEqualTo(0), reason: 'covers Stop');
    });
  }

  // The rank lives in the helper: these hold for every call site.
  Future<ScaffoldMessengerState> bare(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorObservers: [noticeRoutes], home: const Scaffold()));
    return tester.state(find.byType(ScaffoldMessenger));
  }

  for (final urgent in [Notice.lostTake, Notice.recordFailed]) {
    for (final other in [Notice.message, Notice.choice, Notice.lapse]) {
      testWidgets('a ${other.name} waits behind an unread ${urgent.name}',
          (tester) async {
        final messenger = await bare(tester);
        showNotice(messenger, urgent, const Text('urgent notice'));
        await moved(tester);
        showNotice(messenger, other, const Text('other notice'));
        final s = await seen(tester, ['urgent notice', 'other notice']);
        // Half a second of the first went by before the other came.
        expect(s[0], about(urgent.duration.inSeconds));
        expect(s[1], about(other.duration.inSeconds));
      });
    }

    testWidgets('a lapse on screen comes back after a ${urgent.name}',
        (tester) async {
      final messenger = await bare(tester);
      showNotice(messenger, Notice.lapse, const Text('other notice'));
      await moved(tester);
      showNotice(messenger, urgent, const Text('urgent notice'));
      await moved(tester); // the lapse has left
      final s = await seen(tester, ['urgent notice', 'other notice']);
      expect(s[0], about(urgent.duration.inSeconds));
      expect(s[1], about(Notice.lapse.duration.inSeconds));
    });
  }

  testWidgets('a lapse waiting behind a lost take survives a later message',
      (tester) async {
    final messenger = await bare(tester);
    showNotice(messenger, Notice.lapse, const Text('lapse notice'));
    await moved(tester);
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    await moved(tester);
    showNotice(messenger, Notice.message, const Text('later notice'));
    final s = await seen(tester, ['urgent notice', 'lapse notice', 'later notice']);
    expect(s[0], about(Notice.lostTake.duration.inSeconds));
    expect(s[1], about(Notice.lapse.duration.inSeconds));
    expect(s[2], about(Notice.message.duration.inSeconds));
  });

  testWidgets('a lapse waiting behind a lost take can be taken back',
      (tester) async {
    final messenger = await bare(tester);
    final back =
        showNotice(messenger, Notice.lapse, const Text('lapse notice'));
    await moved(tester);
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    await moved(tester);
    showNotice(messenger, Notice.message, const Text('later notice'));
    back();
    final s = await seen(tester, ['urgent notice', 'lapse notice', 'later notice']);
    expect(s[0], about(Notice.lostTake.duration.inSeconds));
    expect(s[1], 0);
    expect(s[2], about(Notice.message.duration.inSeconds));
  });

  testWidgets('a stop that throws after the engine stopped holds no notice',
      (tester) async {
    await pumpHome(tester);
    await tapStart(tester);
    addTearDown(() => Analytics.logTap = null);
    Analytics.logTap = (name, _) {
      if (name == 'echo_stop') throw StateError('analytics');
    };
    await tapStop(tester);
    await loseTake(tester);
    final s = await seen(tester, [_lost]);
    expect(s[0], about(Notice.lostTake.duration.inSeconds));
  });

  testWidgets('a take lost just after the lapse notice is said before it',
      (tester) async {
    await trial();
    await pumpHome(tester);
    await tapStart(tester);
    end();
    await tapStop(tester);
    expect(find.text(_lapse), findsOneWidget);
    await loseTake(tester);
    await moved(tester);
    final first = await seen(tester, [_lost, _lapse], seconds: 3);
    final rest = await seen(tester, [_lost, _lapse]);
    expect(first[0], greaterThan(2), reason: 'the lost take comes first');
    expect(first[0] + rest[0], about(5));
    expect(rest[1], about(6));
  });

  testWidgets('a permission bar does not replace an unread lost take',
      (tester) async {
    await pumpHome(tester);
    await loseTake(tester);
    await moved(tester);
    micStatus = 4;
    await tapStart(tester);
    final s = await seen(tester, [_lost, _mic]);
    expect(s[0], greaterThan(3));
    expect(s[1], about(8));
  });

  // Step 4: a notice that waited is put up only if it is still true.
  Future<void> closeSheet(WidgetTester tester) async {
    await tester.tap(find.byTooltip('닫기'));
    await moved(tester);
  }

  Future<void> openPremium(WidgetTester tester) async {
    await tester.tap(find.byTooltip('프리미엄'));
    await moved(tester);
  }

  /// A session whose Premium sheet was closed mid-song: its end offers the ad.
  Future<void> sessionWithReoffer(WidgetTester tester) async {
    await tapStart(tester);
    await openPremium(tester);
    await closeSheet(tester);
  }

  testWidgets('a re-offer waiting behind a lost take stays out of a session',
      (tester) async {
    RewardedUnlock.available.value = true;
    await pumpHome(tester);
    await sessionWithReoffer(tester);
    lostDuringStop = true;
    await tapStop(tester);
    lostDuringStop = false;
    expect(find.text(_lost), findsOneWidget);
    await tapStart(tester);
    expect((await seen(tester, [_reoffer], seconds: 15)).single, 0);
    await tapStop(tester);
    expect((await seen(tester, [_reoffer])).single, about(8),
        reason: 'never shown: offered at the next end');
  });

  testWidgets('a re-offer on screen is taken back by Start', (tester) async {
    RewardedUnlock.available.value = true;
    await pumpHome(tester);
    await sessionWithReoffer(tester);
    await tapStop(tester);
    expect(find.text(_reoffer), findsOneWidget);
    await tapStart(tester);
    expect((await seen(tester, [_reoffer])).single, 0);
    await tapStop(tester);
    expect((await seen(tester, [_reoffer])).single, 0, reason: 'once a trial');
  });

  testWidgets('a waiting lapse is not said once a new trial runs',
      (tester) async {
    await trial();
    await pumpHome(tester);
    await loseTake(tester);
    await moved(tester);
    end();
    Premium.refresh();
    await tester.pump();
    await Premium.grantTrial(Premium.trialLength);
    await moved(tester);
    expect((await seen(tester, [_lapse])).single, 0);
    Premium.reset(); // its expiry timer
  });

  testWidgets('a waiting permission bar is not said once a session runs',
      (tester) async {
    micStatus = 4;
    await pumpHome(tester);
    await loseTake(tester);
    await moved(tester);
    await tapStart(tester);
    micStatus = 1;
    await tapStart(tester);
    expect(deckIcon(Icons.stop_rounded), findsOneWidget);
    expect((await seen(tester, [_mic])).single, 0);
  });

  testWidgets('a waiting music permission bar is not said once songs came',
      (tester) async {
    await pumpHome(tester);
    Future<void> deviceSongs() async {
      await tester.ensureVisible(find.text('MR 넣기'));
      await moved(tester);
      await tester.tap(find.text('MR 넣기'));
      await moved(tester);
      await tester.tap(find.text('내 폰 노래'));
      await moved(tester);
      await moved(tester);
    }

    await loseTake(tester);
    await moved(tester);
    await deviceSongs();
    songs = {
      'granted': true,
      'items': [
        {'id': 1, 'title': 'song', 'durationMs': 60000, 'bytes': 1000}
      ]
    };
    await deviceSongs();
    expect(find.text('song'), findsOneWidget);
    Navigator.of(tester.element(find.text('song'))).pop();
    await moved(tester);
    expect((await seen(tester, [_music])).single, 0);
  });

  // Step 4: under a sheet or a dialog a bar cannot be seen, so it waits.
  for (final before in [false, true]) {
    testWidgets(
        'a lost take ${before ? 'on screen when a sheet opens' : 'under a sheet'} '
        'is said after it', (tester) async {
      await pumpHome(tester);
      if (before) {
        await loseTake(tester);
        await moved(tester);
      }
      await openPremium(tester);
      if (!before) await loseTake(tester);
      final under = await seen(tester, [_lost], seconds: 15);
      await closeSheet(tester);
      final after = await seen(tester, [_lost]);
      expect(under.single, 0);
      expect(after.single, about(5));
    });
  }

  testWidgets('a lapse on screen when a sheet opens comes back after it',
      (tester) async {
    await trial();
    await pumpHome(tester);
    end();
    Premium.refresh();
    await moved(tester);
    expect(find.text(_lapse), findsOneWidget);
    await openPremium(tester);
    await seen(tester, [_lapse], seconds: 15);
    await closeSheet(tester);
    expect((await seen(tester, [_lapse])).single, about(6));
  });

  testWidgets('a lapse whose own action opened the sheet is not said again',
      (tester) async {
    await trial();
    await pumpHome(tester);
    end();
    Premium.refresh();
    await moved(tester);
    await tester.tap(find.widgetWithText(SnackBarAction, '프리미엄'));
    await moved(tester);
    expect(find.byType(PremiumSheet), findsOneWidget);
    await seen(tester, [_lapse], seconds: 15);
    await closeSheet(tester);
    expect((await seen(tester, [_lapse])).single, 0);
  });

  testWidgets('a plain bar on screen when a sheet opens just ends',
      (tester) async {
    micStatus = 4;
    await pumpHome(tester);
    await tapStart(tester);
    expect(find.text(_mic), findsOneWidget);
    await openPremium(tester);
    await closeSheet(tester);
    expect((await seen(tester, [_mic])).single, 0);
    await tester.pump(const Duration(seconds: 12)); // the price lookup
  });

  testWidgets('an undo waiting behind a lost take survives a later bar',
      (tester) async {
    micStatus = 4;
    await pumpHome(tester);
    await openAdvanced(tester);
    await loseTake(tester);
    await moved(tester);
    await resetAdvanced(tester);
    await tapStart(tester);
    final s = await seen(tester, [_lost, _undo, _mic]);
    expect(s[0], greaterThan(2));
    expect(s[1], about(8), reason: 'the reset can still be undone');
    expect(s[2], about(8));
  });

  // Step 4: no bar covers the main button on a phone, at any text size.
  for (final size in const [Size(360, 640), Size(360, 800), Size(411, 891)]) {
    for (final scale in [2.0, 3.0]) {
      for (final bar in ['re-offer', 'permission', 'record failed']) {
        testWidgets(
            'the $bar bar clears the main button at '
            '${size.width.round()}x${size.height.round()}@$scale',
            (tester) async {
          RewardedUnlock.available.value = true;
          if (bar == 'permission') micStatus = 4;
          if (bar == 'record failed') recordStarts = false;
          await pumpHome(tester, size: size, textScale: scale);
          if (bar == 're-offer') {
            await sessionWithReoffer(tester);
            await tapStop(tester);
          } else {
            await tapStart(tester);
          }
          if (bar == 'record failed') await tapRecord(tester);
          final button = deckIcon(bar == 'record failed'
              ? Icons.stop_rounded
              : Icons.play_arrow_rounded);
          final disc =
              Rect.fromCircle(center: tester.getCenter(button), radius: 42);
          final px = disc.bottom - tester.getRect(find.byType(SnackBar)).top;
          debugPrint('BAR $bar ${size.width.round()}x${size.height.round()}'
              '@$scale overlap = ${px.round()}');
          expect(px, lessThanOrEqualTo(0), reason: 'covers the main button');
          await tester.pump(const Duration(seconds: 12));
        });
      }
    }
  }

  testWidgets('a taken-back lapse stays gone when an urgent notice follows',
      (tester) async {
    final messenger = await bare(tester);
    final back =
        showNotice(messenger, Notice.lapse, const Text('lapse notice'));
    await moved(tester);
    back();
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    // No more than its way out.
    expect((await seen(tester, ['lapse notice'])).single, lessThan(0.5));
  });

  testWidgets('a kept notice comes before the plain one that waits',
      (tester) async {
    final messenger = await bare(tester);
    showNotice(messenger, Notice.lapse, const Text('lapse notice'));
    await moved(tester);
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    await moved(tester);
    showNotice(messenger, Notice.message, const Text('later notice'));
    final s = await seen(tester, ['lapse notice', 'later notice'], seconds: 7);
    expect(s[0], greaterThan(1));
    expect(s[1], 0, reason: 'the lapse comes first');
  });

  testWidgets('a new plain notice drops the one still waiting', (tester) async {
    final messenger = await bare(tester);
    showNotice(messenger, Notice.lapse, const Text('lapse notice'));
    await moved(tester);
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    await moved(tester);
    showNotice(messenger, Notice.message, const Text('first notice'));
    await seen(tester, ['urgent notice'], seconds: 6); // the lapse is up
    showNotice(messenger, Notice.message, const Text('second notice'));
    final s = await seen(tester, ['first notice', 'second notice']);
    expect(s[0], 0);
    expect(s[1], about(4));
  });

  Future<void> dialog(WidgetTester tester) async {
    showDialog<void>(
        context: tester.element(find.byType(Scaffold)),
        builder: (_) => const AlertDialog(title: Text('dialog')));
    await moved(tester);
  }

  Future<void> closeDialog(WidgetTester tester) async {
    Navigator.of(tester.element(find.text('dialog'))).pop();
    await moved(tester);
  }

  testWidgets('bars wait under a dialog and come in their rank', (tester) async {
    final messenger = await bare(tester);
    await dialog(tester);
    showNotice(messenger, Notice.message, const Text('plain notice'));
    showNotice(messenger, Notice.undo, const Text('undo notice'));
    showNotice(messenger, Notice.lapse, const Text('lapse notice'));
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    const all = [
      'urgent notice',
      'lapse notice',
      'undo notice',
      'plain notice'
    ];
    expect(await seen(tester, all, seconds: 20), [0, 0, 0, 0]);
    await closeDialog(tester);
    final order = <String>[];
    for (var i = 0; i < 300; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      order.addAll(all.where((t) =>
          !order.contains(t) && find.text(t).evaluate().isNotEmpty));
    }
    expect(order, all);
  });

  testWidgets('a newer undo replaces the waiting one', (tester) async {
    final messenger = await bare(tester);
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    await moved(tester);
    showNotice(messenger, Notice.undo, const Text('first undo'));
    showNotice(messenger, Notice.undo, const Text('second undo'));
    final s = await seen(tester, ['first undo', 'second undo']);
    expect(s[0], 0);
    expect(s[1], about(8));
  });

  testWidgets('an untrue notice neither shows nor replaces', (tester) async {
    final messenger = await bare(tester);
    var unshown = 0;
    showNotice(messenger, Notice.message, const Text('first notice'));
    await moved(tester);
    showNotice(messenger, Notice.choice, const Text('untrue notice'),
        valid: () => false, unshown: () => unshown++);
    final s = await seen(tester, ['first notice', 'untrue notice']);
    expect(s[0], about(4));
    expect(s[1], 0);
    expect(unshown, 1);
  });

  testWidgets('the next one follows a waiting notice that is no longer true',
      (tester) async {
    final messenger = await bare(tester);
    var true_ = true;
    var unshown = 0;
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    await moved(tester);
    showNotice(messenger, Notice.lapse, const Text('stale notice'),
        valid: () => true_, unshown: () => unshown++);
    showNotice(messenger, Notice.message, const Text('next notice'));
    true_ = false;
    final s = await seen(tester, ['stale notice', 'next notice']);
    expect(s[0], 0);
    expect(s[1], about(4));
    expect(unshown, 1);
  });

  testWidgets('a bar that was on screen is not told back as unshown',
      (tester) async {
    final messenger = await bare(tester);
    var unshown = 0;
    final back = showNotice(messenger, Notice.choice, const Text('offer'),
        unshown: () => unshown++);
    await moved(tester);
    back();
    await moved(tester);
    expect(unshown, 0);
  });

  testWidgets('a messenger of the sheet itself is not held', (tester) async {
    await bare(tester);
    final inner = GlobalKey<ScaffoldMessengerState>();
    showModalBottomSheet<void>(
        context: tester.element(find.byType(Scaffold)),
        builder: (_) => ScaffoldMessenger(
            key: inner, child: const Scaffold(body: SizedBox.expand())));
    await moved(tester);
    showNotice(inner.currentState!, Notice.message, const Text('inner notice'));
    await moved(tester);
    expect(find.text('inner notice').hitTestable(), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
  });

  test('an MR message that says to wait does not outlive the wait', () {
    final mr = MrController()..recording = true;
    addTearDown(mr.dispose);
    const afterTake = 'MR을 목록에 담았어요. 녹음이 끝나면 불러올 수 있어요';
    const later = 'MR을 목록에 담았어요. 지금 하는 일이 끝나면 불러올 수 있어요';
    expect([mr.stillTrue(afterTake), mr.stillTrue(later)], [true, true]);
    mr.recording = false;
    expect([mr.stillTrue(afterTake), mr.stillTrue(later)], [false, false]);
    expect(mr.stillTrue('MR을 불러왔어요'), isTrue);
  });

  // Step 5.
  testWidgets('a re-offer dropped for an entitled user is not given back',
      (tester) async {
    RewardedUnlock.available.value = true;
    await pumpHome(tester);
    await sessionWithReoffer(tester);
    // Up before the Stop: the offer is held from the start, never on screen.
    await loseTake(tester);
    await moved(tester);
    await tapStop(tester);
    await Premium.grantTrial(Premium.trialLength);
    await moved(tester);
    expect((await seen(tester, [_reoffer])).single, 0);
    Premium.reset(); // the trial is over
    await tapStart(tester);
    await tapStop(tester);
    expect((await seen(tester, [_reoffer])).single, 0, reason: 'not asked for');
  });

  testWidgets('a plain bar does not go ahead of a waiting undo', (tester) async {
    final messenger = await bare(tester);
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    await moved(tester);
    showNotice(messenger, Notice.lapse, const Text('lapse notice'));
    showNotice(messenger, Notice.undo, const Text('undo notice'));
    const all = ['lapse notice', 'undo notice', 'plain notice'];
    await seen(tester, ['urgent notice'], seconds: 6); // the lapse is up
    showNotice(messenger, Notice.message, const Text('plain notice'));
    final order = <String>[];
    final s = List.filled(all.length, 0);
    for (var i = 0; i < 300; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      for (var t = 0; t < all.length; t++) {
        if (find.text(all[t]).hitTestable().evaluate().isEmpty) continue;
        s[t]++;
        if (!order.contains(all[t])) order.add(all[t]);
      }
    }
    expect(order, all);
    // About a second and a half of the lapse went by before the plain one came.
    expect(s[0], greaterThan(30), reason: 'the lapse is not cut short');
    expect(s[1] / 10, about(8));
    expect(s[2] / 10, about(4));
  });

  testWidgets('a session the engine started takes the re-offer back',
      (tester) async {
    RewardedUnlock.available.value = true;
    await pumpHome(tester);
    await sessionWithReoffer(tester);
    await tapStop(tester);
    expect(find.text(_reoffer), findsOneWidget);
    sink!.success({'type': 'state', 'running': true});
    await moved(tester);
    expect(deckIcon(Icons.stop_rounded), findsOneWidget);
    expect((await seen(tester, [_reoffer])).single, 0);
  });

  for (final entitled in [false, true]) {
    testWidgets(
        'a re-offer on screen is taken back when '
        '${entitled ? 'the user gets the features' : 'its ad is gone'}',
        (tester) async {
      RewardedUnlock.available.value = true;
      await pumpHome(tester);
      await sessionWithReoffer(tester);
      await tapStop(tester);
      expect(find.text(_reoffer), findsOneWidget);
      if (entitled) {
        await Premium.grantTrial(Premium.trialLength);
      } else {
        RewardedUnlock.available.value = false;
      }
      await moved(tester);
      expect((await seen(tester, [_reoffer])).single, 0);
      Premium.reset(); // its expiry timer
    });
  }

  testWidgets('a waiting re-offer whose ad went is offered at a later end',
      (tester) async {
    RewardedUnlock.available.value = true;
    await pumpHome(tester);
    await sessionWithReoffer(tester);
    await loseTake(tester);
    await moved(tester);
    await tapStop(tester);
    RewardedUnlock.available.value = false;
    await moved(tester);
    RewardedUnlock.available.value = true;
    expect((await seen(tester, [_reoffer])).single, 0, reason: 'taken back');
    await tapStart(tester);
    await tapStop(tester);
    expect((await seen(tester, [_reoffer])).single, about(8),
        reason: 'never shown');
  });

  testWidgets('a stop that throws does not read as a failed start',
      (tester) async {
    await pumpHome(tester);
    await tapStart(tester);
    final logged = <String>[];
    addTearDown(() => Analytics.logTap = null);
    Analytics.logTap = (name, _) {
      logged.add(name);
      if (name == 'echo_stop') throw StateError('analytics');
    };
    await tapStop(tester);
    expect(logged, contains('echo_stop'));
    expect(logged, isNot(contains('start_failed')));
    expect(find.text('정지됨'), findsOneWidget);
    expect(find.text('시작 못 함'), findsNothing);
    expect(find.textContaining('마이크를 시작하지 못했습니다'), findsNothing);
  });

  Future<void> adLoaded(WidgetTester tester, int id) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        ads.name,
        ads.codec.encodeMethodCall(
            MethodCall('onAdEvent', {'adId': id, 'eventName': 'onAdLoaded'})),
        (_) {});
    await moved(tester);
  }

  testWidgets('the banner takes no tap under a bar, nor for 1 s after it',
      (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        SystemChannels.platform_views, (call) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(
        SystemChannels.platform_views, null));
    micStatus = 4;
    await pumpHome(tester, size: const Size(360, 640));
    await adLoaded(tester, banners.single);
    final ad = find.byType(AdWidget);
    final widget = tester.widget(ad);
    final element = tester.element(ad);
    final slot = tester.getRect(find.byType(AdBanner));

    /// Whether a tap at [at] gets to the ad.
    bool reaches(Offset at) {
      final box = tester.renderObject(ad);
      return tester.hitTestOnBinding(at).path.any((hit) {
        for (Object? o = hit.target; o is RenderObject; o = o.parent) {
          if (identical(o, box)) return true;
        }
        return false;
      });
    }

    expect(reaches(slot.center), isTrue);
    await tapStart(tester); // the permission bar
    final action = tester
        .getRect(find.widgetWithText(SnackBarAction, '설정 열기'))
        .intersect(slot);
    expect(action.height, greaterThan(0), reason: 'the action lies on the ad');
    expect(reaches(action.center), isFalse, reason: 'while up');

    tester
        .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
        .hideCurrentSnackBar();
    await tester.pump(); // the exit starts
    await tester.pump(const Duration(milliseconds: 200));
    expect(reaches(action.center), isFalse, reason: 'while leaving');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.byType(SnackBar), findsNothing);
    expect(reaches(action.center), isFalse, reason: 'just closed');
    await tester.pump(const Duration(milliseconds: 800));
    expect(reaches(action.center), isFalse, reason: 'within 1 s');
    await tester.pump(const Duration(milliseconds: 300));
    expect(reaches(action.center), isTrue, reason: 'after 1 s');

    expect(banners, hasLength(1));
    expect(tester.element(ad), same(element));
    expect(tester.widget(ad), same(widget), reason: 'not rebuilt');
    expect(tester.getRect(find.byType(AdBanner)), slot);
  });

  testWidgets('a waiting MR message says only what is still true',
      (tester) async {
    const listed = 'MR을 목록에 담았어요';
    const full = '$listed. 녹음이 끝나면 불러올 수 있어요';
    await pumpHome(tester);
    await tapStart(tester);
    sink!.success({'type': 'record', 'recording': true});
    await settle(tester);
    await openPremium(tester);
    // Shared in during the take: said under the sheet, so it waits.
    importSink!.success({
      'type': 'imported',
      'id': 'a',
      'file': 'a.mp3',
      'title': 'a',
      'durationMs': 60000,
      'bytes': 1000,
    });
    await moved(tester);
    sink!.success({
      'type': 'record',
      'recording': false,
      'reason': 'user',
      'path': '/tmp/none.wav',
      'durationMs': 3000,
    });
    await settle(tester);
    // The saved take has a 닫기 of its own.
    Navigator.of(tester.element(find.byType(PremiumSheet))).pop();
    await moved(tester);
    final s = await seen(tester, [full, listed]);
    expect(s[0], 0, reason: 'the take is over');
    expect(s[1], about(4), reason: 'the MR is in the list');
    await tester.pump(const Duration(seconds: 12)); // the price lookup
  });

  // An interstitial that has not come up covers nothing: Start can be pressed
  // before the stop before it is over.
  for (final held in [true, false]) {
    testWidgets(
        'a re-offer ${held ? 'held' : 'put up'} while the next Start is under '
        'way stays out of its session', (tester) async {
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, 'adSessions': 3});
      var time = DateTime(2026, 12, 23, 12);
      sessionClock = () => time;
      addTearDown(() => sessionClock = DateTime.now);
      RewardedUnlock.available.value = true;
      await pumpHome(tester);
      await adLoaded(tester, interstitial!);
      await sessionWithReoffer(tester);
      time = time.add(const Duration(minutes: 2));
      await tapStop(tester); // the ad is asked for and does not come up
      if (held) await loseTake(tester);
      micGate = Completer<void>();
      await tapStart(tester);
      await tester.pump(const Duration(seconds: 6)); // the stop gives up on it
      await settle(tester);
      expect(find.text(_lost), held ? findsOneWidget : findsNothing);
      micGate!.complete();
      micGate = null;
      await moved(tester);
      expect(deckIcon(Icons.stop_rounded), findsOneWidget);
      expect((await seen(tester, [_reoffer])).single, 0);
      await tapStop(tester);
      expect((await seen(tester, [_reoffer])).single, about(8),
          reason: 'never shown: offered at the next end');
    });
  }

  testWidgets('a lapse already on its way out does not come again',
      (tester) async {
    final messenger = await bare(tester);
    showNotice(messenger, Notice.lapse, const Text('lapse notice'));
    await moved(tester);
    messenger.hideCurrentSnackBar(); // its time is up
    await tester.pump(const Duration(milliseconds: 50));
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    final s = await seen(tester, ['lapse notice', 'urgent notice']);
    expect(s[0], lessThan(0.5));
    expect(s[1], about(5));
  });

  testWidgets('a lapse taken back before it was drawn does not come again',
      (tester) async {
    final messenger = await bare(tester);
    showNotice(messenger, Notice.message, const Text('first notice'));
    await moved(tester);
    // Queued behind the one that is leaving: its content is not built yet, and
    // a queued bar that is cleared never reports closed.
    showNotice(messenger, Notice.lapse, const Text('lapse notice'))();
    showNotice(messenger, Notice.lostTake, const Text('urgent notice'));
    final s = await seen(tester, ['lapse notice', 'urgent notice']);
    expect(s[0], 0);
    expect(s[1], about(5));
  });

  test('only the notice helper shows a snack bar', () {
    final callers = [
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File &&
            f.path.endsWith('.dart') &&
            f.readAsStringSync().contains('showSnackBar('))
          f.uri.pathSegments.last,
    ];
    expect(callers, ['notice.dart']);
  });
}
