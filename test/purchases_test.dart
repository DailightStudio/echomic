import 'dart:async';

import 'package:echomic/ads.dart';
import 'package:echomic/analytics.dart';
import 'package:echomic/purchases.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _PlayClient extends Fake implements BillingClient {
  bool ready = true;
  int connections = 0;
  int launches = 0;
  String? launchedProduct;
  Future<void> Function()? onConnect;
  Future<void> Function()? onLaunch;
  BillingResponse response = BillingResponse.ok;

  @override
  Future<bool> isReady() async => ready;

  @override
  Future<BillingResultWrapper> startConnection({
    required OnBillingServiceDisconnected onBillingServiceDisconnected,
    BillingChoiceMode billingChoiceMode = BillingChoiceMode.playBillingOnly,
    Object? pendingPurchasesParams,
  }) async {
    connections++;
    await onConnect?.call();
    return BillingResultWrapper(
        responseCode:
            ready ? BillingResponse.ok : BillingResponse.serviceUnavailable);
  }

  @override
  Future<void> endConnection() async {}

  @override
  Future<BillingResultWrapper> launchBillingFlow({
    required String product,
    String? offerToken,
    String? accountId,
    String? obfuscatedProfileId,
    String? oldProduct,
    String? purchaseToken,
    ReplacementMode? replacementMode,
  }) async {
    launchedProduct = product;
    launches++;
    await onLaunch?.call();
    return BillingResultWrapper(
        responseCode: ready ? response : BillingResponse.serviceDisconnected);
  }
}

class _Store extends InAppPurchasePlatform
    implements InAppPurchaseAndroidPlatform {
  final checkout = _PlayClient();
  final updates = StreamController<List<PurchaseDetails>>.broadcast();
  int subscriptions = 0;
  int starts = 0;
  String? startedProduct;
  bool canStart = true;
  bool listingFails = false;
  int queries = 0;
  int restores = 0;
  final acknowledgments = <PurchaseDetails>[];
  final responses = <BillingResponse>[];
  Future<bool> Function()? onBuy;
  Future<bool> Function()? onAvailable;
  Future<void> Function()? onQuery;
  Future<void> Function()? onComplete;
  Future<void> Function()? onRestore;

  @override
  Stream<List<PurchaseDetails>> get purchaseStream {
    subscriptions++;
    return updates.stream;
  }

  @override
  Future<bool> isAvailable() =>
      onAvailable?.call() ??
      billingClientManager
          .runWithClientNonRetryable((client) => client.isReady());

  @override
  late final billingClientManager =
      BillingClientManager(billingClientFactory: (_, __) => checkout);

  Future<void> close() async {
    billingClientManager.dispose();
    await updates.close();
  }

  @override
  Future<String> getCountryCode() => throw UnimplementedError();

  @override
  Future<BillingResultWrapper> completePurchase(
      PurchaseDetails purchase) async {
    acknowledgments.add(purchase);
    await onComplete?.call();
    return BillingResultWrapper(
      responseCode:
          responses.isEmpty ? BillingResponse.ok : responses.removeAt(0),
    );
  }

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async {
    queries++;
    await onQuery?.call();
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
    startedProduct = purchaseParam.productDetails.id;
    starts++;
    return onBuy == null ? canStart : await onBuy!();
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
  int? time,
}) {
  return PurchaseDetails(
    productID: id,
    verificationData: PurchaseVerificationData(
      localVerificationData: '',
      serverVerificationData: '',
      source: '',
    ),
    transactionDate: time?.toString(),
    status: status,
  )..pendingCompletePurchase = needsCompletion;
}

