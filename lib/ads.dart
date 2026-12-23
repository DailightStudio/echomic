import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'analytics.dart';
import 'audio_engine.dart';
import 'notice.dart';
import 'premium.dart';

/// AdMob setup: consent (UMP) first, then SDK init. A banner while singing and
/// one interstitial after Stop ([StopInterstitial]) — nothing full-screen ever
/// interrupts a live mic/echo session.
class Ads {
  Ads._();

  static const _removedKey = 'adsRemoved';

  /// True once the user owns remove_ads. Listened to by AdBanner.
  static final ValueNotifier<bool> removed = ValueNotifier(false);
  static bool get enabled => !removed.value;

  /// Set by [loadEntitlement], so a remembered slot is read in the first frame.
  static SharedPreferences? _prefs;
  static const _slotPrefix = 'adSlot.';

  /// Call before runApp so entitled users never start ad initialization.
  static Future<void> loadEntitlement() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      removed.value = prefs.getBool(_removedKey) ?? false;
    } catch (e) {
      debugPrint('loading ad entitlement failed: $e');
    }
  }

  /// Suppress ads immediately and save the entitlement for the next launch.
  static Future<void> grantRemoveAds() async {
    removed.value = true;
    StopInterstitial._discard();
    RewardedUnlock._discard();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_removedKey, true);
    } catch (e) {
      debugPrint('saving ad entitlement failed: $e');
    }
  }

  static String _slotKey((int, bool) window) =>
      '$_slotPrefix${window.$1}.${window.$2}';

  /// The banner slot's height the last time it was sized for [window].
  static int? _slotHeight((int, bool) window) =>
      _prefs?.getInt(_slotKey(window));

  /// A null [height] (no banner size for this window) forgets it.
  static Future<void> _rememberSlot((int, bool) window, int? height) async {
    try {
      height == null
          ? await _prefs?.remove(_slotKey(window))
          : await _prefs?.setInt(_slotKey(window), height);
    } catch (e) {
      debugPrint('saving ad slot failed: $e');
    }
  }

  /// Consent is not per window: without it no window gets a slot.
  static Future<void> _forgetSlots() async {
    try {
      for (final key in [...?_prefs?.getKeys()]) {
        if (key.startsWith(_slotPrefix)) await _prefs?.remove(key);
      }
    } catch (e) {
      debugPrint('forgetting ad slots failed: $e');
    }
  }

  // AdMob account pub-3035772295627652, apps "에코마이크 Android/iOS".
  static const _bannerAndroid = 'ca-app-pub-3035772295627652/2012207743';
  static const _bannerIos = 'ca-app-pub-3035772295627652/1888170381';
  static const _interstitialAndroid = 'ca-app-pub-3035772295627652/5825052564';
  static const _interstitialIos = 'ca-app-pub-3035772295627652/5163631023';
  // Google's public test units — debug builds must never request live ads.
  static const _testBannerAndroid = 'ca-app-pub-3940256099942544/9214589741';
  static const _testBannerIos = 'ca-app-pub-3940256099942544/2435281174';
  static const _testInterstitialAndroid =
      'ca-app-pub-3940256099942544/1033173712';
  static const _testInterstitialIos = 'ca-app-pub-3940256099942544/4411468910';
  // AdMob rewarded units "echomic_rewarded_trial" (reward 15 minutes),
  // created 2026-12-21. Never ship a test id in release.
  static const _rewardedAndroid = 'ca-app-pub-3035772295627652/1142964657';
  static const _rewardedIos = 'ca-app-pub-3035772295627652/7605943990';
  // Google's published rewarded test units (google_mobile_ads example app).
  static const _testRewardedAndroid = 'ca-app-pub-3940256099942544/5224354917';
  static const _testRewardedIos = 'ca-app-pub-3940256099942544/1712485313';

  static String _pick(
          String ios, String android, String testIos, String testAndroid) =>
      kReleaseMode
          ? (Platform.isIOS ? ios : android)
          : (Platform.isIOS ? testIos : testAndroid);

  static String get bannerUnitId =>
      _pick(_bannerIos, _bannerAndroid, _testBannerIos, _testBannerAndroid);
  static String get interstitialUnitId => _pick(_interstitialIos,
      _interstitialAndroid, _testInterstitialIos, _testInterstitialAndroid);
  static String get rewardedUnitId => _pick(
      _rewardedIos, _rewardedAndroid, _testRewardedIos, _testRewardedAndroid);

  /// iOS never shows the ATT prompt, so ads are requested non-personalized
  /// there (no tracking to declare in the App Store privacy label).
  static AdRequest get request => AdRequest(nonPersonalizedAds: Platform.isIOS);

  static Future<void>? _ready;

  /// A later test must not await a future from an earlier test's fake-async zone.
  @visibleForTesting
  static void resetForTesting() {
    _ready = null;
    _prefs = null;
    StopInterstitial._ad = null;
    StopInterstitial._loading = false;
    StopInterstitial._lastShown = null;
  }

  /// Idempotent. Resolves once ads may be requested (consent gathered or not
  /// required). Never throws — a consent/SDK failure just means no banner.
  static Future<void> init() => enabled ? (_ready ??= _init()) : Future.value();

  static Future<void> _init() async {
    try {
      await _gatherConsent();
      if (!enabled) return;
      final canRequestAds = await ConsentInformation.instance.canRequestAds();
      if (canRequestAds && enabled) {
        await MobileAds.instance.initialize();
      }
    } catch (e) {
      debugPrint('ads init failed: $e');
    }
  }

  static Future<void> _gatherConsent() async {
    final done = Completer<void>();
    ConsentInformation.instance.requestConsentInfoUpdate(
      ConsentRequestParameters(),
      () {
        if (enabled) {
          ConsentForm.loadAndShowConsentFormIfRequired((_) => done.complete());
        } else {
          done.complete();
        }
      },
      (_) => done.complete(),
    );
    return done.future;
  }
}

