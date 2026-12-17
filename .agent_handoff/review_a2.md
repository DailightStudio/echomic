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

# Round 3 (f73785f) — A-C and 1-6 hold. New confirmed defects R1-R6. Patching one edge at a time keeps
# opening new ones, so this round: restructure the purchase state machine so no state can get stuck.

Principle for the fix: every non-idle state (busy, pending, restoring) must have an exit that does not
depend on a store callback arriving — bounded timeouts on every store call, and a resume/launch
re-query that is allowed from busy/pending. Persist the in-flight/pending marker so a sale that
completes in a later process is still counted as iap_success.

R1. [High] lib/purchases.dart:126-129,145-149 (+ _loadProduct :60) — button restore has no
    isAvailable() gate and no timeout around queryProductDetails/restorePurchases; with Play Billing
    unconnectable, runWithClient reconnects without bound -> state stuck busy, later restore 'error'.
    Fix: 'error' when !isAvailable(); timeout every store call.
R2. [Medium] :159-166 — declined iOS Ask to Buy: SK2 emits no cancel, round-2 fix B keeps pending on
    every empty iOS restore -> buy() blocked until app kill. The test models decline as `canceled`,
    which the plugin cannot produce. Fix: pending lapses after a time bound / N empty checks (iOS),
    or allow buy() from pending on iOS and handle storekit_duplicate_product_object.
R3. [Medium, analytics] :199-202,171-172 — approved Ask to Buy first seen as `restored` by the resume
    restore during a tracked buy is logged as restore. Fix: on iOS, restored during an in-flight buy
    counts as that buy's success.
R4. [Low] :26,199-201,210-213 — _buyInFlight/_pendingPlayToken are memory-only; pending completed
    after app restart logs iap_restore. Fix: persist the marker (SharedPreferences).
R5. [Low] :219,93-97,120-122 — iap_fail.error_code is always 'purchase_error' on Android (real code
    is in error.message), dropped for `not_started`, unbounded string on iOS. itemAlreadyOwned on buy
    neither grants nor restores. Fix: map billing response / whitelist + truncate; restore on
    itemAlreadyOwned.
R6. [Medium if hit] :188,33-35,132-134 — busy has no exit if no terminal update (Play OK with empty
    list, or no callback after launchBillingFlow). Fix: on resume while busy with no restore waiter,
    re-query then return to idle.
Also fix: R7 ack retry only ~3 s — on resume re-query when an ack is outstanding.
Tests: cover R1-R7 with tests that fail when the fix is removed; reset _buyInFlight/_pendingPlayToken
in tearDown (expose a @visibleForTesting reset). Surviving mutations to kill: _endBuy after lapsed
pending (:165), token reset in _endBuy (:101), _buyInFlight guards (:120,:122,:186,:189), stream error
while pending (:51), waiter identity (:207), _restoreWaiter in init gate (:35), restore awaiting init
(:127), !Ads.enabled in buy (:112), unspecified-state mapping (:275).

# Round 4 (1ee9868) — R1-R7 and rounds 1-2 hold; money/entitlement safe on late results
# (late purchase still granted + acked, no double charge). Two defects remain; fix both.

S1. [Medium-High] lib/purchases.dart:97-101,213-218,328-330,341-358,52-53 — attribution (`_order`) is
    the same object as the UI lock, and every new exit (2-min sheet timer, 24 h expiry, resume
    re-query) drops both. Reproduced: >2 min checkout (adding a card/3DS) then pay ->
    iap_start, iap_fail{timeout}, iap_restore (no iap_success); slow then cancel -> no iap_cancel;
    Play pending paid after 24 h -> iap_restore; iOS Ask to Buy deferred after 2 min -> no marker
    written -> after relaunch state ready -> second buy() -> duplicate parent request (R2 again).
    Fix: separate the UI lock from the attempt record. On timeout release the lock but keep a
    persisted attempt with its start time; attribute a later purchased/pending to it by comparing
    purchase time (Android billingClientPurchase.purchaseTime, iOS transactionDate) to the start
    time. Do not log terminal iap_fail{timeout} while the sheet may still be open. A deferred iOS
    order must always write the pending marker.
S2. [Medium, regression] :192, 278-283 — buy goes through runWithClientNonRetryable and every query is
    gated on isAvailable() (also non-retryable), so after a failed startConnection or a dropped
    connection nothing reconnects until process restart. Reproduced: setup fails at launch then
    clears -> init()/restore() 'error' forever; drop after listing -> every buy() logs
    iap_fail{serviceDisconnected}, no sheet, 0 reconnects.
    Fix: launchBillingFlow via runWithClient (keep the _order guard and 10 s timeout); when
    isAvailable() is false on Android make one time-bounded retryable call before 'error'.
Also: cap marker `expires` to now+24h when read (clock moved back / corrupted value blocks buy());
use wall-clock (persisted start time) for the 24 h exit, not only an in-process timer.
Tests for S1/S2 and the cap must fail when the fix is removed.

# Round 5 (b3c7d71) — no blocking defects (money, entitlement, stuck state, duplicate parent requests,
# reconnect loops all hold). One Medium analytics fix, then A2 is closed.

T1. [Medium] lib/purchases.dart:78-91 (used :414,:420,:438) — matches() compares store-server time
    to device-clock `started` with zero tolerance and ignores `locked` when a time exists. Device
    clock 30 s ahead + pay 8 s after tap -> iap_restore instead of iap_success (Play and iOS);
    Play pending then paid -> marker removed, payment logs iap_restore despite same token.
    Fix: Android -> attribute while locked regardless of time; token == playToken -> skip time test;
    otherwise time >= started - 10 min allowance. Adjust test/purchases_test.dart:700-714 (keep the
    earlier-transaction guard for iOS only, outside the allowance). Tests must fail without the fix.
Known low items accepted for now (no money/entitlement impact): lingering attempt re-queries on resume,
Play pending >24 h then re-tap, re-tap after resume-unlock, startConnection throwing in plugin.
