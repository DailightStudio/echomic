import 'dart:async';
import 'dart:math' show min;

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
class _Attempt {
  _Attempt(this.started,
      {required this.local, this.pending = false, this.token});

  final int started;
  final bool local;
  final bool pending;
  final String? token;

  static int _limit(bool pending) =>
      (pending ? Purchases._pendingLimit : Purchases._checkoutLimit)
          .inMilliseconds;

  int get expires => started + _limit(pending);

  List<String> get marker => [
        pending ? 'pending' : 'buying',
        started.toString(),
        token ?? '',
        local ? 'local' : 'external',
      ];

  static _Attempt? read(List<String>? marker, int now) {
    if (marker == null || (marker.length != 3 && marker.length != 4))
      return null;
    if (marker.first != 'pending' && marker.first != 'buying') return null;
    final pending = marker.first == 'pending';
    final legacy = marker.length == 3;
    final millis = int.tryParse(marker[1]);
    if (millis == null || millis <= 0) return null;
    // Old markers saved the lock deadline. Keep the start even after expiry,
    // and cap it once on disk so a clock rollback cannot renew the lock.
    final started = legacy ? millis - _limit(pending) : millis;
    if (started <= 0 ||
        (!legacy && marker.last != 'local' && marker.last != 'external'))
      return null;
    return _Attempt(min(started, now),
        local: legacy || marker.last == 'local',
        pending: pending,
        token: marker[2].isEmpty ? null : marker[2]);
  }