/// Screens shorter than this (dp) get the 50 dp banner instead of the large
/// anchored one (112-128 dp); see [_AdBannerState._load].
@visibleForTesting
const double kLargeBannerMinScreenHeight = 700;

/// Anchored adaptive banner pinned under the Start button. Reserves its slot as
/// soon as the size is known, before the ad arrives: if the slot appeared on
/// load, the Start button would jump up under a thumb already on its way and the
/// tap would land on the ad. It keeps the slot for the screen's life; only a
/// resized window gets a new size, and a new banner only if the size changed.
/// The size is known only after consent, so its height is remembered per window
/// and reserved from the first frame of the next launch.
class AdBanner extends StatefulWidget {
  const AdBanner({super.key});

  @override
  State<AdBanner> createState() => _AdBannerState();
}

class _AdBannerState extends State<AdBanner> {
  BannerAd? _ad;
  AdSize? _size;
  // The remembered height, holding the slot until the first pick answers.
  int? _reserved;
  // What the size was picked for: window width (dp) and whether it is tall
  // enough for the large banner. Null until the first request.
  (int, bool)? _pickedFor;
  int _pick = 0; // a pick still in flight when the next one starts is dropped
  Timer? _repick;
  bool _loaded = false;
  Timer? _retry;
  int _failures = 0;
  // A notice's bar lies over the slot: a tap aimed at it, or one just behind
  // it, must not open the ad.
  final ValueNotifier<bool> _covered = ValueNotifier(false);
  Timer? _uncover;
  static const _afterBar = Duration(seconds: 1);

  @override
  void initState() {
    super.initState();
    Ads.removed.addListener(_onEntitlementChanged);
    noticeOnScreen.addListener(_onNotice);
    _onNotice();
  }

  void _onNotice() {
    _uncover?.cancel();
    if (noticeOnScreen.value) {
      _covered.value = true;
    } else if (_covered.value) {
      _uncover = Timer(_afterBar, () => _covered.value = false);
    }
  }

  void _onEntitlementChanged() {
    if (!Ads.enabled) _discard();
  }

  void _discard() {
    _retry?.cancel();
    final ad = _ad;
    _ad = null;
    ad?.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // One request per window size. _ad is only set after several awaits, so
    // checking it here let a second didChangeDependencies start a second request;
    // the first frame also reports width 0 on Android, and that request failed
    // ("doesn't meet size requirements") and could clear the good one's slot.
    final window = MediaQuery.sizeOf(context);
    final width = window.width.truncate();
    if (width <= 0) return; // runs again when the window metrics arrive
    final want = (width, window.height >= kLargeBannerMinScreenHeight);
    if (want == _pickedFor) {
      _repick?.cancel(); // resized back before the new pick started
      return;
    }
    if (_pickedFor == null) {
      _reserved = Ads._slotHeight(want);
      _load(want);
      return;
    }
    // The window was resized (split screen, a fold): the size picked for the old
    // one no longer fits it. Pick again once the resize has settled; a drag
    // reports many sizes and each pick is an ad request.
    _repick?.cancel();
    _repick = Timer(_resizeSettle, () => _load(want));
  }

