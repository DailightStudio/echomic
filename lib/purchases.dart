import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart'
    show InAppPurchasePlatform;
import 'package:shared_preferences/shared_preferences.dart';

import 'ads.dart';
import 'analytics.dart';

enum StoreState { loading, unavailable, ready, pending, busy }

enum _Outcome { restored, purchased, pending, none, error }

/// A store query temporarily owns the UI, never the underlying order.
class _Query {
  _Query(this.launch) : hadAds = Ads.enabled;

  final bool launch;
  final bool hadAds;
  final update = Completer<_Outcome>();
  final done = Completer<String>();

  void signal(_Outcome result) {
    if (!update.isCompleted) update.complete(result);
  }
}

/// Only an attempt started here can count as a sale. Pending orders discovered
/// on another device still block a second checkout, but never claim attribution.
class _Order {
  _Order(this.expires, {required this.local, this.pending = false, this.token});

  final DateTime expires;
  final bool local;
  final bool pending;
  final String? token;

  List<String> get marker => [
        pending ? 'pending' : 'buying',
        expires.millisecondsSinceEpoch.toString(),
        token ?? '',
      ];

  static _Order? read(List<String>? marker) {
    if (marker == null || marker.length != 3) return null;
    final millis = int.tryParse(marker[1]);
    if (millis == null || millis <= DateTime.now().millisecondsSinceEpoch)
      return null;
    if (marker.first != 'pending' && marker.first != 'buying') return null;
    return _Order(DateTime.fromMillisecondsSinceEpoch(millis),
        local: true,
        pending: marker.first == 'pending',
        token: marker.last.isEmpty ? null : marker.last);
  }
}

class Purchases {
  Purchases._();

  static const productId = 'remove_ads';
  static const _markerKey = 'removeAdsOrder';
  static const _storeLimit = Duration(seconds: 10);
  static const _checkoutLimit = Duration(minutes: 2);
  static const _pendingLimit = Duration(hours: 24);
  static const _updateLimit = Duration(seconds: 5);

  static final state = ValueNotifier(StoreState.loading);
  static ProductDetails? product;
  static StreamSubscription<List<PurchaseDetails>>? _subscription;
  static _Order? _order;
  static Timer? _expiry;
  static _Query? _query;
  static final _acknowledgments = <String, Future<void>>{};
  static final _unacknowledged = <String>{};

  static void _publish() {
    if (_query != null) {
      state.value = _query!.launch && product == null
          ? StoreState.loading
          : StoreState.busy;
    } else if (_order != null) {
      state.value = _order!.pending ? StoreState.pending : StoreState.busy;
    } else {
      state.value = product == null ? StoreState.unavailable : StoreState.ready;
    }
  }

  static void _track(_Order? next) {
    _expiry?.cancel();
    _order = next;
    if (next != null) {
      _expiry = Timer(next.expires.difference(DateTime.now()), () {
        if (_order != next) return;
        if (!next.pending) Analytics.iapFail('timeout');
        unawaited(_setOrder(null));
      });
    }
    _publish();
  }