  bool matches(PurchaseDetails purchase, String? playToken, bool locked) {
    if (!local || (token != null && token != playToken)) return false;
    // A matching Play token identifies the order even after the UI unlocks.
    if (token != null || (locked && playToken != null)) return true;
    final time = purchase is GooglePlayPurchaseDetails
        ? purchase.billingClientPurchase.purchaseTime
        : int.tryParse(purchase.transactionDate ?? '');
    // StoreKit sends no transaction date for a deferred Ask to Buy. A
    // dateless *payment* can only be attributed during an active checkout.
    if (time == null || time <= 0) {
      return locked ||
          (defaultTargetPlatform == TargetPlatform.iOS &&
              purchase.status == PurchaseStatus.pending);
    }
    const clockAllowance = Duration(minutes: 10);
    return time >= started - clockAllowance.inMilliseconds;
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
  // Only the timer owns the UI lock. A later stream update can still match
  // the persisted attempt after the timer or a resume query releases it.
  static _Attempt? _attempt;
  static Timer? _expiry;
  static _Attempt? get _order => _expiry == null ? null : _attempt;
  @visibleForTesting
  static DateTime? nowForTesting;
  static int get _millis =>
      (nowForTesting ?? DateTime.now()).millisecondsSinceEpoch;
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

  static void _unlock() {
    _expiry?.cancel();
    _expiry = null;
    _publish();
  }

  // Timers can stop advancing while the app is suspended.
  static void _checkDeadline() {
    if (_order != null && _order!.expires <= _millis) _unlock();
  }

  static Future<void> _setAttempt(_Attempt? next) async {
    _expiry?.cancel();
    _attempt = next;
    final remaining = next == null ? 0 : next.expires - _millis;
    _expiry = remaining > 0
        ? Timer(Duration(milliseconds: remaining), _unlock)
        : null;
    _publish();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_attempt != next) return;
      if (next != null &&
          (next.local || defaultTargetPlatform == TargetPlatform.iOS)) {
        final marker = next.marker;
        if (!listEquals(prefs.getStringList(_markerKey), marker)) {
          await prefs.setStringList(_markerKey, marker);
        }
      } else {
        await prefs.remove(_markerKey);
      }
    } catch (e) {
      debugPrint('purchase marker write failed: $e');
    }
  }

  static Future<void> _readAttempt() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_attempt != null || !prefs.containsKey(_markerKey)) return;
      final saved = _Attempt.read(prefs.getStringList(_markerKey), _millis);
      await _setAttempt(Ads.enabled ? saved : null);
    } catch (e) {
      debugPrint('purchase marker read failed: $e');
    }
  }

  static Future<void> _listen(InAppPurchase store) async {
    if (_subscription != null) return;
    // Buffer startup deliveries until their persisted origin is known.
    final marker = _readAttempt();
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
    if (state.value == StoreState.ready &&
        _attempt == null &&
        _unacknowledged.isEmpty) return;
    await _checkStore(launch: true);
  }

  static Future<String> restore() async {
    _checkDeadline();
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

  static BillingClientManager? get _play {
    final platform = InAppPurchasePlatform.instance;
    if (platform is! InAppPurchaseAndroidPlatform) return null;
    // ignore: invalid_use_of_visible_for_testing_member
    return platform.billingClientManager;
  }

  static Future<bool> _available(InAppPurchase store) async {
    if (await store.isAvailable()) return true;
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    final manager = _play;
    if (manager == null) return false;
    // isAvailable only reads isReady. Ask the manager to reconnect once,
    // then stop even if setup failed again (runWithClient retries recursively).
    var retried = false;
    final result = await manager.runWithClient((client) async {
      if (await client.isReady()) {
        return const BillingResultWrapper(responseCode: BillingResponse.ok);
      }
      if (!retried) {
        retried = true;
        return const BillingResultWrapper(
            responseCode: BillingResponse.serviceDisconnected);
      }
      return const BillingResultWrapper(
          responseCode: BillingResponse.serviceUnavailable);
    });
    return result.responseCode == BillingResponse.ok;
  }

  static Future<_Outcome> _lookup(_Query query) async {
    final store = InAppPurchase.instance;
    await _listen(store);
    if (!await _available(store).timeout(_storeLimit)) return _Outcome.error;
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
    _checkDeadline();
    final order = _order;
    // Release a checkout that never delivered a status. Only an empty Play
    // query can also clear a pending order: StoreKit omits Ask to Buy.
    final lapsed = outcome == _Outcome.none &&
        defaultTargetPlatform == TargetPlatform.android;
    if (order != null && (!order.pending || lapsed)) _unlock();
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
    await _setAttempt(null);
    query?.signal(_Outcome.error);
    if (code == BillingResponse.itemAlreadyOwned.name &&
        query == null &&
        _query == null &&
        _attempt == null &&
        Ads.enabled) {
      await _checkStore(launch: true);
    }
  }

  static Future<String?> _launch(ProductDetails item, _Attempt order) async {
    final manager = _play;
    if (manager != null && item is GooglePlayProductDetails) {
      // buyNonConsumable reduces BillingResult to a bool. Use the plugin's
      // existing connection so a failed launch retains its actual response.
      var launching = false;
      return manager
          .runWithClient((client) async {
            if (_order != order) throw TimeoutException('checkout ended');
            launching = true;
            final result = await client.launchBillingFlow(
                product: item.id, offerToken: item.offerToken);
            launching = false;
            return result;
          })
          .then<String?>((result) => result.responseCode == BillingResponse.ok
              ? null
              : result.responseCode.name)
          .timeout(_storeLimit, onTimeout: () {
            // A stalled reconnect cannot have opened a sheet. A stalled launch
            // may have, so leave its result to the purchase stream.
            if (!launching) return 'timeout';
            if (_order == order) _unlock();
            return null;
          });
    }
    // StoreKit may wait for the user. The stream still delivers the outcome
    // after we stop waiting for the native call.
    return InAppPurchase.instance
        .buyNonConsumable(
          purchaseParam: PurchaseParam(productDetails: item),
        )
        .then<String?>((started) => started ? null : 'not_started')
        .timeout(_checkoutLimit, onTimeout: () => null);
  }

  static Future<void> buy() async {
    _checkDeadline();
    final item = product;
    if (!Ads.enabled || item == null || state.value != StoreState.ready) return;
    final order = _Attempt(_millis, local: true);
    Analytics.iapStart();
    await _setAttempt(order);
    if (_order != order) return;
    String? failure;
    try {
      failure = await _launch(item, order);
    } catch (e) {
      failure = _errorCode(e);
    }
    // A stream event may have already paid, canceled or deferred this order.
    if (_attempt == order && failure != null) await _failed(failure);
  }

  static Future<void> _apply(PurchaseDetails purchase, PurchaseStatus status,
      Future<void> Function() grant) async {
    final attempt = _attempt;
    final dialogFailure = purchase.productID.isEmpty &&
        attempt?.local == true &&
        (status == PurchaseStatus.canceled || status == PurchaseStatus.error);
    if (purchase.productID != productId && !dialogFailure) return;
    final query = _query;
    final token = purchase is GooglePlayPurchaseDetails
        ? purchase.billingClientPurchase.purchaseToken
        : null;
    final matches = attempt?.matches(purchase, token, _order != null) ?? false;
    switch (status) {
      case PurchaseStatus.pending:
        // A re-query must neither extend the deadline nor change a locally
        // tracked token to that of a different order.
        if (attempt == null || !attempt.pending) {
          await _setAttempt(_Attempt(matches ? attempt!.started : _millis,
              local: matches, pending: true, token: token));
        } else if (_order == null &&
            attempt.token == token &&
            attempt.expires > _millis) {
          // Play can report the same pending order after an empty query.
          await _setAttempt(attempt);
        }
        query?.signal(_Outcome.pending);
      case PurchaseStatus.canceled:
        Analytics.iapCancel();
        await _setAttempt(null);
        query?.signal(_Outcome.error);
      case PurchaseStatus.error:
        await _failed(_errorCode(purchase.error));
      case PurchaseStatus.purchased:
      case PurchaseStatus.restored:
        final hadAds = Ads.enabled;
        final purchasedHere = matches &&
            (status == PurchaseStatus.purchased ||
                defaultTargetPlatform == TargetPlatform.iOS ||
                token != null);
        // Clear the in-memory attempt before another delivery can claim it.
        final savingEntitlement = grant();
        await _setAttempt(null);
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
    _attempt = null;
    nowForTesting = null;
    _query = null;
    _acknowledgments.clear();
    _unacknowledged.clear();
    product = null;
    state.value = StoreState.loading;
  }
}