  Future<void> _load((int, bool) want) async {
    final (width, tall) = want;
    final pick = ++_pick;
    final first = _pickedFor == null;
    _pickedFor = want;
    bool stale() => !mounted || !Ads.enabled || pick != _pick;
    try {
      await Ads.init();
      if (stale()) return;
      if (!await ConsentInformation.instance.canRequestAds()) {
        Ads._forgetSlots();
        if (!stale()) _release();
        return;
      }
      if (stale()) return;
      // The large anchored banner (twice the height of the standard one, so it earns more),
      // but only where the screen can spare it: on a short phone the live card, the
      // volume/echo sliders and the Start button leave the settings no room beside it.
      // (google_mobile_ads 9.1 ignored "large" natively and left a dead band; fixed in 9.2.)
      // The fixed 320 dp banner does not fit a narrower window (no ad at all);
      // there the standard anchored adaptive banner takes the width that is there.
      final AdSize? size = tall
          ? await AdSize.getLargeAnchoredAdaptiveBannerAdSize(width)
          : width >= AdSize.banner.width
              ? AdSize.banner
              // Deprecated in favour of the large one, which is the size a short
              // window cannot spare; nothing else gives a 50 dp class adaptive banner.
              // ignore: deprecated_member_use
              : await AdSize.getCurrentOrientationAnchoredAdaptiveBannerAdSize(
                  width);
      if (stale()) return;
      Ads._rememberSlot(want, size?.height);
      if (first && size == null) return _release();
      // The same size again (the fixed banner in a wider window, say): the banner
      // on screen still fits. Dropping it would cost a request and blank the slot.
      if (size == _size && _ad != null) return;
      // A new pick replaces the banner of the old size.
      _discard();
      _failures = 0;
      setState(() {
        _size = size;
        _reserved = null;
        _loaded = false;
      });
      if (size != null) _request(size);
    } catch (e) {
      debugPrint('banner size pick failed: $e');
      if (stale()) return;
      // Nothing was picked: whatever size the window reports next is asked
      // again. The remembered height stays for the next launch.
      _pickedFor = (0, false);
      _release();
    }
  }

  /// No banner for this window: give the reserved slot back.
  void _release() {
    if (_reserved != null) setState(() => _reserved = null);
  }

  static const _resizeSettle = Duration(milliseconds: 300);

  // A failed load (no-fill is common) keeps the slot and tries again later.
  // Giving the slot back would move the Start button under the user's thumb,
  // the jump the slot exists to prevent. Retries back off (1, 2, 4 min), stop
  // after [_maxRetries], and wait while the app is not on screen: a session
  // can run in the background for a long time and nobody sees the banner.
  void _request(AdSize size) {
    if (!Ads.enabled) return;
    _ad = BannerAd(
      adUnitId: Ads.bannerUnitId,
      size: size,
      request: Ads.request,
      listener: BannerAdListener(
        onAdLoaded: (ad) {
          if (mounted && Ads.enabled && identical(_ad, ad)) {
            setState(() => _loaded = true);
          }
        },
        onAdFailedToLoad: (ad, err) {
          if (!identical(_ad, ad)) return;
          debugPrint('banner failed: $err');
          ad.dispose();
          _ad = null;
          if (mounted && Ads.enabled && _failures < _maxRetries) {
            _retry = Timer(
                _retryBase * (1 << _failures++), () => _retryWhenVisible(size));
          }
        },
      ),
    )..load();
  }

  void _retryWhenVisible(AdSize size) {
    if (!mounted || !Ads.enabled) return;
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _request(size);
    } else {
      _retry = Timer(_retryBase, () => _retryWhenVisible(size));
    }
  }

  static const _retryBase = Duration(minutes: 1);
  static const _maxRetries = 3;

  @override
  void dispose() {
    Ads.removed.removeListener(_onEntitlementChanged);
    noticeOnScreen.removeListener(_onNotice);
    _uncover?.cancel();
    _covered.dispose();
    _repick?.cancel();
    _discard();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: Ads.removed,
        builder: (context, removed, child) {
          final size = _size;
          final height = size?.height ?? _reserved;
          if (removed || height == null) return const SizedBox.shrink();
          final ad = _ad;
          return SizedBox(
            width: size?.width.toDouble(),
            height: height.toDouble(),
            child: ValueListenableBuilder<bool>(
              valueListenable: _covered,
              builder: (context, covered, child) =>
                  AbsorbPointer(absorbing: covered, child: child),
              child: _loaded && ad != null ? AdWidget(ad: ad) : null,
            ),
          );
        },
      );
}

