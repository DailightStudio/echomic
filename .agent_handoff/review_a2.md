# Step A2 review (commit 8d4373f) — fix all, one commit

Checked against in_app_purchase 3.3.2 / _android 0.5.5 / _storekit 0.4.17+1.

1. [High] lib/purchases.dart:49-52, 179-184 — failed Android ack is never retried.
   Android `completePurchase` returns a BillingResultWrapper and does not throw on non-OK
   (error/serviceUnavailable/networkError); the facade drops it, so the try/catch never sees it.
   The only retry is the launch restore, gated on `Ads.enabled`, which is false forever after
   `grantRemoveAds()` ran before completion. Same if the process dies between grant and ack.
   Scenario: flaky network on purchase -> ack fails -> flag saved -> restore never runs again ->
   Play auto-refunds after 3 days, user keeps ads removed.
   Fix: on Android run the launch restore regardless of `Ads.enabled` (at least to complete any
   pendingCompletePurchase), and check the BillingResultWrapper via the Android platform
   completePurchase; retry on non-OK.

2. [Medium] lib/purchases.dart:24, 43, 45-48, 60-61, 93 — restore blocked all session when
   product details failed. restore() requires state==ready which requires product!=null; init()
   is cached (`_initialization ??=`) and never re-runs. Scenario: launch offline -> unavailable ->
   online, tap Restore -> 'error' until app restart.
   Fix: allow restore whenever not busy/pending, independent of product; re-run init/product
   query on demand (purchase sheet shown, app resume).

3. [Low-Med] lib/purchases.dart:93, 130-133 — `pending` never exits in a session. Play sends no
   update when a slow-payment order lapses; buy() and restore() both reject non-ready, so the
   re-query that would clear it is blocked. Fix: allow restore (re-query) from pending.

4. [Low] lib/purchases.dart:31 — empty-restore -> 'none' shortcut is Android-only, but SK2 in
   storekit 0.4.17+1 also sends an empty update list (InAppPurchasePlugin+StoreKit2.swift
   319-352). iOS waits the full 5 s. Fix: apply on both platforms.
   Note: SK2 restore reads Transaction.currentEntitlements without an Apple ID prompt, so a
   silent iOS launch restore is now allowed per the plan — enable it.

5. [Low] lib/purchases.dart:137-138 — iap_success logged for any `purchased` update, including
   SK2 Transaction.updates re-delivered at launch and purchases from other devices. Fix: log
   iapSuccess only when an active buy() is in flight (state == busy); log others as restore.

6. [Test gap] test/purchases_test.dart — removing the line-31 shortcut or forcing
   Platform.isAndroid=false at line 49 keeps all 12 tests green. Fix: inject the platform check
   and add tests for launch restore (incl. after entitlement), empty restore, unavailable store
   then restore, pending -> restore, ack failure retry. Each must fail if its logic is removed.

# Re-review of 84c1468 — findings 1, 2, 4 fixed; 3, 5 fixed but caused new defects. Fix A-C.

A. [Medium] lib/purchases.dart:177-187 — pending -> purchased in the same session is logged as
   iap_restore{restored, launch}, never iap_success, because purchasedHere requires state==busy and
   the state is pending by then (Android slow payment, iOS Ask to Buy; also via the resume-restore
   waiter branch). Regression vs 8d4373f.
   Fix: per-session `_buyInFlight` set in buy(), cleared at a final status (purchased/error/
   canceled); use it instead of state==busy for iap_success.

B. [Medium] lib/home_screen.dart:300 + lib/purchases.dart:30-32, 76-79, 148 — every resume on iOS
   wipes Ask to Buy pending. init() runs _restore(launch:true); SK2 currentEntitlements never
   includes an unapproved Ask to Buy, so result 'none' -> state ready -> second buy() allowed ->
   duplicate approval request to the parent. Returning from the system purchase sheet can fire
   `resumed` immediately.
   Fix: on iOS never leave pending because a restore came back empty (accept 'none' as lapsed
   only on Android), or skip the resume restore while pending on iOS.

C. [Low] lib/purchases.dart:151-153 — every cold launch (and resume while listing unavailable) of an
   already-entitled user logs iap_restore{restored, launch}.
   Fix: log a launch restore only if Ads.enabled was true before it started (entitlement newly
   granted).

Each fix needs a test that fails when the fix is removed.
