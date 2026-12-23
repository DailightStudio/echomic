import 'dart:io';
import 'dart:math' as math;

import 'package:echomic/ads.dart';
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
  var micStatus = 1;
  var recordStarts = true;
  var lostDuringStop = false;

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
      if (call.method == 'deviceSongs') {
        return {'granted': false, 'permanentlyDenied': true, 'items': []};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(
        _peaks, (call) async => {'error': 'unreadable'});
    messenger.setMockMethodCallHandler(_permissions, (call) async {
      if (call.method == 'requestPermissions') {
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
    messenger.setMockStreamHandler(
        _importEvents, MockStreamHandler.inline(onListen: (args, events) {}));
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
      tester.takeException(); // an overflow elsewhere in a window this short
      if (scale == 1.0) expect(px, lessThanOrEqualTo(0), reason: 'covers Stop');
    });
  }

  // The rank lives in the helper: these hold for every call site.
  Future<ScaffoldMessengerState> bare(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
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
