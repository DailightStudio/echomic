import 'dart:async';

import 'package:echomic/ads.dart';
import 'package:echomic/analytics.dart';
import 'package:echomic/main.dart';
import 'package:echomic/purchases.dart';
import 'package:echomic/remove_ads_sheet.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_mobile_ads/src/ump/user_messaging_codec.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart'
    show InAppPurchasePlatform;
import 'package:shared_preferences/shared_preferences.dart';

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
    await Purchases.resetForTesting();
    await store.updates.close();
  });

  Future<void> openSheet(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showRemoveAdsSheet(context),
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
    final sheet = find.byType(RemoveAdsSheet);
    final primary =
        find.descendant(of: sheet, matching: find.byType(FilledButton));
    final secondary = find.widgetWithText(TextButton, '구매 복원');
    expect(tester.widget<FilledButton>(primary).onPressed != null, buy);
    expect(tester.widget<TextButton>(secondary).onPressed != null, restore);
  }

  testWidgets('sheet follows listing, pending and busy states', (tester) async {
    await tester
        .pumpWidget(const MaterialApp(home: Scaffold(body: RemoveAdsSheet())));
    expect(find.text('광고 제거'), findsOneWidget);
    expect(find.textContaining('배너와 전면 광고가 모두 사라집니다.'), findsOneWidget);
    expect(find.textContaining('한 번만 결제하면 계속 적용됩니다.'), findsOneWidget);
    expect(find.text('₩4,400에 광고 제거'), findsOneWidget);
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
    expect(find.byType(RemoveAdsSheet), findsNothing);
    expect(find.text('광고가 제거되었습니다.'), findsOneWidget);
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
      expect(find.byType(RemoveAdsSheet), findsNothing);
      expect(find.text('광고 제거를 복원했습니다.'), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('entitlement closes only the sheet below a dialog',
      (tester) async {
    await openSheet(tester);
    showDialog<void>(
      context: tester.element(find.byType(RemoveAdsSheet)),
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
    expect(find.byType(RemoveAdsSheet), findsNothing);
    expect(find.text('열기'), findsOneWidget);
    expect(find.text('광고가 제거되었습니다.'), findsOneWidget);
  });

  for (final (result, message) in [
    ('restored', '광고 제거를 복원했습니다.'),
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
      expect(find.byType(RemoveAdsSheet), findsNothing);
      expect(find.widgetWithText(SnackBar, message), findsOneWidget);
      expect(find.text('광고가 제거되었습니다.'), findsNothing);
    });
  }

  testWidgets('opening after an offline launch retries the listing',
      (tester) async {
    Purchases.product = null;
    Purchases.state.value = StoreState.unavailable;
    await openSheet(tester);
    expect(find.text('₩4,400에 광고 제거'), findsOneWidget);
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
      'home opens the sheet, hides the action when paid and disables it while live',
      (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final consent = MethodChannel('plugins.flutter.io/google_mobile_ads/ump',
        StandardMethodCodec(UserMessagingCodec()));
    messenger.setMockMethodCallHandler(
        consent,
        (call) async =>
            call.method == 'ConsentInformation#canRequestAds' ? false : null);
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
    final action = find.byTooltip('광고 제거');
    expect(tester.getCenter(action).dx,
        lessThan(tester.getCenter(find.byTooltip('녹음 목록')).dx));
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(find.byType(RemoveAdsSheet), findsOneWidget);
    expect(events, ['iap_shown']);
    Ads.removed.value = true;
    await tester.pumpAndSettle();
    expect(action, findsNothing);
    expect(find.text('광고가 제거되었습니다.'), findsOneWidget);
    Ads.removed.value = false;
    audio.success({'type': 'state', 'running': true});
    await tester.pump();
    expect(
        tester
            .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.block))
            .onPressed,
        isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