/// Full-screen ad at a natural break: right after the user stops singing.
/// Never mid-session. Only after a real session and at most once per [_minGap],
/// so a quick start/stop to tweak settings does not trigger it. The first
/// [_graceSessions] real sessions never show one: a full-screen ad on the
/// first Stop of a fresh install reads as the reason to uninstall.
class StopInterstitial {
  StopInterstitial._();

  static const _minSession = Duration(seconds: 60);
  static const _minGap = Duration(minutes: 3);
  static const _graceSessions = 3;
  static const _sessionsKey = 'adSessions';
  // How long [maybeShow] waits for an ad that never says it came up, and for
  // one that came up and never says it left.
  static const _noAd = Duration(seconds: 5);
  static const _longestAd = Duration(minutes: 2);

  static InterstitialAd? _ad;
  static bool _loading = false;
  static DateTime? _lastShown;

  static void _discard() {
    _ad?.dispose();
    _ad = null;
  }

  static Future<void> preload() async {
    if (!Ads.enabled) return;
    if (_ad != null || _loading) return;
    await Ads.init();
    if (!Ads.enabled) return;
    if (!await ConsentInformation.instance.canRequestAds()) return;
    if (!Ads.enabled || _ad != null || _loading) return;
    _loading = true;
    await InterstitialAd.load(
      adUnitId: Ads.interstitialUnitId,
      request: Ads.request,
      adLoadCallback: InterstitialAdLoadCallback(
        onAdLoaded: (ad) {
          _loading = false;
          if (!Ads.enabled) {
            ad.dispose();
            return;
          }
          _ad = ad;
        },
        onAdFailedToLoad: (err) {
          _loading = false;
          debugPrint('interstitial failed: $err');
        },
      ),
    );
  }

  /// Call after the audio engine has stopped.
  /// Returns true when the ad has been handed off to the SDK for display, and
  /// only once it has left the screen: what follows would run out unseen.
  /// With [show] false the session is still counted toward the grace period
  /// but no ad is shown (something else, e.g. the score sheet, owns the break).
  static Future<bool> maybeShow(Duration session, {bool show = true}) async {
    if (!Ads.enabled) return false;
    if (session < _minSession) {
      if (_ad == null) preload();
      return false;
    }
    final p = await SharedPreferences.getInstance();
    if (!Ads.enabled) return false;
    final sessions = (p.getInt(_sessionsKey) ?? 0) + 1;
    await p.setInt(_sessionsKey, sessions);
    if (!Ads.enabled || !show) return false;
    final ad = _ad;
    final last = _lastShown;
    if (ad == null ||
        sessions <= _graceSessions ||
        (last != null && DateTime.now().difference(last) < _minGap)) {
      if (ad == null) preload();
      return false;
    }
    _ad = null;
    final over = Completer<void>();
    Timer? guard;
    AppLifecycleListener? front;
    void end() {
      if (over.isCompleted) return;
      guard?.cancel();
      front?.dispose();
      over.complete();
    }

    // Neither callback may come. Back in front after the ad took the screen
    // counts as dismissed; where it never takes it (or never reports to),
    // time ends the wait.
    var left = false;
    front = AppLifecycleListener(onStateChange: (state) {
      if (state != AppLifecycleState.resumed) {
        left = true;
        guard?.cancel();
      } else if (left) {
        end();
      }
    });
    guard = Timer(_noAd, end);
    ad.fullScreenContentCallback = FullScreenContentCallback(
      onAdShowedFullScreenContent: (_) {
        Analytics.adInterstitialShown();
        if (left || over.isCompleted) return;
        guard?.cancel();
        guard = Timer(_longestAd, end);
      },
      onAdDismissedFullScreenContent: (ad) {
        ad.dispose();
        preload();
        end();
      },
      onAdFailedToShowFullScreenContent: (ad, err) {
        ad.dispose();
        preload();
        end();
      },
    );
    _lastShown = DateTime.now();
    ad.show();
    await over.future;
    return true;
  }
}