  static Future<void> _setOrder(_Order? next) async {
    _track(next);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_order != next) return;
      if (next != null && next.local) {
        await prefs.setStringList(_markerKey, next.marker);
      } else {
        await prefs.remove(_markerKey);
      }
    } catch (e) {
      debugPrint('purchase marker write failed: $e');
    }
  }

  static Future<void> _readOrder() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = _Order.read(prefs.getStringList(_markerKey));
      if (saved != null && Ads.enabled && _order == null) {
        _track(saved);
      } else if (prefs.containsKey(_markerKey) && _order == null) {
        await prefs.remove(_markerKey);
      }
    } catch (e) {
      debugPrint('purchase marker read failed: $e');
    }
  }

  static Future<void> _listen(InAppPurchase store) async {
    if (_subscription != null) return;
    // Buffer startup deliveries until their persisted origin is known.
    final marker = _readOrder();
    _subscription = store.purchaseStream.listen((updates) {
      if (updates.isEmpty) _query?.signal(_Outcome.none);
      for (final purchase in updates) {
        unawaited(handle(purchase));
      }
    }, onError: (Object error) {
      if (_query != null) {
        _query!.signal(_Outcome.error);
      } else if (_order != null) {
        unawaited(_failed(_errorCode(error)));
      }
    })
      ..pause(marker);
    await marker;
  }

  /// Called on launch and resume. Join a running query instead of issuing
  /// another. A missing checkout callback must not block reconciliation.
  static Future<void> init() async {
    final active = _query;
    if (active != null) {
      await active.done.future;
      return;
    }
    if (state.value == StoreState.ready && _unacknowledged.isEmpty) return;
    await _checkStore(launch: true);
  }

  static Future<String> restore() async {
    final active = _query;
    if (active != null && active.launch) await active.done.future;
    if (_query != null || state.value == StoreState.busy) return 'error';
    return _checkStore(launch: false);
  }

  static Future<void> _loadProduct(InAppPurchase store) async {
    if (product != null) return;
    try {
      final response =
          await store.queryProductDetails({productId}).timeout(_storeLimit);
      if (response.error == null) {
        product =
            response.productDetails.where((p) => p.id == productId).firstOrNull;
      }
    } catch (e) {
      // Restoring an existing purchase does not require a product listing.
      debugPrint('product query failed: $e');
    }
  }

  static Future<_Outcome> _lookup(_Query query) async {
    final store = InAppPurchase.instance;
    await _listen(store);
    if (!await store.isAvailable().timeout(_storeLimit)) return _Outcome.error;
    await _loadProduct(store);
    if (query.launch &&
        defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) return _Outcome.none;
    // Play may still need an acknowledgment even if ads are already off.
    await store.restorePurchases().timeout(_storeLimit);
    return query.update.future
        .timeout(_updateLimit, onTimeout: () => _Outcome.none);
  }

  static Future<String> _checkStore({required bool launch}) async {
    final query = _Query(launch);
    _query = query;
    _publish();
    var outcome = _Outcome.error;
    try {
      outcome = await _lookup(query);
    } catch (e) {
      debugPrint('store query failed: $e');
    }
    final order = _order;
    // Release a checkout that never delivered a status. Only an empty Play
    // query can also clear a pending order: StoreKit omits Ask to Buy.
    final lapsed = outcome == _Outcome.none &&
        defaultTargetPlatform == TargetPlatform.android;
    if (order != null && (!order.pending || lapsed)) await _setOrder(null);
    final result = switch (outcome) {
      _Outcome.restored || _Outcome.purchased => 'restored',
      _Outcome.none || _Outcome.pending => 'none',
      _Outcome.error => 'error',
    };
    if (outcome != _Outcome.purchased &&
        (!launch || (query.hadAds && outcome == _Outcome.restored))) {
      Analytics.iapRestore(result, launch ? 'launch' : 'button');
    }
    _query = null;
    _publish();
    query.done.complete(result);
    return result;
  }

  static String _errorCode(Object? error) {
    if (error is TimeoutException) return 'timeout';
    final code = switch (error) {
      PlatformException e => e.code,
      InAppPurchaseException e => e.code,
      IAPError e => e.code,
      _ => 'unknown',
    };
    // Play hides the response behind purchase_error. Never send arbitrary
    // platform messages or purchase details to Analytics.
    final response =
        error is IAPError && code == 'purchase_error' ? error.message : code;
    for (final value in BillingResponse.values) {
      if (response == value.toString() || response == value.name)
        return value.name;
    }
    if (code == 'item_already_owned')
      return BillingResponse.itemAlreadyOwned.name;
    final bounded = code.replaceAll(RegExp('[^A-Za-z0-9_.-]'), '_');
    if (bounded.isEmpty) return 'unknown';
    return bounded.length > 40 ? bounded.substring(0, 40) : bounded;
  }

  static Future<void> _failed(String code) async {
    final query = _query;
    Analytics.iapFail(code);
    await _setOrder(null);
    query?.signal(_Outcome.error);
    if (code == BillingResponse.itemAlreadyOwned.name &&
        query == null &&
        _query == null &&
        _order == null &&
        Ads.enabled) {
      await _checkStore(launch: true);
    }
  }

  static Future<String?> _launch(ProductDetails item, _Order order) async {
    final platform = InAppPurchasePlatform.instance;
    if (platform is InAppPurchaseAndroidPlatform &&
        item is GooglePlayProductDetails) {
      // buyNonConsumable reduces BillingResult to a bool. Use the plugin's
      // existing connection so a failed launch retains its actual response.
      // ignore: invalid_use_of_visible_for_testing_member
      final manager = platform.billingClientManager;
      final result = await manager.runWithClientNonRetryable((client) {
        if (_order != order) throw TimeoutException('checkout ended');
        return client.launchBillingFlow(
            product: item.id, offerToken: item.offerToken);
      }).timeout(_storeLimit);
      return result.responseCode == BillingResponse.ok
          ? null
          : result.responseCode.name;
    }
    final started = await InAppPurchase.instance
        .buyNonConsumable(
          purchaseParam: PurchaseParam(productDetails: item),
        )
        .timeout(_checkoutLimit);
    return started ? null : 'not_started';
  }

  static Future<void> buy() async {
    final item = product;
    if (!Ads.enabled || item == null || state.value != StoreState.ready) return;
    final order = _Order(DateTime.now().add(_checkoutLimit), local: true);
    Analytics.iapStart();
    await _setOrder(order);
    if (_order != order) return;
    String? failure;
    try {
      failure = await _launch(item, order);
    } catch (e) {
      failure = _errorCode(e);
    }
    // A stream event may have already paid, canceled or deferred this order.
    if (_order == order && failure != null) await _failed(failure);
  }

  static Future<void> _apply(PurchaseDetails purchase, PurchaseStatus status,
      Future<void> Function() grant) async {
    final order = _order;
    final dialogFailure = purchase.productID.isEmpty &&
        order?.local == true &&
        (status == PurchaseStatus.canceled || status == PurchaseStatus.error);
    if (purchase.productID != productId && !dialogFailure) return;
    final query = _query;
    final token = purchase is GooglePlayPurchaseDetails
        ? purchase.billingClientPurchase.purchaseToken
        : null;
    switch (status) {
      case PurchaseStatus.pending:
        // A re-query must neither extend the deadline nor change a locally
        // tracked token to that of a different order.
        if (order == null || !order.pending) {
          await _setOrder(_Order(DateTime.now().add(_pendingLimit),
              local: order?.local ?? false, pending: true, token: token));
        }
        query?.signal(_Outcome.pending);
      case PurchaseStatus.canceled:
        Analytics.iapCancel();
        await _setOrder(null);
        query?.signal(_Outcome.error);
      case PurchaseStatus.error:
        await _failed(_errorCode(purchase.error));
      case PurchaseStatus.purchased:
      case PurchaseStatus.restored:
        final hadAds = Ads.enabled;
        final matches = order?.token == null || order!.token == token;
        final purchasedHere = order?.local == true &&
            matches &&
            (status == PurchaseStatus.purchased ||
                defaultTargetPlatform == TargetPlatform.iOS ||
                token != null);
        // Clear the in-memory attempt before another delivery can claim it.
        final savingEntitlement = grant();
        await _setOrder(null);
        await savingEntitlement;
        if (purchasedHere) Analytics.iapSuccess();
        if (query != null) {
          query.signal(purchasedHere ? _Outcome.purchased : _Outcome.restored);
        } else if (!purchasedHere &&
            hadAds &&
            status == PurchaseStatus.purchased) {
          Analytics.iapRestore('restored', 'launch');
        }
    }
  }

  static Future<void> _complete(PurchaseDetails purchase) async {
    final platform = InAppPurchasePlatform.instance;
    if (purchase is GooglePlayPurchaseDetails &&
        platform is InAppPurchaseAndroidPlatform) {
      final token = purchase.billingClientPurchase.purchaseToken;
      _unacknowledged.add(token);
      // A live update and a restore can deliver the same order concurrently.
      await (_acknowledgments[token] ??=
          _acknowledge(platform, purchase).whenComplete(() {
        _acknowledgments.remove(token);
      }));
    } else {
      await platform.completePurchase(purchase).timeout(_storeLimit);
    }
  }

  // The generic API discards Play's non-throwing billing result. Retry here,
  // then let the next resume or launch recover any order still outstanding.
  static Future<void> _acknowledge(InAppPurchaseAndroidPlatform platform,
      GooglePlayPurchaseDetails purchase) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) await Future<void>.delayed(Duration(seconds: attempt));
      try {
        final result =
            await platform.completePurchase(purchase).timeout(_storeLimit);
        if (result.responseCode == BillingResponse.ok) {
          _unacknowledged.remove(purchase.billingClientPurchase.purchaseToken);
          return;
        }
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
    Future<void> Function() grant = Ads.grantRemoveAds,
  }) async {
    // Play marks every queried order as restored, including unpaid orders.
    // Only a paid order can be acknowledged.
    if (purchase is GooglePlayPurchaseDetails) {
      final playState = purchase.billingClientPurchase.purchaseState;
      if (purchase.billingClientPurchase.isAcknowledged) {
        _unacknowledged.remove(purchase.billingClientPurchase.purchaseToken);
      }
      if (playState != PurchaseStateWrapper.purchased) {
        var status = purchase.status;
        if (status == PurchaseStatus.restored ||
            status == PurchaseStatus.purchased) {
          status = playState == PurchaseStateWrapper.pending
              ? PurchaseStatus.pending
              : PurchaseStatus.error;
        }
        return _apply(purchase, status, grant);
      }
    }
    try {
      await _apply(purchase, purchase.status, grant);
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

  /// Simulate a fresh process without deleting persisted purchase data.
  @visibleForTesting
  static Future<void> resetForTesting() async {
    await _subscription?.cancel();
    _subscription = null;
    _expiry?.cancel();
    _expiry = null;
    _order = null;
    _query = null;
    _acknowledgments.clear();
    _unacknowledged.clear();
    product = null;
    state.value = StoreState.loading;
  }
}
