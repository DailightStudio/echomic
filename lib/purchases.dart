import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart'
    show InAppPurchasePlatform;

import 'ads.dart';
import 'analytics.dart';

enum StoreState { loading, unavailable, ready, pending, busy }

class Purchases {
  Purchases._();

  static const productId = 'remove_ads';
  static final state = ValueNotifier(StoreState.loading);
  static ProductDetails? product;
  static Future<void>? _initialization;
  static StreamSubscription<List<PurchaseDetails>>? _subscription;
  static Completer<String>? _restoreWaiter;
  // A pending payment can finish while a resume query owns the busy state.
  static bool _buyInFlight = false;
  static String? _pendingPlayToken;
  static final _acknowledgments = <String, Future<void>>{};

  /// Also called on resume to recover from offline startup or a lapsed order.
  static Future<void> init() {
    if (_initialization != null) return _initialization!;
    if (state.value == StoreState.ready ||
        state.value == StoreState.busy ||
        _restoreWaiter != null) return Future.value();
    return _initialization = _init().whenComplete(() {
      _initialization = null;
    });
  }

  static void _listen(InAppPurchase store) {
    _subscription ??= store.purchaseStream.listen((updates) {
      if (updates.isEmpty) _signalRestore('none');
      for (final purchase in updates) {
        unawaited(handle(purchase));
      }
    }, onError: (Object error) {
      if (_restoreWaiter != null) {
        _signalRestore('error');
      } else if (state.value == StoreState.busy ||
          state.value == StoreState.pending) {
        _buyFailed(_errorCode(error));
      }
    });
  }

  static Future<void> _loadProduct(InAppPurchase store) async {
    if (product != null) return;
    try {
      final response = await store.queryProductDetails({productId});
      if (response.error == null) {
        product =
            response.productDetails.where((p) => p.id == productId).firstOrNull;
      }
    } catch (e) {
      // Restoring an existing purchase does not require a product listing.
      debugPrint('product query failed: $e');
    }
  }

  static Future<void> _init() async {
    if (state.value != StoreState.pending) state.value = StoreState.loading;
    try {
      final store = InAppPurchase.instance;
      _listen(store);
      if (!await store.isAvailable()) return;
      await _loadProduct(store);
      // Even entitled Play users may have an unacknowledged purchase.
      if (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS) {
        await _restore(launch: true);
      }
    } catch (e) {
      debugPrint('store init failed: $e');
    } finally {
      if (state.value == StoreState.loading) state.value = _idle;
    }
  }

  static StoreState get _idle =>
      product == null ? StoreState.unavailable : StoreState.ready;

  static String _errorCode(Object error) {
    if (error is PlatformException) return error.code;
    if (error is InAppPurchaseException) return error.code;
    return 'unknown';
  }

  static void _endBuy() {
    _buyInFlight = false;
    _pendingPlayToken = null;
  }

  static void _buyFailed(String code) {
    _endBuy();
    Analytics.iapFail(code);
    state.value = _idle;
  }

  static Future<void> buy() async {
    final item = product;
    if (state.value != StoreState.ready || item == null || !Ads.enabled) return;
    _buyInFlight = true;
    state.value = StoreState.busy;
    Analytics.iapStart();
    try {
      final started = await InAppPurchase.instance.buyNonConsumable(
        purchaseParam: PurchaseParam(productDetails: item),
      );
      if (!started && _buyInFlight) _buyFailed('not_started');
    } catch (e) {
      if (_buyInFlight) _buyFailed(_errorCode(e));
    }
  }

  static Future<String> restore() async {
    if (_initialization != null) await _initialization;
    return _restore(launch: false);
  }