/// Rewarded video that unlocks Premium features for [Premium.trialLength].
/// The banner stays. Never offered to owners: every entry point returns early
/// when ads are off. The trial is granted only from the SDK's earned-reward
/// callback, never on dismiss or failure.
class RewardedUnlock {
  RewardedUnlock._();

  static RewardedAd? _ad;
  static bool _loading = false;
  static bool _showing = false;

  static void _discard() {
    _ad?.dispose();
    _ad = null;
    available.value = false;
  }

  /// True while a loaded ad waits for [show]; lets the Premium sheet reveal
  /// its button when the load finishes.
  static final ValueNotifier<bool> available = ValueNotifier(false);

  /// A loaded ad is ready for [show].
  static bool get ready => Ads.enabled && _ad != null;

  static Future<void> preload() async {
    final unitId = Ads.rewardedUnitId;
    if (!Ads.enabled || unitId.isEmpty) return;
    if (_ad != null || _loading || _showing) return;
    _loading = true;
    try {
      await Ads.init();
      if (!Ads.enabled || !await ConsentInformation.instance.canRequestAds()) {
        _loading = false;
        return;
      }
      if (!Ads.enabled) {
        _loading = false;
        return;
      }
      await RewardedAd.load(
        adUnitId: unitId,
        request: Ads.request,
        rewardedAdLoadCallback: RewardedAdLoadCallback(
          onAdLoaded: (ad) {
            _loading = false;
            if (!Ads.enabled) {
              ad.dispose();
              return;
            }
            _ad = ad;
            available.value = true;
          },
          onAdFailedToLoad: (err) {
            _loading = false;
            debugPrint('rewarded failed: $err');
            Analytics.rewardedFail('load_${err.code}');
          },
        ),
      );
    } catch (e) {
      _loading = false;
      debugPrint('rewarded preload failed: $e');
    }
  }

  /// Shows the loaded ad. Completes when it closes; true when the reward was
  /// earned and the trial granted. False when owned, nothing loaded, another ad
  /// is in flight, or the user closed it early.
  static Future<bool> show() async {
    if (!Ads.enabled || _showing) return false;
    if (AudioEngine.instance.isRunning) {
      // Nothing full-screen ever interrupts a live mic session.
      debugPrint('rewarded ad refused: mic session running');
      return false;
    }
    final ad = _ad;
    if (ad == null) {
      preload();
      return false;
    }
    _ad = null;
    available.value = false;
    _showing = true;
    final round = RewardedRound();
    final done = Completer<bool>();
    ad.fullScreenContentCallback = FullScreenContentCallback(
      onAdShowedFullScreenContent: (_) => Analytics.rewardedShown(),
      onAdDismissedFullScreenContent: (ad) {
        ad.dispose();
        _showing = false;
        preload();
        round.dismissed().then((earned) {
          if (!done.isCompleted) done.complete(earned);
        });
      },
      onAdFailedToShowFullScreenContent: (ad, err) {
        ad.dispose();
        _showing = false;
        round.failed('show_${err.code}');
        preload();
        if (!done.isCompleted) done.complete(false);
      },
    );
    try {
      await ad.show(onUserEarnedReward: (_, __) => round.earned());
    } catch (e) {
      debugPrint('rewarded show failed: $e');
      ad.dispose();
      _showing = false;
      round.failed('show_exception');
      if (!done.isCompleted) done.complete(false);
    }
    return done.future;
  }
}

/// State of one rewarded showing. Split out of [RewardedUnlock.show] so the
/// grant rule (only on the earned callback) is testable without the SDK.
@visibleForTesting
class RewardedRound {
  bool _earned = false;
  final Completer<void> _granted = Completer<void>();

  /// The SDK's earned-reward callback: the only place a trial is granted.
  Future<void> earned() async {
    if (_earned) return;
    _earned = true;
    try {
      if (await Premium.grantTrial(Premium.trialLength)) {
        Analytics.rewardedEarned();
      }
    } finally {
      _granted.complete();
    }
  }

  /// The ad closed. Returns whether the reward was earned. The SDK can deliver
  /// the earned callback just after the dismiss callback, so wait up to [wait]
  /// for it (and for the grant to finish) before answering.
  Future<bool> dismissed({
    Duration wait = const Duration(milliseconds: 500),
  }) async {
    if (!_granted.isCompleted) {
      await _granted.future.timeout(wait, onTimeout: () {});
    }
    return _earned;
  }

  void failed(String code) => Analytics.rewardedFail(code);
}