GooglePlayPurchaseDetails _playRestore(PurchaseStateWrapper state,
    {String token = 'test-token', int time = 0}) {
  final order = PurchaseWrapper(
    orderId: '',
    packageName: 'echomic',
    purchaseTime: time,
    purchaseToken: token,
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
  late _Store store;
  final events = <String>[];
  final params = <Map<String, Object>>[];
  final completed = <PurchaseDetails>[];
  late ProductDetails product;

  Future<void> handle(PurchaseDetails purchase) => Purchases.handle(
        purchase,
        complete: (order) async => completed.add(order),
      );

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    // Avoid registering a native billing platform in the Flutter test runner.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    InAppPurchasePlatform.instance = store = _Store();
    await Future.wait([Purchases.init(), Purchases.init()]);
    debugDefaultTargetPlatformOverride = null;
    expect(store.subscriptions, 1);
    expect(Purchases.state.value, StoreState.ready);
    expect(Purchases.product?.price, '₩4,400');
    product = Purchases.product!;
    await Purchases.resetForTesting();
    await store.close();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    Purchases.product = product;
    Purchases.state.value = StoreState.ready;
    InAppPurchasePlatform.instance = store = _Store();
    events.clear();
    params.clear();
    completed.clear();
    Analytics.logTap = (name, values) {
      events.add(name);
      params.add(values);
    };
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    Analytics.logTap = null;
    Ads.removed.value = false;
    await Purchases.resetForTesting();
    await store.close();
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

  void emptyRestore() {
    store.onRestore = () async => store.updates.add([]);
  }

  final start = DateTime.utc(2026, 12, 17);
  final started = start.millisecondsSinceEpoch;
  void elapsed(Duration duration) {
    Purchases.nowForTesting = start.add(duration);
  }

  test('unavailable billing rejects restore before lookup and permits retry',
      () async {
    store.checkout.ready = false;
    Purchases.product = null;
    expect(await Purchases.restore(), 'error');
    expect(Purchases.state.value, StoreState.unavailable);
    expect(store.queries, 0);
    expect(store.restores, 0);
    store.checkout.ready = true;
    emptyRestore();
    expect(await Purchases.restore(), 'none');
    expect(Purchases.state.value, StoreState.ready);
  });

  for (final call in ['availability', 'product', 'restore']) {
    testWidgets('a stalled $call call cannot lock restore', (tester) async {
      emptyRestore();
      switch (call) {
        case 'availability':
          store.onAvailable = () => Completer<bool>().future;
        case 'product':
          Purchases.product = null;
          store.onQuery = () => Completer<void>().future;
        case 'restore':
          store.onRestore = () => Completer<void>().future;
      }
      String? result;
      final request = Purchases.restore().then((value) => result = value);
      await tester.pump();
      expect(Purchases.state.value, StoreState.busy);
      await tester.pump(const Duration(seconds: 11));
      expect(result, call == 'product' ? 'none' : 'error');
      expect(Purchases.state.value, isNot(StoreState.busy));
      await request;
      store.onAvailable = null;
      store.onQuery = null;
      emptyRestore();
      expect(await Purchases.restore(), 'none');
    });
  }

  testWidgets('button restore waits for initialization and resume joins it',
      (tester) async {
    final listing = Completer<void>();
    final response = Completer<void>();
    Purchases.product = null;
    Purchases.state.value = StoreState.loading;
    store.onQuery = () => listing.future;
    store.onRestore = () async {
      if (store.restores == 2) await response.future;
      store.updates.add([]);
    };
    final launch = Purchases.init();
    await tester.pump();
    String? result;
    final button = Purchases.restore().then((value) => result = value);
    await tester.pump();
    expect(store.restores, 0);
    expect(result, isNull);
    listing.complete();
    await tester.pump();
    await launch;
    expect(store.restores, 2);
    final resume = Purchases.init();
    await tester.pump();
    expect(store.restores, 2);
    expect(await Purchases.restore(), 'error');
    response.complete();
    await tester.pump();
    await resume;
    expect(await button, 'none');
    expect(events, ['iap_restore']);
  });

  testWidgets('silent Ask to Buy decline expires without a store callback',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await Purchases.buy();
      await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
      emptyRestore();
      await Purchases.init();
      expect(Purchases.state.value, StoreState.pending);
      await tester.pump(const Duration(hours: 23));
      await Purchases.init();
      expect(Purchases.state.value, StoreState.pending);
      await tester.pump(const Duration(hours: 1, seconds: 1));
      expect(Purchases.state.value, StoreState.ready);
      await Purchases.buy();
      expect(store.starts, 2);
      await handle(_purchase(PurchaseStatus.canceled));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('late delivery cannot satisfy the next restore waiter',
      (tester) async {
    final save = Completer<void>();
    late Future<void> delivery;
    store.onRestore = () async {
      delivery = Purchases.handle(
        _purchase(PurchaseStatus.restored, needsCompletion: false),
        grant: () => save.future,
      );
    };
    final first = Purchases.restore();
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(await first, 'none');

    store.onRestore = null;
    String? result;
    final second = Purchases.restore().then((value) => result = value);
    await tester.pump();
    save.complete();
    await tester.pump();
    await delivery;
    expect(result, isNull);
    store.updates.add([]);
    await tester.pump();
    expect(await second, 'none');
  });

  test('iOS approval first delivered as restored counts as one local sale',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await Purchases.buy();
    await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
    store.onRestore = () => handle(_purchase(PurchaseStatus.restored));
    await Purchases.init();
    expect(events, ['iap_start', 'iap_success']);
    expect(Ads.enabled, isFalse);
  });

  for (final pending in [false, true]) {
    test('a local order survives process restart (pending: $pending)',
        () async {
      await Purchases.buy();
      if (pending) await handle(_playRestore(PurchaseStateWrapper.pending));
      await Purchases.resetForTesting();
      store.onRestore =
          () => handle(_playRestore(PurchaseStateWrapper.purchased));
      await launch(TargetPlatform.android);
      expect(events, ['iap_start', 'iap_success']);
      expect(Ads.enabled, isFalse);
      await Purchases.resetForTesting();
      Ads.removed.value = false;
      await launch(TargetPlatform.android);
      expect(events, ['iap_start', 'iap_success', 'iap_restore']);
    });
  }

  test('a persisted Play token cannot claim a different order', () async {
    await Purchases.buy();
    await handle(_playRestore(PurchaseStateWrapper.pending));
    await Purchases.resetForTesting();
    store.onRestore = () => handle(
        _playRestore(PurchaseStateWrapper.purchased, token: 'different'));
    await launch(TargetPlatform.android);
    expect(events, ['iap_start', 'iap_restore']);
  });

  test(
      'a released Play order cannot claim an undated delivery of another token',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await Purchases.buy();
    await handle(_playRestore(PurchaseStateWrapper.pending));
    emptyRestore();
    await Purchases.init();
    expect(Purchases.state.value, StoreState.ready);
    await handle(_playRestore(PurchaseStateWrapper.purchased, token: 'other')
      ..status = PurchaseStatus.purchased);
    expect(events, ['iap_start', 'iap_restore']);
    Ads.removed.value = false;
    await Purchases.buy();
    await handle(_playRestore(PurchaseStateWrapper.purchased, token: 'new'));
    expect(events.last, 'iap_success');
  });

  test('Play purchase errors carry the actual billing response', () async {
    final failed = _purchase(PurchaseStatus.error)
      ..error = IAPError(
          source: 'google_play',
          code: 'purchase_error',
          message: 'BillingResponse.networkError');
    await handle(failed);
    expect(params.single, {'error_code': 'networkError'});
    failed.error = IAPError(
        source: 'google_play', code: 'purchase_error', message: 'private text');
    await handle(failed);
    expect(params.last, {'error_code': 'purchase_error'});
  });

  test('store exception codes are bounded and sanitized', () async {
    store.onBuy = () async => throw PlatformException(code: 'x! ' * 50);
    await Purchases.buy();
    expect(
        params.last['error_code'], matches(RegExp(r'^[a-zA-Z0-9_.-]{1,40}$')));
    expect(Purchases.state.value, StoreState.ready);
  });

  void usePlayProduct() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    Purchases.product = GooglePlayProductDetails.fromProductDetails(
      const ProductDetailsWrapper(
        description: '',
        name: 'remove ads',
        productId: Purchases.productId,
        productType: ProductType.inapp,
        title: 'remove ads',
        oneTimePurchaseOfferDetails: OneTimePurchaseOfferDetailsWrapper(
            formattedPrice: '₩4,400',
            priceAmountMicros: 4400000000,
            priceCurrencyCode: 'KRW'),
      ),
    ).single;
  }

  for (final button in [false, true]) {
    test('Play reconnects after failed setup (restore button: $button)',
        () async {
      final client = store.checkout..ready = false;
      await launch(TargetPlatform.android);
      expect(Purchases.state.value, StoreState.unavailable);
      expect(client.connections, 2); // Initial setup and exactly one retry.
      expect(store.queries, 0);
      expect(store.restores, 0);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      client.onConnect = () async => client.ready = true;
      emptyRestore();
      if (button) {
        expect(await Purchases.restore(), 'none');
      } else {
        await Purchases.init();
      }
      expect(client.connections, 3);
      expect(store.queries, 1);
      expect(store.restores, 1);
      expect(Purchases.state.value, StoreState.ready);
    });
  }

  testWidgets('Play setup retry times out once and releases restore',
      (tester) async {
    final reconnect = Completer<void>();
    final client = store.checkout..ready = false;
    expect(await store.isAvailable(), isFalse);
    client.onConnect = () => reconnect.future;
    String? result;
    final request = Purchases.restore().then((value) => result = value);
    await tester.pump();
    expect(client.connections, 2);
    await tester.pump(const Duration(seconds: 10));
    expect(result, 'error');
    expect(Purchases.state.value, StoreState.ready);
    reconnect.complete();
    await tester.pump();
    await request;
    expect(client.connections, 2);
    expect(store.restores, 0);
  });

  test('Play reconnects and opens one sheet after a drop following listing',
      () async {
    usePlayProduct();
    expect(await store.isAvailable(), isTrue);
    final client = store.checkout..ready = false;
    client.onConnect = () async => client.ready = true;
    await Purchases.buy();
    expect(client.connections, 2);
    expect(client.launches, 2); // Disconnected, then OK.
    expect(client.launchedProduct, Purchases.productId);
    expect(Purchases.state.value, StoreState.busy);
    await handle(_playRestore(PurchaseStateWrapper.purchased));
    expect(events, ['iap_start', 'iap_success']);
  });

  testWidgets('a timed out Play reconnect cannot open a late sheet',
      (tester) async {
    usePlayProduct();
    try {
      expect(await store.isAvailable(), isTrue);
      final reconnect = Completer<void>();
      final client = store.checkout..ready = false;
      client.onConnect = () => reconnect.future;
      var returned = false;
      final buy = Purchases.buy().then((_) => returned = true);
      await tester.pump();
      expect(client.connections, 2);
      await tester.pump(const Duration(seconds: 10));
      expect(returned, isTrue);
      expect(Purchases.state.value, StoreState.ready);
      expect(params.last, {'error_code': 'timeout'});
      client.ready = true;
      reconnect.complete();
      await tester.pump();
      await buy;
      expect(client.launches, 1);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('a slow native Play launch can still deliver a paid order',
      (tester) async {
    usePlayProduct();
    try {
      elapsed(Duration.zero);
      store.checkout.onLaunch = () => Completer<void>().future;
      final buy = Purchases.buy();
      await tester.pump();
      await tester.pump(const Duration(seconds: 10));
      expect(Purchases.state.value, StoreState.ready);
      await buy;
      expect(events, ['iap_start']);
      await handle(
          _playRestore(PurchaseStateWrapper.purchased, time: started + 11000));
      expect(events, ['iap_start', 'iap_success']);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('Play billing launch retains itemAlreadyOwned and restores ownership',
      () async {
    usePlayProduct();
    store.checkout.response = BillingResponse.itemAlreadyOwned;
    store.onRestore =
        () => handle(_playRestore(PurchaseStateWrapper.purchased));
    await Purchases.buy();
    expect(events, ['iap_start', 'iap_fail', 'iap_restore']);
    expect(params[1], {'error_code': 'itemAlreadyOwned'});
    expect(store.restores, 1);
    expect(Ads.enabled, isFalse);
  });

  test('an already-owned error alone cannot grant without a matching restore',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    emptyRestore();
    await Purchases.buy();
    final failed =
        _purchase(PurchaseStatus.error, id: '', needsCompletion: false)
          ..error = IAPError(
              source: 'google_play',
              code: 'purchase_error',
              message: 'BillingResponse.itemAlreadyOwned');
    await handle(failed);
    expect(store.restores, 1);
    expect(Purchases.state.value, StoreState.ready);
    expect(Ads.enabled, isTrue);
  });

  test('resume exits a checkout with no callback and no owned item', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    emptyRestore();
    await Purchases.buy();
    await handle(
        _purchase(PurchaseStatus.purchased, id: '', needsCompletion: false));
    expect(Ads.enabled, isTrue);
    await Purchases.init();
    expect(store.restores, 1);
    expect(Purchases.state.value, StoreState.ready);
    await handle(_purchase(PurchaseStatus.purchased));
    expect(events.last, 'iap_restore');
  });

  test('failed resume query also releases a checkout without a callback',
      () async {
    await Purchases.buy();
    store.checkout.ready = false;
    await Purchases.init();
    expect(Purchases.state.value, StoreState.ready);
    await handle(_purchase(PurchaseStatus.purchased));
    expect(events.last, 'iap_restore');
  });

  for (final hanging in [false, true]) {
    testWidgets('checkout times out without resume (hanging: $hanging)',
        (tester) async {
      if (hanging) store.onBuy = () => Completer<bool>().future;
      var returned = false;
      final buy = Purchases.buy().then((_) => returned = true);
      await tester.pump();
      expect(store.startedProduct, Purchases.productId);
      expect(Purchases.state.value, StoreState.busy);
      await tester.pump(const Duration(minutes: 2, seconds: 1));
      expect(returned, isTrue);
      expect(Purchases.state.value, StoreState.ready);
      expect(events, ['iap_start']);
      await buy;
    });
  }

  testWidgets('slow Play checkout logs the sale once and still acknowledges',
      (tester) async {
    elapsed(Duration.zero);
    await Purchases.buy();
    await tester.pump(const Duration(minutes: 3));
    expect(Purchases.state.value, StoreState.ready);
    final sale = _playRestore(PurchaseStateWrapper.purchased,
        time: started + const Duration(minutes: 3).inMilliseconds)
      ..status = PurchaseStatus.purchased;
    await Purchases.handle(sale);
    expect(store.acknowledgments, [sale]);
    expect(Ads.enabled, isFalse);
    await handle(sale);
    expect(events, ['iap_start', 'iap_success']);
  });

  testWidgets('slow Play cancel without a product ends the attempt',
      (tester) async {
    elapsed(Duration.zero);
    await Purchases.buy();
    await tester.pump(const Duration(minutes: 3));
    await handle(_purchase(PurchaseStatus.canceled, id: ''));
    expect(events, ['iap_start', 'iap_cancel']);
    await Purchases.resetForTesting();
    store.onRestore = () =>
        handle(_playRestore(PurchaseStateWrapper.purchased, time: started + 1));
    await launch(TargetPlatform.android);
    expect(events.last, 'iap_restore');
  });

  for (final offline in [false, true]) {
    test('iOS sale after a resume unlock survives restart (offline: $offline)',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      elapsed(Duration.zero);
      await Purchases.buy();
      emptyRestore();
      store.checkout.ready = !offline;
      await Purchases.init();
      expect(Purchases.state.value, StoreState.ready);
      expect(events, ['iap_start']);
      await Purchases.resetForTesting();
      elapsed(const Duration(minutes: 5));
      store.checkout.ready = true;
      store.onRestore = () =>
          handle(_purchase(PurchaseStatus.restored, time: started + 1000));
      await launch(TargetPlatform.iOS);
      expect(events, ['iap_start', 'iap_success']);
    });
  }

  test('iOS attributes a sale when the device clock is 30 seconds ahead',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    elapsed(const Duration(seconds: 30));
    await Purchases.buy();
    await handle(_purchase(PurchaseStatus.purchased, time: started + 8000));
    expect(events, ['iap_start', 'iap_success']);
  });

  test('iOS restores a transaction older than the clock allowance', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    elapsed(Duration.zero);
    await Purchases.buy();
    await handle(_purchase(PurchaseStatus.purchased,
        time: started - const Duration(minutes: 10).inMilliseconds - 1));
    expect(events, ['iap_start', 'iap_restore']);
    expect(Ads.enabled, isFalse);
  });

  test('Play tracks a locked checkout and the same token despite clock skew',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    elapsed(const Duration(minutes: 11));
    await Purchases.buy();
    await handle(
        _playRestore(PurchaseStateWrapper.pending, time: started + 8000));
    await Purchases.resetForTesting();
    elapsed(const Duration(hours: 25));
    store.onRestore = () => handle(
        _playRestore(PurchaseStateWrapper.purchased, time: started + 8000));
    await launch(TargetPlatform.android);
    expect(events, ['iap_start', 'iap_success']);
  });

  for (final older in [false, true]) {
    testWidgets('late Play pending checks the attempt time (older: $older)',
        (tester) async {
      elapsed(Duration.zero);
      await Purchases.buy();
      await tester.pump(const Duration(minutes: 3));
      await handle(_playRestore(PurchaseStateWrapper.pending,
          time: older
              ? started - const Duration(minutes: 10).inMilliseconds - 1
              : started));
      expect(Purchases.state.value, StoreState.pending);
      await Purchases.resetForTesting();
      elapsed(const Duration(hours: 25));
      store.onRestore = () => handle(
          _playRestore(PurchaseStateWrapper.purchased, time: started + 1));
      await launch(TargetPlatform.android);
      expect(events, ['iap_start', older ? 'iap_restore' : 'iap_success']);
    });
  }

  testWidgets('Play payment after the 24 hour timer is found on resume',
      (tester) async {
    elapsed(Duration.zero);
    await Purchases.buy();
    await handle(_playRestore(PurchaseStateWrapper.pending, time: started));
    await tester.pump(const Duration(hours: 24));
    expect(Purchases.state.value, StoreState.ready);
    store.onRestore = () =>
        handle(_playRestore(PurchaseStateWrapper.purchased, time: started + 1));
    await Purchases.init();
    expect(store.restores, 1);
    expect(events, ['iap_start', 'iap_success']);
  });

  test('Play pending after an empty query regains only the remaining time',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    elapsed(Duration.zero);
    await Purchases.buy();
    final order = _playRestore(PurchaseStateWrapper.pending, time: started);
    await handle(order);
    emptyRestore();
    await Purchases.init();
    expect(Purchases.state.value, StoreState.ready);
    elapsed(const Duration(hours: 23));
    store.onRestore = () => handle(order);
    await Purchases.init();
    expect(Purchases.state.value, StoreState.pending);
    elapsed(const Duration(hours: 24));
    await Purchases.init();
    expect(Purchases.state.value, StoreState.ready);
    await handle(_playRestore(PurchaseStateWrapper.purchased,
        time: started + const Duration(hours: 25).inMilliseconds));
    expect(events, ['iap_start', 'iap_success']);
  });

  testWidgets('late Ask to Buy blocks a second request across restart',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      elapsed(Duration.zero);
      store.onBuy = () => Completer<bool>().future;
      final buy = Purchases.buy();
      await tester.pump();
      await tester.pump(const Duration(minutes: 3));
      await buy;
      expect(Purchases.state.value, StoreState.ready);
      elapsed(const Duration(minutes: 3));
      await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
      expect(Purchases.state.value, StoreState.pending);
      await Purchases.resetForTesting();
      elapsed(const Duration(minutes: 4));
      emptyRestore();
      await Purchases.init();
      expect(Purchases.state.value, StoreState.pending);
      await Purchases.buy();
      expect(store.starts, 1);
      await handle(_purchase(PurchaseStatus.purchased, time: started + 1));
      expect(events, ['iap_start', 'iap_success']);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('iOS deferral without a local marker still blocks duplicate requests',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
    await Purchases.resetForTesting();
    emptyRestore();
    await Purchases.init();
    await Purchases.buy();
    expect(Purchases.state.value, StoreState.pending);
    expect(store.starts, 0);
    await handle(_purchase(PurchaseStatus.purchased));
    expect(events, ['iap_restore']);
  });

  test('Ask to Buy expires by original wall time even with suspended timers',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    elapsed(Duration.zero);
    await Purchases.buy();
    elapsed(const Duration(minutes: 4));
    await handle(_purchase(PurchaseStatus.pending, needsCompletion: false));
    await Purchases.resetForTesting();
    emptyRestore();
    elapsed(const Duration(hours: 23, minutes: 59));
    await Purchases.init();
    expect(Purchases.state.value, StoreState.pending);
    elapsed(const Duration(hours: 24));
    await Purchases.init();
    expect(Purchases.state.value, StoreState.ready);
    await Purchases.buy();
    expect(store.starts, 2);
  });

  test('a future legacy expiry is capped once across restarts', () async {
    SharedPreferences.setMockInitialValues({
      'removeAdsOrder': ['pending', '9223372036854775807', '']
    });
    emptyRestore();
    elapsed(Duration.zero);
    await launch(TargetPlatform.iOS);
    expect(Purchases.state.value, StoreState.pending);
    await Purchases.resetForTesting();
    elapsed(const Duration(hours: 23));
    await launch(TargetPlatform.iOS);
    expect(Purchases.state.value, StoreState.pending);
    elapsed(const Duration(hours: 24));
    await Purchases.buy();
    expect(store.starts, 1);
  });

  test('entitled users cannot initiate another purchase', () async {
    Ads.removed.value = true;
    await Purchases.buy();
    expect(store.starts, 0);
    expect(events, isEmpty);
  });

  for (final throws in [false, true]) {
    test(
        'late launch failure cannot overwrite a completed sale (throws: $throws)',
        () async {
      store.onBuy = () async {
        await handle(_purchase(PurchaseStatus.purchased));
        if (throws) throw StateError('late error');
        return false;
      };
      await Purchases.buy();
      expect(events, ['iap_start', 'iap_success']);
    });
  }

  test(
      'empty product failures without a local buy do not affect pending orders',
      () async {
    await handle(_playRestore(PurchaseStateWrapper.pending));
    await handle(
        _purchase(PurchaseStatus.error, id: '', needsCompletion: false));
    expect(events, isEmpty);
    expect(Purchases.state.value, StoreState.pending);
  });

  test('a pending order discovered on launch cannot claim a local sale',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    store.onRestore = () => handle(_playRestore(PurchaseStateWrapper.pending));
    await launch(TargetPlatform.android);
    expect(Purchases.state.value, StoreState.pending);
    store.onRestore =
        () => handle(_playRestore(PurchaseStateWrapper.purchased));
    await Purchases.init();
    expect(events, ['iap_restore']);
    expect(Ads.enabled, isFalse);
  });

  test('a pending stream error ends checkout when no query is active',
      () async {
    emptyRestore();
    await launch(TargetPlatform.android);
    await Purchases.buy();
    await handle(_playRestore(PurchaseStateWrapper.pending));
    store.updates.addError(StateError('disconnected'));
    await Future<void>.delayed(Duration.zero);
    expect(Purchases.state.value, StoreState.ready);
    expect(events, ['iap_start', 'iap_fail']);
  });

  test('unspecified Play order state is neither pending nor paid', () async {
    await handle(_playRestore(PurchaseStateWrapper.unspecified_state));
    expect(completed, isEmpty);
    expect(Purchases.state.value, StoreState.ready);
    expect(Ads.enabled, isTrue);
    expect(events, ['iap_fail']);
  });

  testWidgets('resume recovers outstanding Play ack even when already entitled',
      (tester) async {
    final paid = _playRestore(PurchaseStateWrapper.purchased);
    store.responses.addAll(List.filled(3, BillingResponse.networkError));
    final first = Purchases.handle(paid);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 2));
    await first;
    expect(store.acknowledgments, hasLength(3));
    store.onRestore = () => Purchases.handle(paid);
    await Purchases.init();
    expect(store.acknowledgments, hasLength(4));
    await Purchases.init();
    expect(store.restores, 1);
    expect(events, isEmpty);
  });

  testWidgets('stalled Play acknowledgment has a bounded retry window',
      (tester) async {
    store.onComplete = () => Completer<void>().future;
    var returned = false;
    final completion =
        Purchases.handle(_playRestore(PurchaseStateWrapper.purchased))
            .then((_) => returned = true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 34));
    expect(returned, isTrue);
    expect(store.acknowledgments, hasLength(3));
    await completion;
  });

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
    store.checkout.ready = false;
    await launch(TargetPlatform.android);
    expect(Purchases.state.value, StoreState.unavailable);
    store.checkout.ready = true;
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
