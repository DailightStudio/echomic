import 'dart:async';
import 'dart:math' as math;

import 'package:echomic/ads.dart';
import 'package:echomic/analytics.dart';
import 'package:echomic/audio_engine.dart';
import 'package:echomic/main.dart';
import 'package:echomic/mr.dart';
import 'package:echomic/purchases.dart';
import 'package:echomic/premium.dart';
import 'package:echomic/premium_sheet.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart'
    show InAppPurchasePlatform;
import 'package:shared_preferences/shared_preferences.dart';

import 'consent_mock.dart';
import 'contrast.dart';

/// The trial note keeps its words whole with U+2060 between letters (see keepWords).
String _plain(String s) => s.replaceAll('\u2060', '');

final _product = ProductDetails(
  id: Purchases.productId,
  title: '광고 제거',
  description: '',
  price: '₩4,400',
  rawPrice: 4400,
  currencyCode: 'KRW',
);

class _Store extends InAppPurchasePlatform {
  final updates = StreamController<List<PurchaseDetails>>.broadcast();
  ProductDetails? purchase;
  bool online = true;
  bool owned = false;
  int restores = 0;

  @override
  Stream<List<PurchaseDetails>> get purchaseStream => updates.stream;

  @override
  Future<bool> isAvailable() async => online;

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async =>
      ProductDetailsResponse(productDetails: [_product], notFoundIDs: []);

  @override
  Future<bool> buyNonConsumable({required PurchaseParam purchaseParam}) async {
    purchase = purchaseParam.productDetails;
    return true;
  }

  PurchaseDetails order(PurchaseStatus status) => PurchaseDetails(
        productID: Purchases.productId,
        verificationData: PurchaseVerificationData(
            localVerificationData: '', serverVerificationData: '', source: ''),
        transactionDate: null,
        status: status,
      );

  @override
  Future<void> restorePurchases({String? applicationUserName}) async {
    restores++;
    updates.add([if (owned) order(PurchaseStatus.restored)]);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Store store;
  final events = <String>[];

  setUpAll(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    InAppPurchase.instance;
    debugDefaultTargetPlatformOverride = null;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({'guideShown': true});
    store = _Store();
    InAppPurchasePlatform.instance = store;
    Purchases.product = _product;
    Purchases.state.value = StoreState.ready;
    events.clear();
    Analytics.logTap = (name, _) => events.add(name);
  });

  tearDown(() async {
    Analytics.logTap = null;
    Ads.removed.value = false;
    Premium.reset();
    RewardedUnlock.available.value = false;
    await Purchases.resetForTesting();
    await store.updates.close();
  });

  Future<void> openSheet(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showPremiumSheet(context),
            child: const Text('열기'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('열기'));
    await tester.pumpAndSettle();
  }

  void expectActions(WidgetTester tester,
      {required bool buy, required bool restore}) {
    final sheet = find.byType(PremiumSheet);
    final primary =
        find.descendant(of: sheet, matching: find.byType(FilledButton));
    final secondary = find.widgetWithText(TextButton, '구매 복원');
    expect(tester.widget<FilledButton>(primary).onPressed != null, buy);
    expect(tester.widget<TextButton>(secondary).onPressed != null, restore);
  }

  testWidgets('a disabled restore link looks disabled and stays readable',
      (tester) async {
    await tester
        .pumpWidget(const MaterialApp(home: Scaffold(body: PremiumSheet())));
    final secondary = find.widgetWithText(TextButton, '구매 복원');
    TextDecoration? underline() => tester
        .widget<Text>(
            find.descendant(of: secondary, matching: find.byType(Text)))
        .style
        ?.decoration;
    expect(underline(), TextDecoration.underline, reason: 'enabled: a link');

    Purchases.state.value = StoreState.busy;
    await tester.pump();
    expect(tester.widget<TextButton>(secondary).onPressed, isNull);
    expect(underline() ?? TextDecoration.none, TextDecoration.none,
        reason: 'disabled: plain text, not a link');
    final theme = Theme.of(tester.element(secondary));
    final grey = tester
        .widget<TextButton>(secondary)
        .style!
        .foregroundColor!
        .resolve({WidgetState.disabled})!;
    expect(
        contrast(grey, theme.colorScheme.surface), greaterThanOrEqualTo(4.5));
  });