  static Future<String> _restore({required bool launch}) async {
    if (_restoreWaiter != null || state.value == StoreState.busy) {
      return 'error';
    }
    final wasPending = state.value == StoreState.pending;
    final wasBuying = _buyInFlight;
    final hadAds = Ads.enabled;
    // The stream can deliver the restored transaction before the call returns.
    final waiter = Completer<String>();
    _restoreWaiter = waiter;
    state.value = StoreState.busy;
    var result = 'error';
    try {
      final store = InAppPurchase.instance;
      if (!launch) {
        _listen(store);
        await _loadProduct(store);
      }
      await store.restorePurchases();
      result = await waiter.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => 'none',
      );
    } catch (e) {
      debugPrint('store restore failed: $e');
    } finally {
      _restoreWaiter = null;
      if (state.value == StoreState.busy) {
        // StoreKit omits unapproved Ask to Buy orders from currentEntitlements.
        final buyFinished = wasBuying && !_buyInFlight;
        final emptyOnIOS =
            result == 'none' && defaultTargetPlatform == TargetPlatform.iOS;
        final stillPending =
            wasPending && !buyFinished && (emptyOnIOS || result == 'error');
        if (wasPending && !stillPending) _endBuy();
        state.value = stillPending ? StoreState.pending : _idle;
      }
    }
    // A local purchase can satisfy a restore waiter. Count the sale only once.
    if (result == 'purchased') return 'restored';
    if (!launch || (hadAds && result == 'restored')) {
      Analytics.iapRestore(result, launch ? 'launch' : 'button');
    }
    return result;
  }

  static void _signalRestore(String result) {
    final waiter = _restoreWaiter;
    if (waiter != null && !waiter.isCompleted) waiter.complete(result);
  }

  static Future<void> _apply(
      PurchaseDetails purchase, PurchaseStatus status) async {
    // Play can omit the product ID when the billing dialog closes without an order.
    final dialogFailure = purchase.productID.isEmpty &&
        _buyInFlight &&
        (status == PurchaseStatus.canceled || status == PurchaseStatus.error);
    if (purchase.productID != productId && !dialogFailure) return;
    if (status == PurchaseStatus.pending) {
      if (_buyInFlight && purchase is GooglePlayPurchaseDetails) {
        _pendingPlayToken = purchase.billingClientPurchase.purchaseToken;
      }
      state.value = StoreState.pending;
      return;
    }
    final waiter = _restoreWaiter;
    // Play labels even a just-paid pending order as restored on re-query.
    final samePlayOrder = purchase is GooglePlayPurchaseDetails &&
        purchase.billingClientPurchase.purchaseToken == _pendingPlayToken;
    final purchasedHere =
        _buyInFlight && (status == PurchaseStatus.purchased || samePlayOrder);
    _endBuy();
    if (status == PurchaseStatus.purchased ||
        status == PurchaseStatus.restored) {
      final hadAds = Ads.enabled;
      await Ads.grantRemoveAds();
      if (purchasedHere) Analytics.iapSuccess();
      if (waiter != null && waiter == _restoreWaiter) {
        _signalRestore(purchasedHere ? 'purchased' : 'restored');
      } else if (!purchasedHere &&
          hadAds &&
          status == PurchaseStatus.purchased) {
        Analytics.iapRestore('restored', 'launch');
      }
    } else {
      if (status == PurchaseStatus.canceled) {
        Analytics.iapCancel();
      } else {
        Analytics.iapFail(purchase.error?.code ?? 'unknown');
      }
      _signalRestore('error');
    }
    if (state.value == StoreState.pending ||
        (state.value == StoreState.busy && _restoreWaiter == null)) {
      state.value = _idle;
    }
  }

  static Future<void> _complete(PurchaseDetails purchase) async {
    final platform = InAppPurchasePlatform.instance;
    if (purchase is GooglePlayPurchaseDetails &&
        platform is InAppPurchaseAndroidPlatform) {
      final token = purchase.billingClientPurchase.purchaseToken;
      // A live update and a restore can deliver the same order concurrently.
      await (_acknowledgments[token] ??=
          _acknowledge(platform, purchase).whenComplete(() {
        _acknowledgments.remove(token);
      }));
    } else {
      await platform.completePurchase(purchase);
    }
  }

  // The generic API discards Play's non-throwing billing result. Retry here,
  // then let the next launch query recover any order still outstanding.
  static Future<void> _acknowledge(InAppPurchaseAndroidPlatform platform,
      GooglePlayPurchaseDetails purchase) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) await Future<void>.delayed(Duration(seconds: attempt));
      try {
        final result = await platform.completePurchase(purchase);
        if (result.responseCode == BillingResponse.ok) return;
        debugPrint('Play acknowledgment failed: ${result.responseCode}');
      } catch (e) {
        debugPrint('Play acknowledgment failed: $e');
      }
    }
  }

  @visibleForTesting
  static Future<void> handle(
    PurchaseDetails purchase, {
    Future<void> Function(PurchaseDetails)? complete,
  }) async {
    // Play marks every queried order as restored, including unpaid orders.
    // Only a paid order can be acknowledged.
    if (purchase is GooglePlayPurchaseDetails) {
      final playState = purchase.billingClientPurchase.purchaseState;
      if (playState != PurchaseStateWrapper.purchased) {
        var status = purchase.status;
        if (status == PurchaseStatus.restored ||
            status == PurchaseStatus.purchased) {
          status = playState == PurchaseStateWrapper.pending
              ? PurchaseStatus.pending
              : PurchaseStatus.error;
        }
        return _apply(purchase, status);
      }
    }
    try {
      await _apply(purchase, purchase.status);
    } finally {
      if (purchase.pendingCompletePurchase) {
        try {
          await (complete ?? _complete)(purchase);
        } catch (e) {
          debugPrint('complete purchase failed: $e');
        }
      }
    }
  }
}
