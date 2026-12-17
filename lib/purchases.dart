import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';

import 'ads.dart';
import 'analytics.dart';

enum StoreState { loading, unavailable, ready, pending, busy }

class Purchases {
  Purchases._();

  static const productId = 'remove_ads';
  static final state = ValueNotifier(StoreState.loading);
  static ProductDetails? product;
  static Future<void>? _initialization;
  static Completer<String>? _restoreWaiter;

  static Future<void> init() => _initialization ??= _init();

  static Future<void> _init() async {
    try {
      final store = InAppPurchase.instance;
      // Keep listening for the lifetime of the app, including during startup.
      store.purchaseStream.listen((updates) {
        if (updates.isEmpty && Platform.isAndroid) _signalRestore('none');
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
      if (!await store.isAvailable()) return;
      final response = await store.queryProductDetails({productId});
      if (response.error == null) {
        product =
            response.productDetails.where((p) => p.id == productId).firstOrNull;
      }
      if (Platform.isAndroid &&
          Ads.enabled &&
          state.value != StoreState.pending) {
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

  static void _buyFailed(String code) {
    Analytics.iapFail(code);
    state.value = _idle;
  }

  static Future<void> buy() async {
    final item = product;
    if (state.value != StoreState.ready || item == null || !Ads.enabled) return;
    state.value = StoreState.busy;
    Analytics.iapStart();
    try {
      final started = await InAppPurchase.instance.buyNonConsumable(
        purchaseParam: PurchaseParam(productDetails: item),
      );
      if (!started && state.value == StoreState.busy) _buyFailed('not_started');
    } catch (e) {
      if (state.value == StoreState.busy) _buyFailed(_errorCode(e));
    }
  }

  static Future<String> restore() => _restore(launch: false);

  static Future<String> _restore({required bool launch}) async {
    if (!launch && state.value != StoreState.ready) return 'error';
    // The stream can deliver the restored transaction before the call returns.
    final waiter = Completer<String>();
    _restoreWaiter = waiter;
    state.value = StoreState.busy;
    String result;
    try {
      await InAppPurchase.instance.restorePurchases();
      result = await waiter.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => 'none',
      );
    } catch (e) {
      result = 'error';
    } finally {
      _restoreWaiter = null;
      if (state.value == StoreState.busy) state.value = _idle;
    }
    if (!launch || result == 'restored') {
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
        state.value == StoreState.busy &&
        _restoreWaiter == null &&
        (status == PurchaseStatus.canceled || status == PurchaseStatus.error);
    if (purchase.productID != productId && !dialogFailure) return;
    if (status == PurchaseStatus.pending) {
      state.value = StoreState.pending;
      return;
    }
    final waiter = _restoreWaiter;
    if (status == PurchaseStatus.purchased ||
        status == PurchaseStatus.restored) {
      await Ads.grantRemoveAds();
      if (status == PurchaseStatus.purchased) Analytics.iapSuccess();
      if (status == PurchaseStatus.restored && waiter == _restoreWaiter) {
        _signalRestore('restored');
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
          await (complete ?? InAppPurchase.instance.completePurchase)(purchase);
        } catch (e) {
          debugPrint('complete purchase failed: $e');
        }
      }
    }
  }
}