  testWidgets('sheet follows listing, pending and busy states', (tester) async {
    await tester
        .pumpWidget(const MaterialApp(home: Scaffold(body: PremiumSheet())));
    expect(find.text('에코마이크 프리미엄'), findsOneWidget);
    expect(find.text('광고가 모두 사라져요'), findsOneWidget);
    expect(find.textContaining('한 번만 결제하면 계속 쓸 수 있어요.'), findsOneWidget);
    expect(find.text('₩4,400에 프리미엄 시작'), findsOneWidget);
    expectActions(tester, buy: true, restore: true);

    for (final state in [StoreState.busy, StoreState.loading]) {
      Purchases.state.value = state;
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expectActions(tester, buy: false, restore: false);
    }

    Purchases.state.value = StoreState.pending;
    await tester.pump();
    expect(find.text('결제 대기 중입니다.\n완료되면 자동으로 적용됩니다.'), findsOneWidget);
    expectActions(tester, buy: false, restore: true);

    for (final state in [StoreState.unavailable, StoreState.ready]) {
      if (state == StoreState.ready) Purchases.product = null;
      Purchases.state.value = state;
      await tester.pump();
      expect(
          find.text('지금은 스토어에 연결할 수 없어요.\n잠시 후 다시 시도해 주세요.'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expectActions(tester, buy: false, restore: false);
    }
  });

  testWidgets('buy uses the store product and closes on entitlement',
      (tester) async {
    await openSheet(tester);
    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    expect(store.purchase, same(_product));
    expectActions(tester, buy: false, restore: false);
    expect(events, ['iap_shown', 'iap_start']);
    await Purchases.handle(store.order(PurchaseStatus.purchased));
    await tester.pumpAndSettle();
    expect(events.last, 'iap_success');
    expect(find.byType(PremiumSheet), findsNothing);
    expect(find.text('프리미엄이 적용되었습니다.'), findsOneWidget);
  });

  testWidgets('empty Ask to Buy restore stays pending and can be retried',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await openSheet(tester);
      await tester.tap(find.byType(FilledButton));
      await tester.pump();
      await Purchases.handle(store.order(PurchaseStatus.pending));
      await tester.pumpAndSettle();

      await tester.tap(find.text('구매 복원'));
      await tester.pumpAndSettle();
      expect(store.restores, 1);
      expect(find.textContaining('결제 대기 중입니다.'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expectActions(tester, buy: false, restore: true);

      store.owned = true;
      await tester.tap(find.text('구매 복원'));
      await tester.pumpAndSettle();
      expect(store.restores, 2);
      expect(find.byType(PremiumSheet), findsNothing);
      expect(find.text('프리미엄을 복원했습니다.'), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('entitlement closes only the sheet below a dialog',
      (tester) async {
    await openSheet(tester);
    showDialog<void>(
      context: tester.element(find.byType(PremiumSheet)),
      builder: (context) => AlertDialog(
        title: const Text('이렇게 쓰세요'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('알겠어요'),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await Ads.grantRemoveAds();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('알겠어요'));
    await tester.pumpAndSettle();
    expect(find.byType(PremiumSheet), findsNothing);
    expect(find.text('열기'), findsOneWidget);
    expect(find.text('프리미엄이 적용되었습니다.'), findsOneWidget);
  });

  for (final (result, message) in [
    ('restored', '프리미엄을 복원했습니다.'),
    ('none', '복원할 구매가 없습니다.'),
    ('error', '스토어에 연결하지 못했습니다.'),
  ]) {
    testWidgets('restore shows a single snackbar for $result', (tester) async {
      store.owned = result == 'restored';
      store.online = result != 'error';
      await openSheet(tester);
      await tester.tap(find.text('구매 복원'));
      await tester.pumpAndSettle();
      expect(events, ['iap_shown', 'iap_restore']);
      expect(store.restores, store.online ? 1 : 0);
      expect(find.byType(PremiumSheet), findsNothing);
      expect(find.widgetWithText(SnackBar, message), findsOneWidget);
      expect(find.text('프리미엄이 적용되었습니다.'), findsNothing);
    });
  }

  testWidgets('opening after an offline launch retries the listing',
      (tester) async {
    Purchases.product = null;
    Purchases.state.value = StoreState.unavailable;
    await openSheet(tester);
    expect(find.text('₩4,400에 프리미엄 시작'), findsOneWidget);
    expectActions(tester, buy: true, restore: true);
    await tester.tap(find.byTooltip('닫기'));
    await tester.pumpAndSettle();
    Ads.removed.value = true;
    await tester.pumpAndSettle();
    expect(find.text('열기'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('small landscape with large text can scroll to restore',
      (tester) async {
    tester.view.physicalSize = const Size(568, 320);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await openSheet(tester);
    await tester.ensureVisible(find.text('구매 복원'));
    await tester.pumpAndSettle();
    expect(find.text('구매 복원').hitTestable(), findsOneWidget);
  });

  testWidgets(
      'home opens the sheet, hides the action when paid and keeps it while live',
      (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    mockConsent();
    addTearDown(unmockConsent);
    late MockStreamHandlerEventSink audio;
    messenger.setMockStreamHandler(
      const EventChannel('com.dailightstudio.echomic/events'),
      MockStreamHandler.inline(onListen: (_, sink) {
        audio = sink;
      }),
    );
    messenger.setMockMessageHandler(
        'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
        (_) async => const StandardMessageCodec().encodeMessage([null]));
    await tester.pumpWidget(const EchomicApp());
    await tester.pumpAndSettle();
    final action = find.byTooltip('프리미엄');
    expect(tester.getCenter(action).dx,
        lessThan(tester.getCenter(find.byTooltip('녹음 목록')).dx));
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(find.byType(PremiumSheet), findsOneWidget);
    expect(events, ['iap_shown']);
    Ads.removed.value = true;
    await tester.pumpAndSettle();
    expect(action, findsNothing);
    expect(find.text('프리미엄이 적용되었습니다.'), findsOneWidget);
    Ads.removed.value = false;
    audio.success({'type': 'state', 'running': true});
    await tester.pump();
    // Reading and buying stay open mid-song; the recordings list does not.
    expect(
        tester
            .widget<OutlinedButton>(find.descendant(
                of: find.byTooltip('프리미엄'),
                matching: find.byType(OutlinedButton)))
            .onPressed,
        isNotNull);
    expect(
        tester
            .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.queue_music_rounded))
            .onPressed,
        isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  Finder watchButton() => find.text('광고 보고 15분 체험하기');

  Future<void> openWith(
      WidgetTester tester, Future<void> Function(BuildContext) onTap) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => onTap(context),
            child: const Text('열기'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('열기'));
    await tester.pumpAndSettle();
  }

  testWidgets('non-owner sees the rewarded button once an ad is loaded',
      (tester) async {
    await openSheet(tester);
    expect(watchButton(), findsNothing);
    RewardedUnlock.available.value = true;
    await tester.pump();
    expect(watchButton(), findsOneWidget);
    expect(events, ['iap_shown', 'rewarded_offer']);
  });

  testWidgets('owner gets no sheet and never a rewarded offer', (tester) async {
    Ads.removed.value = true;
    RewardedUnlock.available.value = true;
    await openSheet(tester);
    expect(find.byType(PremiumSheet), findsNothing);
    expect(events, isEmpty);
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: PremiumSheet(feature: 'style'))));
    expect(watchButton(), findsNothing);
    expect(events, isEmpty);
  });

  testWidgets('a running trial hides the rewarded button', (tester) async {
    await Premium.grantTrial(const Duration(minutes: 5));
    RewardedUnlock.available.value = true;
    await openSheet(tester);
    expect(watchButton(), findsNothing);
    expect(events, ['iap_shown']);
    Premium.reset();
  });

  testWidgets('earning the reward closes the sheet with a note',
      (tester) async {
    RewardedUnlock.available.value = true;
    await openWith(
        tester,
        (context) => showPremiumSheet(context, watchAd: () async {
              await Premium.grantTrial(Premium.trialLength);
              return true;
            }));
    await tester.tap(watchButton());
    await tester.pumpAndSettle();
    expect(find.byType(PremiumSheet), findsNothing);
    expect(find.text('15분 동안 에코 스타일 3가지와 에코 음색 조절을 쓸 수 있어요.'), findsOneWidget);
    expect(Premium.active.value, isTrue);
    Premium.reset();
  });

  testWidgets('closing the ad early keeps the sheet and grants nothing',
      (tester) async {
    RewardedUnlock.available.value = true;
    await openWith(tester,
        (context) => showPremiumSheet(context, watchAd: () async => false));
    await tester.tap(watchButton());
    await tester.pumpAndSettle();
    expect(find.byType(PremiumSheet), findsOneWidget);
    expect(Premium.active.value, isFalse);
  });

  testWidgets('requirePremium: denied after the sheet closes, then granted',
      (tester) async {
    final results = <bool>[];
    await openWith(tester, (context) async {
      results.add(await requirePremium(context, 'style'));
    });
    expect(find.byType(PremiumSheet), findsOneWidget);
    expect(events, ['premium_gate', 'iap_shown']);
    await tester.tap(find.byTooltip('닫기'));
    await tester.pumpAndSettle();
    expect(results, [false]);

    await Premium.grantTrial(Premium.trialLength);
    events.clear();
    await tester.tap(find.text('열기'));
    await tester.pumpAndSettle();
    expect(find.byType(PremiumSheet), findsNothing);
    expect(results, [false, true]);
    expect(events, isEmpty);
    Premium.reset();
  });

  testWidgets('trial button says what it unlocks and that the banner stays',
      (tester) async {
    RewardedUnlock.available.value = true;
    await openSheet(tester);
    expect(find.byKey(const Key('trialNote')), findsOneWidget);
    expect(
        _plain(tester.widget<Text>(find.byKey(const Key('trialNote'))).data!),
        contains('배너 광고는 그대로'));
    // The note names exactly what the trial unlocks: the live styles and tone.
    final note =
        _plain(tester.widget<Text>(find.byKey(const Key('trialNote'))).data!);
    expect(note, contains('에코 스타일 3가지와 에코 음색 조절'));
    // Only perks that ship today are listed: no promises.
    for (final live in ['광고가 모두 사라져요', '에코 스타일 3가지 추가', '에코 음색 조절']) {
      expect(find.text(live), findsOneWidget);
    }
    expect(find.textContaining('곧 추가돼요'), findsNothing);
    expect(find.textContaining('긴 파일'), findsNothing);
    expect(find.byKey(const Key('premiumPerk')), findsNWidgets(3));
  });

  testWidgets('the MR recording perk is listed only where an MR exists',
      (tester) async {
    addTearDown(() => MrController.available = false);
    RewardedUnlock.available.value = true;
    MrController.available = true;
    await openSheet(tester);
    expect(find.text('반주가 들어간 녹음 60초 넘게 저장'), findsOneWidget);
    expect(find.byKey(const Key('premiumPerk')), findsNWidgets(4));
    final note =
        _plain(tester.widget<Text>(find.byKey(const Key('trialNote'))).data!);
    expect(note, contains('긴 반주 녹음'));
  });

  testWidgets('the mr_rec gate has its own headline', (tester) async {
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: PremiumSheet(feature: 'mr_rec'))));
    expect(find.byKey(const Key('premiumHeadline')), findsOneWidget);
    expect(find.text('반주가 들어간 녹음을 60초 넘게 저장하려면 프리미엄이 필요해요'), findsOneWidget);
  });

  testWidgets('the rewarded button appears when a trial ends under the sheet',
      (tester) async {
    final t0 = DateTime(2026, 12, 21, 12);
    var clock = t0;
    Premium.now = () => clock;
    RewardedUnlock.available.value = true;
    await Premium.grantTrial(Premium.trialLength);
    await openSheet(tester);
    expect(watchButton(), findsNothing);
    expect(events, ['iap_shown']);

    clock = t0.add(Premium.trialLength);
    await tester.pump(Premium.trialLength);
    await tester.pump();
    expect(Premium.active.value, isFalse);
    expect(watchButton(), findsOneWidget);
    expect(events, ['iap_shown', 'rewarded_offer']);
  });

  testWidgets('requirePremium trusts the clock, not the expiry timer',
      (tester) async {
    final t0 = DateTime(2026, 12, 21, 12);
    var clock = t0;
    Premium.now = () => clock;
    await Premium.grantTrial(Premium.trialLength);
    final results = <bool>[];
    await openWith(tester, (context) async {
      results.add(await requirePremium(context, 'style'));
    });
    expect(results, [true]);
    expect(find.byType(PremiumSheet), findsNothing);

    // Deep sleep: 40 minutes pass, the Timer never fired, notifier is stale.
    clock = t0.add(const Duration(minutes: 40));
    expect(Premium.active.value, isTrue);
    await tester.tap(find.text('열기'));
    await tester.pumpAndSettle();
    expect(find.byType(PremiumSheet), findsOneWidget);
    expect(Premium.active.value, isFalse);
    expect(events, contains('premium_gate'));
    expect(results, [true]);
  });

  group('while a mic session is running', () {
    Future<void> micOn(WidgetTester tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      const channel = MethodChannel('com.dailightstudio.echomic/audio');
      messenger.setMockMethodCallHandler(channel, (call) async => true);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.runAsync(AudioEngine.instance.start);
      addTearDown(() => tester.runAsync(AudioEngine.instance.stop));
    }

    testWidgets('the sheet opens to read and buy; the gate still says no',
        (tester) async {
      await micOn(tester);
      final results = <bool>[];
      await openWith(tester, (context) async {
        results.add(await requirePremium(context, 'style', label: '빈티지'));
      });
      expect(find.byType(PremiumSheet), findsOneWidget);
      expect(events, ['premium_gate', 'iap_shown']);
      expectActions(tester, buy: true, restore: true);
      await tester.tap(find.byTooltip('닫기'));
      await tester.pumpAndSettle();
      expect(results, [false], reason: 'opening is not entitlement');

      await Premium.grantTrial(Premium.trialLength);
      await tester.tap(find.text('열기'));
      await tester.pumpAndSettle();
      expect(results, [false, true], reason: 'entitled users pass without UI');
      expect(await RewardedUnlock.show(), isFalse);
      Premium.reset();
    });

    testWidgets('the rewarded button is disabled with a one-line reason',
        (tester) async {
      await micOn(tester);
      RewardedUnlock.available.value = true;
      var watched = 0;
      await openWith(tester, (context) async {
        await showPremiumSheet(context, watchAd: () async {
          watched++;
          return true;
        });
      });
      final button = find.widgetWithText(OutlinedButton, '광고 보고 15분 체험하기');
      expect(button, findsOneWidget);
      expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
      final note =
          _plain(tester.widget<Text>(find.byKey(const Key('trialNote'))).data!);
      expect(note, contains('노래를 끝낸 뒤'));
      expect(note, isNot(contains('\n')));
      await tester.tap(button, warnIfMissed: false);
      await tester.pump();
      expect(watched, 0);
      expect(find.byType(PremiumSheet), findsOneWidget);
    });

    testWidgets('purchase still works and closes the sheet', (tester) async {
      await micOn(tester);
      await openSheet(tester);
      await tester.tap(find.byType(FilledButton));
      await tester.pump();
      expect(store.purchase, same(_product));
      await Purchases.handle(store.order(PurchaseStatus.purchased));
      await tester.pumpAndSettle();
      expect(find.byType(PremiumSheet), findsNothing);
      expect(find.text('프리미엄이 적용되었습니다.'), findsOneWidget);
    });
  });

  testWidgets('the ad button is enabled when the mic is off', (tester) async {
    RewardedUnlock.available.value = true;
    await openSheet(tester);
    final button = find.widgetWithText(OutlinedButton, '광고 보고 15분 체험하기');
    expect(tester.widget<OutlinedButton>(button).onPressed, isNotNull);
    expect(find.textContaining('노래를 끝낸 뒤'), findsNothing);
  });

  testWidgets('the headline names the style or feature that was tapped',
      (tester) async {
    Future<void> show(String feature, {String? label}) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(body: PremiumSheet(feature: feature, label: label))));
    }

    final headline = find.byKey(const Key('premiumHeadline'));
    await show('style', label: '빈티지');
    expect(tester.widget<Text>(headline).data, '빈티지 스타일은 프리미엄이에요');
    await show('tone');
    expect(find.text('에코 음색 조절은 프리미엄이에요'), findsOneWidget);
    await show('menu');
    expect(headline, findsNothing);
  });

  testWidgets('requirePremium passes the style name to the sheet',
      (tester) async {
    await openWith(tester, (context) async {
      await requirePremium(context, 'style', label: '터널');
    });
    expect(find.text('터널 스타일은 프리미엄이에요'), findsOneWidget);
  });

  testWidgets('a store that cannot be reached offers a retry', (tester) async {
    Purchases.product = null;
    Purchases.state.value = StoreState.unavailable;
    await tester
        .pumpWidget(const MaterialApp(home: Scaffold(body: PremiumSheet())));
    expect(find.text('다시 시도'), findsOneWidget);
    expectActions(tester, buy: false, restore: false);

    await tester.runAsync(() async {
      await tester.tap(find.text('다시 시도'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();
    expect(find.text('다시 시도'), findsNothing);
    expect(find.text('₩4,400에 프리미엄 시작'), findsOneWidget);
    expectActions(tester, buy: true, restore: true);
  });

  testWidgets('no retry while loading, pending or ready', (tester) async {
    await tester
        .pumpWidget(const MaterialApp(home: Scaffold(body: PremiumSheet())));
    for (final state in [
      StoreState.ready,
      StoreState.loading,
      StoreState.busy,
      StoreState.pending
    ]) {
      Purchases.state.value = state;
      await tester.pump();
      expect(find.text('다시 시도'), findsNothing, reason: '$state');
    }
  });

  testWidgets(
      'app bar action shows minutes left during a trial and hides for owners',
      (tester) async {
    await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: PremiumAction(enabled: true))));
    await Premium.load();
    expect(find.byTooltip('프리미엄'), findsOneWidget);
    await Premium.grantTrial(Premium.trialLength);
    await tester.pump();
    // The minutes ride on the crown as a gold badge, not as a text beside it.
    expect(find.text('15분'), findsOneWidget);
    expect(find.byTooltip('프리미엄 · 15분 남음'), findsOneWidget);
    expect(find.text('15분 남음'), findsNothing);
    expect(tester.getSize(find.byType(PremiumAction)).width,
        lessThanOrEqualTo(140));
    Ads.removed.value = true;
    await tester.pump();
    expect(find.byType(OutlinedButton), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the restore button keeps 4.5:1 text while it is disabled',
      (tester) async {
    Purchases.state.value = StoreState.busy;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF9B5CFF), brightness: Brightness.dark)),
      home: const Scaffold(
          backgroundColor: Color(0xFF1B1824), body: PremiumSheet()),
    ));
    final restore =
        tester.widget<TextButton>(find.widgetWithText(TextButton, '구매 복원'));
    expect(restore.onPressed, isNull);
    final fg = restore.style!.foregroundColor!.resolve({WidgetState.disabled})!;
    double lum(Color c) {
      double lin(double v) => v <= 0.03928
          ? v / 12.92
          : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
      return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
    }

    final bg = lum(const Color(0xFF1B1824)), f = lum(fg);
    final ratio = (math.max(bg, f) + 0.05) / (math.min(bg, f) + 0.05);
    expect(ratio, greaterThanOrEqualTo(4.5), reason: 'disabled restore $fg');
  });

  testWidgets('the trial note breaks lines only at spaces', (tester) async {
    RewardedUnlock.available.value = true;
    // 320 dp wide: the note wraps to several lines.
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await openSheet(tester);
    final render = tester.renderObject<RenderParagraph>(find.descendant(
        of: find.byKey(const Key('trialNote')),
        matching: find.byType(RichText)));
    final text = render.text.toPlainText();
    final painter = TextPainter(
        text: render.text,
        textDirection: TextDirection.ltr,
        textScaler: render.textScaler)
      ..layout(maxWidth: render.size.width);
    var offset = 0, lines = 0;
    while (offset < text.length) {
      final end = painter.getLineBoundary(TextPosition(offset: offset)).end;
      if (end <= offset) {
        offset++; // a newline
        continue;
      }
      lines++;
      if (end < text.length) {
        // A line ends right after a space (or a newline), never inside a word.
        expect(
            RegExp(r'[\s]').hasMatch(text[end - 1]) ||
                RegExp(r'[\s]').hasMatch(text[end]),
            isTrue,
            reason:
                'line $lines of "${_plain(text)}" breaks inside a word at $end');
      }
      offset = end;
    }
    expect(lines, greaterThan(1), reason: 'the test needs a wrapped note');
  });
}
