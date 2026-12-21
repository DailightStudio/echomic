import 'dart:async';

import 'package:echomic/ads.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/premium.dart';
import 'package:echomic/premium_sheet.dart';
import 'package:echomic/premium_widgets.dart';
import 'package:echomic/ui_colors.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _audio = MethodChannel('com.dailightstudio.echomic/audio');
const _events = EventChannel('com.dailightstudio.echomic/events');
const _permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
const _ump = 'plugins.flutter.io/google_mobile_ads/ump';
const _wakelock =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';

/// Home screen behaviour from the 1.0.9 design review (usability and accessibility).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <String, List<Object?>>{};
  var stopThrows = false;
  Completer<bool>?
      mrGate; // holds the MR support answer, so the MR init stays pending

  setUp(() {
    calls.clear();
    stopThrows = false;
    mrGate = null;
    SharedPreferences.setMockInitialValues({'guideShown': true});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      (calls[call.method] ??= []).add(call.arguments);
      if (call.method == 'routeInfo') return <String, Object?>{};
      if (call.method == 'start') return true;
      if (call.method == 'stop' && stopThrows) {
        throw PlatformException(code: 'boom');
      }
      if (call.method == 'mrSupported' && mrGate != null) return mrGate!.future;
      return null;
    });
    messenger.setMockMethodCallHandler(_permissions, (call) async {
      if (call.method == 'requestPermissions') {
        return {for (final id in call.arguments as List) id: 1};
      }
      return null;
    });
    messenger.setMockMessageHandler(_wakelock,
        (_) async => const StandardMessageCodec().encodeMessage(<Object?>[]));
    // The home screen asks for ad consent on its own. With no plugin the call
    // fails after a real platform round trip and the error lands in whichever
    // test is running then (this was the flaky first test of the file).
    messenger.setMockMessageHandler(_ump, (data) async {
      final method = const StandardMessageCodec().readValue(ReadBuffer(data!));
      return const StandardMethodCodec().encodeSuccessEnvelope(
          method == 'ConsentInformation#canRequestAds' ? false : null);
    });
    messenger.setMockStreamHandler(
        _events, MockStreamHandler.inline(onListen: (args, events) {}));
  });

  tearDown(() {
    takeTrialReoffer(); // the flag is global; do not leak it into the next test
    RewardedUnlock.available.value = false;
    Premium.reset();
    Ads.removed.value = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_audio, null);
    messenger.setMockMethodCallHandler(_permissions, null);
    messenger.setMockMessageHandler(_wakelock, null);
    messenger.setMockMessageHandler(_ump, null);
    messenger.setMockStreamHandler(_events, null);
  });

  Future<void> pumpHome(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// Start/stop finish over several real platform-channel round trips, so a
  /// fixed number of pumps is a race on a loaded machine. Wait for the visible
  /// outcome instead of guessing how many turns the event loop needs.
  Future<void> until(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> start(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    await settle(tester);
  }

  Future<void> stop(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.stop_rounded));
    await tester.pump();
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('the recordings icon says why it is off while singing',
      (tester) async {
    await pumpHome(tester);
    expect(find.byTooltip('녹음 목록'), findsOneWidget);
    await start(tester);
    await until(tester, find.byTooltip('노래를 끝낸 뒤 열 수 있어요'));
    expect(find.byTooltip('녹음 목록'), findsNothing);
    expect(find.byTooltip('노래를 끝낸 뒤 열 수 있어요'), findsOneWidget);
    await stop(tester);
    await until(tester, find.byTooltip('녹음 목록'));
    expect(find.byTooltip('녹음 목록'), findsOneWidget);
  });

  testWidgets('every slider has a 48dp touch height, before and while singing',
      (tester) async {
    await pumpHome(tester);
    await tester.tap(find.text('고급 설정'));
    await tester.pumpAndSettle();
    void check() {
      final sliders = find.byType(Slider).evaluate().toList();
      expect(sliders, isNotEmpty);
      for (final e in sliders) {
        expect(tester.getSize(find.byWidget(e.widget)).height,
            greaterThanOrEqualTo(48));
      }
    }

    check();
    await start(tester); // the pinned mix row has its own sliders
    check();
    expect(tester.getSize(find.byKey(const Key('pinnedMix'))).height,
        greaterThanOrEqualTo(48));
  });

  testWidgets('the selected style chip carries a check, not only a colour',
      (tester) async {
    await pumpHome(tester);
    final chip =
        tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '노래방'));
    expect(chip.selected, isTrue);
    expect(
        find.descendant(
            of: find.widgetWithText(ChoiceChip, '노래방'),
            matching: find.byIcon(Icons.check_rounded)),
        findsOneWidget);
  });

  testWidgets('selecting a chip does not change its width (no Wrap reflow)',
      (tester) async {
    Future<Size> sizeOf(bool selected) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Center(
            child: PremiumChip(
                label: '노래방', selected: selected, onSelected: () {}),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      return tester.getSize(find.byType(ChoiceChip));
    }

    final off = await sizeOf(false);
    final on = await sizeOf(true);
    expect(on, off);
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);
    // the unselected chip still keeps the slot, with nothing in it
    await sizeOf(false);
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    expect(find.byKey(const Key('chipCheckSlot')), findsOneWidget);
  });

  test('the selected chip border has 3:1 contrast on the card colour', () {
    double lum(Color c) => c.computeLuminance();
    double contrast(Color a, Color b) {
      final hi = lum(a) > lum(b) ? a : b;
      final lo = identical(hi, a) ? b : a;
      return (lum(hi) + 0.05) / (lum(lo) + 0.05);
    }

    expect(contrast(kNeonA, const Color(0xFF17121F)), greaterThanOrEqualTo(3));
    expect(contrast(kNeonA, kStageBg), greaterThanOrEqualTo(3));
  });

  testWidgets('the style header says 직접 조절 once a slider leaves the preset',
      (tester) async {
    await pumpHome(tester);
    expect(find.text('에코 스타일'), findsOneWidget);
    expect(find.text('직접 조절'), findsNothing);
    await tester.drag(find.byType(Slider).first, const Offset(120, 0));
    await tester.pump();
    expect(find.text('직접 조절'), findsOneWidget);
  });

  group('reset to defaults', () {
    Future<void> openAdvanced(WidgetTester tester) async {
      await tester.tap(find.text('고급 설정'));
      await tester.pumpAndSettle();
    }

    bool boostOn(WidgetTester tester) => tester
        .widget<SwitchListTile>(find.widgetWithText(SwitchListTile, '증폭'))
        .value;

    testWidgets('can be undone from the snackbar', (tester) async {
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, 'boost': true, 'gain': 3.5, 'eq0': 6.0});
      await pumpHome(tester);
      await openAdvanced(tester);
      expect(boostOn(tester), isTrue);

      await tester.ensureVisible(find.text('기본값으로 되돌리기'));
      await tester.tap(find.text('기본값으로 되돌리기'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(boostOn(tester), isFalse);
      expect(find.text('고급 설정을 기본값으로 되돌렸어요'), findsOneWidget);
      var p = await SharedPreferences.getInstance();
      expect(p.getBool('boost'), isFalse);
      expect(p.getDouble('gain'), 2.0);
      expect(p.getDouble('eq0'), 0.0);

      await tester.tap(find.widgetWithText(SnackBarAction, '실행 취소'));
      await tester.pump();
      await settle(tester);
      expect(boostOn(tester), isTrue);
      p = await SharedPreferences.getInstance();
      expect(p.getBool('boost'), isTrue);
      expect(p.getDouble('gain'), 3.5);
      expect(p.getDouble('eq0'), 6.0);
      // the engine got the old values back, too
      expect((calls['setGain']!.last as Map).values.single, 3.5);
      expect((calls['setEQBand']!.first as Map)['gainDb'] ?? 0.0, isNotNull);
    });

    testWidgets('the undo goes when a control is changed after the reset',
        (tester) async {
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, 'boost': true, 'gain': 3.5, 'eq0': 6.0});
      await pumpHome(tester);
      await openAdvanced(tester);
      await tester.ensureVisible(find.text('기본값으로 되돌리기'));
      await tester.tap(find.text('기본값으로 되돌리기'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.widgetWithText(SnackBarAction, '실행 취소'), findsOneWidget);

      await tester.tap(find.widgetWithText(SwitchListTile, '증폭'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.widgetWithText(SnackBarAction, '실행 취소'), findsNothing,
          reason: 'it would overwrite the value just chosen');
      expect(boostOn(tester), isTrue); // the user's own choice stays
    });

    Future<void> startedWithAec(WidgetTester tester, bool stored) async {
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, 'speakerAec': stored});
      await pumpHome(tester);
      await start(tester);
      await tester.tap(find.text('고급 설정')); // the pulse keeps it from settling
      await tester.pump(const Duration(milliseconds: 500));
    }

    int routeCalls() => calls['routeInfo']?.length ?? 0;

    testWidgets('reset and undo re-read the route when speaker mode changes',
        (tester) async {
      await startedWithAec(tester, false); // default is on: the reset flips it
      await tester.pump(const Duration(seconds: 3));
      var n = routeCalls();
      await tester.ensureVisible(find.text('기본값으로 되돌리기'));
      await tester.tap(find.text('기본값으로 되돌리기'));
      await tester.pump(const Duration(milliseconds: 800));
      await settle(tester);
      expect(routeCalls(), greaterThan(n), reason: 'reset');

      n = routeCalls();
      await tester.tap(find.widgetWithText(SnackBarAction, '실행 취소'));
      await tester.pump(const Duration(milliseconds: 800));
      await settle(tester);
      expect(routeCalls(), greaterThan(n), reason: 'undo');
    });

    testWidgets('a reset that leaves speaker mode alone does not re-read it',
        (tester) async {
      await startedWithAec(tester, true); // already the default
      await tester.pump(const Duration(seconds: 3));
      final n = routeCalls();
      await tester.ensureVisible(find.text('기본값으로 되돌리기'));
      await tester.tap(find.text('기본값으로 되돌리기'));
      await tester.pump(const Duration(milliseconds: 800));
      await settle(tester);
      expect(routeCalls(), n);
    });
  });

  group('the Premium sheet closed while singing', () {
    Future<void> openAndCloseSheet(WidgetTester tester) async {
      await tester.tap(find.byTooltip('프리미엄'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byTooltip('닫기'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

    testWidgets('offers the trial once when the song ends', (tester) async {
      RewardedUnlock.available.value = true;
      await pumpHome(tester);
      await start(tester);
      await openAndCloseSheet(tester);
      expect(find.byType(SnackBar), findsNothing, reason: 'not mid-song');
      await stop(tester);
      expect(find.textContaining('광고를 보면 15분 동안'), findsOneWidget);
      expect(find.widgetWithText(SnackBarAction, '광고 보고 15분'), findsOneWidget);

      // once: the next song ends quietly
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first))
          .hideCurrentSnackBar();
      await tester.pumpAndSettle();
      await start(tester);
      await stop(tester);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a sheet closed while not singing offers nothing later',
        (tester) async {
      await pumpHome(tester);
      await openAndCloseSheet(tester);
      await start(tester);
      await stop(tester);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('no loaded ad, no offer', (tester) async {
      await pumpHome(tester);
      await start(tester);
      await openAndCloseSheet(tester);
      await stop(tester);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a stop that throws drops the re-offer instead of keeping it',
        (tester) async {
      RewardedUnlock.available.value = true;
      await pumpHome(tester);
      await start(tester);
      await openAndCloseSheet(tester);
      stopThrows = true;
      await tester.tap(find.byIcon(Icons.stop_rounded));
      await tester.pump();
      await settle(tester);
      expect(takeTrialReoffer(), isFalse,
          reason: 'else it would surface at an unrelated later session end');
    });

    testWidgets('an owner is not offered the trial', (tester) async {
      await pumpHome(tester);
      await start(tester);
      await openAndCloseSheet(tester);
      Ads.removed.value = true;
      await stop(tester);
      expect(find.byType(SnackBar), findsNothing);
    });
  });

  group('first-run guide', () {
    testWidgets('is marked seen once it is on screen', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await pumpHome(tester);
      await settle(tester);
      expect(find.text('이렇게 쓰세요'), findsOneWidget);
      final p = await SharedPreferences.getInstance();
      expect(p.getBool('guideShown'), isTrue);
    });

    testWidgets('is skipped, and kept for the next launch, once singing',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      mrGate = Completer<bool>(); // the guide waits for the MR init
      await pumpHome(tester);
      await start(tester);
      expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
      mrGate!.complete(false);
      await settle(tester);
      expect(find.text('이렇게 쓰세요'), findsNothing);
      final p = await SharedPreferences.getInstance();
      expect(p.getBool('guideShown'), isNull,
          reason: 'not shown, so not marked');
    });
  });
}
