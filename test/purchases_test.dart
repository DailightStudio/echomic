import 'dart:async';

import 'package:echomic/ads.dart';
import 'package:echomic/analytics.dart';
import 'package:echomic/purchases.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Store extends InAppPurchasePlatform {
  final updates = StreamController<List<PurchaseDetails>>.broadcast();
  int subscriptions = 0;
  int starts = 0;
  bool canStart = true;
  Future<void> Function()? onRestore;

  @override
  Stream<List<PurchaseDetails>> get purchaseStream {
    subscriptions++;
    return updates.stream;
  }

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async {
    return ProductDetailsResponse(
      productDetails: [
        ProductDetails(
          id: ids.single,
          title: '광고 제거',
          description: '',
          price: '₩4,400',
          rawPrice: 4400,
          currencyCode: 'KRW',
        ),
      ],
      notFoundIDs: [],
    );
  }

  @override
  Future<bool> buyNonConsumable({required PurchaseParam purchaseParam}) async {
    expect(purchaseParam.productDetails.id, Purchases.productId);
    starts++;
    return canStart;
  }

  @override
  Future<void> restorePurchases({String? applicationUserName}) async {
    await onRestore?.call();
  }
}

PurchaseDetails _purchase(
  PurchaseStatus status, {
  String id = Purchases.productId,
  bool needsCompletion = true,
}) {
  return PurchaseDetails(
    productID: id,
    verificationData: PurchaseVerificationData(
      localVerificationData: '',
      serverVerificationData: '',
      source: '',
    ),
    transactionDate: null,
    status: status,
  )..pendingCompletePurchase = needsCompletion;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = _Store();
  final events = <String>[];
  final params = <Map<String, Object>>[];
  final completed = <PurchaseDetails>[];

  Future<void> handle(PurchaseDetails purchase) => Purchases.handle(
        purchase,
        complete: (order) async => completed.add(order),
      );

  setUpAll(() async {
    // Avoid registering a native billing platform in the Flutter test runner.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    InAppPurchasePlatform.instance = store;
    await Future.wait([Purchases.init(), Purchases.init()]);
    debugDefaultTargetPlatformOverride = null;
    expect(store.subscriptions, 1);
    expect(Purchases.state.value, StoreState.ready);
    expect(Purchases.product?.price, '₩4,400');
  });

  tearDownAll(store.updates.close);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    events.clear();
    params.clear();
    completed.clear();
    store.starts = 0;
    store.canStart = true;
    store.onRestore = null;
    Analytics.logTap = (name, values) {
      events.add(name);
      params.add(values);
    };
  });

  tearDown(() {
    Analytics.logTap = null;
    Ads.removed.value = false;
    Purchases.state.value = StoreState.ready;
  });

  test('one purchase at a time, grant and complete exactly once', () async {
    await Purchases.buy();
    await Purchases.buy();
    expect(store.starts, 1);
    expect(Purchases.state.value, StoreState.busy);
    final purchase = _purchase(PurchaseStatus.purchased);
    await handle(purchase);
    expect(Ads.enabled, isFalse);
    expect(events, ['iap_start', 'iap_success']);
    expect(completed, [purchase]);
    expect(Purchases.state.value, StoreState.ready);
  });

  test('restore grants and completes without counting a new sale', () async {
    final purchase = _purchase(PurchaseStatus.restored);
    await handle(purchase);
    expect(Ads.enabled, isFalse);
    expect(completed, [purchase]);
    expect(events, isEmpty);
  });

  test('a canceled purchase leaves ads enabled', () async {
    await handle(_purchase(PurchaseStatus.canceled));
    expect(Ads.enabled, isTrue);
    expect(events, ['iap_cancel']);
  });

  test('Play cancellation without an order releases an active buy', () async {
    await Purchases.buy();
    await handle(
        _purchase(PurchaseStatus.canceled, id: '', needsCompletion: false));
    expect(events, ['iap_start', 'iap_cancel']);
    expect(Purchases.state.value, StoreState.ready);
    expect(Ads.enabled, isTrue);
  });

  test('a store error reports only its code', () async {
    final purchase = _purchase(PurchaseStatus.error)
      ..error = IAPError(source: 'store', code: 'network', message: 'offline');
    await handle(purchase);
    expect(Ads.enabled, isTrue);
    expect(events, ['iap_fail']);
    expect(params.single, {'error_code': 'network'});
  });

  test('pending grants nothing and completes only when requested', () async {
    await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
    expect(completed, isEmpty);
    final pending = _purchase(PurchaseStatus.pending);
    await handle(pending);
    expect(completed, [pending]);
    expect(Purchases.state.value, StoreState.pending);
    expect(Ads.enabled, isTrue);
    expect(events, isEmpty);
  });

  test('unpaid Play orders returned by restore stay pending', () async {
    const order = PurchaseWrapper(
      orderId: '',
      packageName: 'echomic',
      purchaseTime: 0,
      purchaseToken: 'pending',
      signature: '',
      products: [Purchases.productId],
      isAutoRenewing: false,
      originalJson: '',
      isAcknowledged: false,
      purchaseState: PurchaseStateWrapper.pending,
    );
    final purchase = GooglePlayPurchaseDetails.fromPurchase(order).single
      ..status = PurchaseStatus.restored;
    await handle(purchase);
    expect(Ads.enabled, isTrue);
    expect(Purchases.state.value, StoreState.pending);
    expect(completed, isEmpty);
  });

  test('unrelated products are completed without granting or logging',
      () async {
    final other = _purchase(PurchaseStatus.purchased, id: 'other');
    await handle(other);
    expect(completed, [other]);
    expect(Ads.enabled, isTrue);
    expect(events, isEmpty);
  });

  test('failed billing launch allows a retry', () async {
    store.canStart = false;
    await Purchases.buy();
    expect(Purchases.state.value, StoreState.ready);
    expect(events, ['iap_start', 'iap_fail']);
    expect(Ads.enabled, isTrue);
  });

  test('restore catches an update before the platform call returns', () async {
    store.onRestore = () async {
      store.updates
          .add([_purchase(PurchaseStatus.restored, needsCompletion: false)]);
      await Future<void>.delayed(Duration.zero);
    };
    expect(await Purchases.restore(), 'restored');
    expect(Ads.enabled, isFalse);
    expect(events, ['iap_restore']);
    expect(params.single,
        {'restore_result': 'restored', 'restore_trigger': 'button'});
    expect(Purchases.state.value, StoreState.ready);
  });

  testWidgets('unrelated restores time out after five seconds', (tester) async {
    String? result;
    final restore = Purchases.restore().then((value) => result = value);
    await tester.pump();
    await handle(_purchase(PurchaseStatus.restored, id: 'other'));
    await tester.pump(const Duration(seconds: 4));
    expect(result, isNull);
    expect(Purchases.state.value, StoreState.busy);
    await tester.pump(const Duration(seconds: 1));
    expect(await restore, 'none');
    expect(Ads.enabled, isTrue);
    expect(
        params.single, {'restore_result': 'none', 'restore_trigger': 'button'});
    expect(Purchases.state.value, StoreState.ready);
  });

  test('a restore exception preserves entitlement and releases busy state',
      () async {
    Ads.removed.value = true;
    store.onRestore = () async => throw StateError('offline');
    expect(await Purchases.restore(), 'error');
    expect(Ads.enabled, isFalse);
    expect(params.single,
        {'restore_result': 'error', 'restore_trigger': 'button'});
    expect(Purchases.state.value, StoreState.ready);
  });
}
