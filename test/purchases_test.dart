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

class _Store extends InAppPurchasePlatform
    implements InAppPurchaseAndroidPlatform {
  final updates = StreamController<List<PurchaseDetails>>.broadcast();
  int subscriptions = 0;
  int starts = 0;
  bool canStart = true;
  bool available = true;
  bool listingFails = false;
  int queries = 0;
  int restores = 0;
  final acknowledgments = <PurchaseDetails>[];
  final responses = <BillingResponse>[];
  Future<void> Function()? onRestore;

  @override
  Stream<List<PurchaseDetails>> get purchaseStream {
    subscriptions++;
    return updates.stream;
  }

  @override
  Future<bool> isAvailable() async => available;

  @override
  BillingClientManager get billingClientManager => throw UnimplementedError();

  @override
  Future<String> getCountryCode() => throw UnimplementedError();

  @override
  Future<BillingResultWrapper> completePurchase(
      PurchaseDetails purchase) async {
    acknowledgments.add(purchase);
    return BillingResultWrapper(
      responseCode:
          responses.isEmpty ? BillingResponse.ok : responses.removeAt(0),
    );
  }

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async {
    queries++;
    if (listingFails) throw StateError('listing offline');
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
    restores++;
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

GooglePlayPurchaseDetails _playRestore(PurchaseStateWrapper state) {
  final order = PurchaseWrapper(
    orderId: '',
    packageName: 'echomic',
    purchaseTime: 0,
    purchaseToken: 'test-token',
    signature: '',
    products: const [Purchases.productId],
    isAutoRenewing: false,
    originalJson: '',
    isAcknowledged: false,
    purchaseState: state,
  );
  return GooglePlayPurchaseDetails.fromPurchase(order).single
    ..status = PurchaseStatus.restored;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = _Store();
  final events = <String>[];
  final params = <Map<String, Object>>[];
  final completed = <PurchaseDetails>[];
  late ProductDetails product;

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
    product = Purchases.product!;
  });

  tearDownAll(store.updates.close);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    events.clear();
    params.clear();
    completed.clear();
    store.starts = 0;
    store.canStart = true;
    store.available = true;
    store.listingFails = false;
    store.queries = 0;
    store.restores = 0;
    store.acknowledgments.clear();
    store.responses.clear();
    store.onRestore = null;
    Analytics.logTap = (name, values) {
      events.add(name);
      params.add(values);
    };
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    Analytics.logTap = null;
    Ads.removed.value = false;
    Purchases.product = product;
    Purchases.state.value = StoreState.ready;
  });

  Future<void> launch(TargetPlatform platform) async {
    Purchases.product = null;
    Purchases.state.value = StoreState.loading;
    debugDefaultTargetPlatformOverride = platform;
    try {
      await Purchases.init();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  test('Android launch completes a paid order even after entitlement was saved',
      () async {
    Ads.removed.value = true;
    final order = _playRestore(PurchaseStateWrapper.purchased);
    store.onRestore = () async => store.updates.add([order]);
    await launch(TargetPlatform.android);
    await Future<void>.delayed(Duration.zero);
    expect(store.restores, 1);
    expect(store.acknowledgments, [order]);
    expect(Ads.enabled, isFalse);
    expect(store.subscriptions, 1);
    expect(events, isEmpty);
  });

  testWidgets('Play retries non-OK acknowledgments and stops at OK',
      (tester) async {
    final order = _playRestore(PurchaseStateWrapper.purchased);
    store.responses.addAll([BillingResponse.networkError, BillingResponse.ok]);
    final completion = Purchases.handle(order);
    await tester.pump();
    expect(store.acknowledgments, [order]);
    await tester.pump(const Duration(seconds: 1));
    expect(store.acknowledgments, [order, order]);
    await tester.pump(const Duration(seconds: 3));
    await completion;
    expect(store.acknowledgments, hasLength(2));
  });

  testWidgets('concurrent Play deliveries share one bounded retry sequence',
      (tester) async {
    final order = _playRestore(PurchaseStateWrapper.purchased);
    store.responses.addAll(List.filled(3, BillingResponse.serviceUnavailable));
    final deliveries = Future.wait([
      Purchases.handle(order),
      Purchases.handle(order),
    ]);
    await tester.pump();
    expect(store.acknowledgments, hasLength(1));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 2));
    await deliveries;
    expect(store.acknowledgments, hasLength(3));
    // Later delivery of the unacknowledged order must be able to try again.
    await Purchases.handle(order);
    expect(store.acknowledgments, hasLength(4));
  });

  test('offline launch can restore after reconnecting without a restart',
      () async {
    store.available = false;
    await launch(TargetPlatform.android);
    expect(Purchases.state.value, StoreState.unavailable);
    store.available = true;
    store.onRestore = () async {
      store.updates
          .add([_purchase(PurchaseStatus.restored, needsCompletion: false)]);
    };
    expect(await Purchases.restore(), 'restored');
    expect(store.queries, 1);
    expect(Purchases.state.value, StoreState.ready);
    expect(Ads.enabled, isFalse);
  });

  test('product lookup failures do not block restore or later init', () async {
    store.listingFails = true;
    store.onRestore = () async => store.updates.add([]);
    await launch(TargetPlatform.android);
    expect(Purchases.state.value, StoreState.unavailable);
    expect(store.restores, 1);
    expect(await Purchases.restore(), 'none');
    expect(store.restores, 2);
    store.listingFails = false;
    await Purchases.init();
    expect(Purchases.state.value, StoreState.ready);
    expect(Purchases.product?.id, Purchases.productId);
    expect(store.subscriptions, 1);
  });

  test('empty restore clears a lapsed pending order and permits a new buy',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await Purchases.buy();
    await handle(_playRestore(PurchaseStateWrapper.pending));
    store.onRestore = () async => store.updates.add([]);
    expect(await Purchases.restore(), 'none');
    expect(Purchases.state.value, StoreState.ready);
    await Purchases.buy();
    expect(store.starts, 2);
    await handle(_purchase(PurchaseStatus.canceled));
  });

  test('a failed recheck keeps the pending order until the next resume',
      () async {
    await handle(_playRestore(PurchaseStateWrapper.pending));
    store.onRestore = () async => store.updates.addError(StateError('offline'));
    expect(await Purchases.restore(), 'error');
    expect(Purchases.state.value, StoreState.pending);
    store.onRestore = () async => store.updates.add([]);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await Purchases.init();
    expect(Purchases.state.value, StoreState.ready);
    expect(store.subscriptions, 1);
  });

  test('iOS launch silently restores and logs the launch trigger', () async {
    store.onRestore = () async {
      store.updates
          .add([_purchase(PurchaseStatus.restored, needsCompletion: false)]);
    };
    await launch(TargetPlatform.iOS);
    expect(store.restores, 1);
    expect(Ads.enabled, isFalse);
    expect(events, ['iap_restore']);
    expect(params.single,
        {'restore_result': 'restored', 'restore_trigger': 'launch'});
  });

  test('empty iOS restore returns without the five-second fallback', () async {
    store.onRestore = () async => store.updates.add([]);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await Purchases.restore().timeout(const Duration(seconds: 1));
    expect(
        params.single, {'restore_result': 'none', 'restore_trigger': 'button'});
  });

  test('a replayed purchase is attributed to restore instead of a sale',
      () async {
    await handle(_purchase(PurchaseStatus.purchased));
    expect(Ads.enabled, isFalse);
    expect(events, ['iap_restore']);
    expect(params.single,
        {'restore_result': 'restored', 'restore_trigger': 'launch'});
  });

  test('a pending local payment is counted as a sale exactly once', () async {
    await Purchases.buy();
    await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
    expect(Purchases.state.value, StoreState.pending);
    final paid = _purchase(PurchaseStatus.purchased);
    await handle(paid);
    expect(Purchases.state.value, StoreState.ready);
    expect(Ads.enabled, isFalse);
    expect(completed, [paid]);
    await handle(paid);
    expect(events, ['iap_start', 'iap_success']);
  });

  test('a purchased update during resume finishes the pending local sale',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await Purchases.buy();
    await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
    store.onRestore = () async {
      await handle(_purchase(PurchaseStatus.purchased));
    };
    await Purchases.init().timeout(const Duration(seconds: 1));
    expect(Purchases.state.value, StoreState.ready);
    expect(events, ['iap_start', 'iap_success']);
  });

  test('Play re-query matches a paid order to the pending local token',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await Purchases.buy();
    await handle(_playRestore(PurchaseStateWrapper.pending));
    store.onRestore =
        () => handle(_playRestore(PurchaseStateWrapper.purchased));
    await Purchases.init();
    expect(Purchases.state.value, StoreState.ready);
    expect(events, ['iap_start', 'iap_success']);
  });

  test('iOS empty resume preserves Ask to Buy and blocks a duplicate request',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await Purchases.buy();
    await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
    store.onRestore = () async => store.updates.add([]);
    await Purchases.init();
    expect(Purchases.state.value, StoreState.pending);
    await Purchases.buy();
    expect(store.starts, 1);
    expect(events, ['iap_start']);
    await handle(_purchase(PurchaseStatus.purchased));
    expect(events, ['iap_start', 'iap_success']);
  });

  for (final status in [PurchaseStatus.canceled, PurchaseStatus.error]) {
    test('a $status ends the local buy before another device pays', () async {
      await Purchases.buy();
      await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
      await handle(_purchase(status));
      await handle(_purchase(PurchaseStatus.purchased));
      expect(events.last, 'iap_restore');
      expect(events, isNot(contains('iap_success')));
    });
  }

  test('a declined Ask to Buy during resume releases the pending state',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await Purchases.buy();
    await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
    store.onRestore = () => handle(_purchase(PurchaseStatus.canceled));
    await Purchases.init();
    expect(Purchases.state.value, StoreState.ready);
    expect(events, ['iap_start', 'iap_cancel']);
  });

  test('an owned iOS launch is silent but a button restore still logs',
      () async {
    Ads.removed.value = true;
    store.onRestore = () => handle(_purchase(PurchaseStatus.restored));
    await launch(TargetPlatform.iOS);
    expect(store.restores, 1);
    expect(events, isEmpty);
    expect(await Purchases.restore(), 'restored');
    expect(events, ['iap_restore']);
    expect(params.single,
        {'restore_result': 'restored', 'restore_trigger': 'button'});
  });

  test('a purchased update during button restore counts only that restore',
      () async {
    store.onRestore = () async {
      store.updates
          .add([_purchase(PurchaseStatus.purchased, needsCompletion: false)]);
    };
    expect(await Purchases.restore(), 'restored');
    expect(events, ['iap_restore']);
    expect(params.single,
        {'restore_result': 'restored', 'restore_trigger': 'button'});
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
    final purchase = _playRestore(PurchaseStateWrapper.pending);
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
