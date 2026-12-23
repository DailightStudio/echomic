import 'dart:async';

import 'package:echomic/ads.dart';
import 'package:echomic/analytics.dart';
import 'package:echomic/main.dart';
import 'package:echomic/premium.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:google_mobile_ads/src/ad_instance_manager.dart';
import 'package:google_mobile_ads/src/ump/user_messaging_codec.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _deck = Key('controlDeck');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    Ads.resetForTesting();
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() {
    Ads.removed.value = false;
    Premium.reset();
    Analytics.logTap = null;
  });

  test('ads are enabled when no entitlement is saved', () async {
    await Ads.loadEntitlement();
    expect(Ads.enabled, isTrue);
  });

  test('loads the saved remove-ads entitlement', () async {
    SharedPreferences.setMockInitialValues({'adsRemoved': true});
    await Ads.loadEntitlement();
    expect(Ads.enabled, isFalse);
  });

  test('grant disables ads and saves the entitlement', () async {
    await Ads.grantRemoveAds();
    expect(Ads.removed.value, isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('adsRemoved'), isTrue);
  });

  test('an entitled session does not count toward interstitials', () async {
    SharedPreferences.setMockInitialValues({'adSessions': 3});
    Ads.removed.value = true;
    expect(
        await StopInterstitial.maybeShow(const Duration(minutes: 5)), isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('adSessions'), 3);
  });

  test('rewarded: no load, no show and no grant when ads are removed',
      () async {
    Ads.removed.value = true;
    await RewardedUnlock.preload();
    expect(RewardedUnlock.ready, isFalse);
    expect(await RewardedUnlock.show(), isFalse);
    expect(Premium.active.value, isFalse);
  });

  test('rewarded: earned callback grants a trial and logs once', () async {
    final events = <String>[];
    Analytics.logTap = (name, _) => events.add(name);
    await Premium.load();
    final round = RewardedRound();
    await round.earned();
    await round.earned();
    expect(Premium.active.value, isTrue);
    expect(Premium.trialLeft, isNotNull);
    expect(await round.dismissed(), isTrue);
    expect(events, ['rewarded_earned']);
  });

  test('rewarded: an earned callback just after dismiss still counts',
      () async {
    await Premium.load();
    final round = RewardedRound();
    final answer = round.dismissed();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    unawaited(round.earned());
    expect(await answer, isTrue);
    expect(Premium.active.value, isTrue);
  });

  test(
      'rewarded: no earned callback after dismiss answers false after the wait',
      () async {
    final round = RewardedRound();
    final sw = Stopwatch()..start();
    expect(
        await round.dismissed(wait: const Duration(milliseconds: 50)), isFalse);
    expect(sw.elapsedMilliseconds, lessThan(400));
  });

  test('a scored stop (show: false) still counts the session', () async {
    SharedPreferences.setMockInitialValues({'adSessions': 1});
    expect(
        await StopInterstitial.maybeShow(const Duration(minutes: 5),
            show: false),
        isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('adSessions'), 2);
  });

  test('rewarded: dismiss or failure without reward grants nothing', () async {
    final events = <String>[];
    Analytics.logTap = (name, p) => events.add(name);
    await Premium.load();
    final round = RewardedRound();
    expect(await round.dismissed(wait: Duration.zero), isFalse);
    round.failed('show_3');
    expect(Premium.active.value, isFalse);
    expect(Premium.trialLeft, isNull);
    expect(events, ['rewarded_fail']);
  });

  testWidgets('banner has no ad or reserved space when removed',
      (tester) async {
    Ads.removed.value = true;
    await tester.pumpWidget(const MaterialApp(home: Center(child: AdBanner())));
    expect(find.byType(AdWidget), findsNothing);
    expect(tester.getSize(find.byType(AdBanner)), Size.zero);
  });

  /// The ad plugin and consent mocked so a banner can be sized and "requested".
  /// Returns the ids requested so far; [sizeCalls] collects the size lookups.
  /// The method named [fails] throws; [interstitials] collects their ids.
  List<int> mockBannerPlugin(WidgetTester tester, List<String> sizeCalls,
      {List<int>? disposed,
      bool consent = true,
      bool noSize = false,
      String? fails,
      List<int>? interstitials}) {
    final consentChannel = MethodChannel(
      'plugins.flutter.io/google_mobile_ads/ump',
      StandardMethodCodec(UserMessagingCodec()),
    );
    final adChannel = MethodChannel(
      'plugins.flutter.io/google_mobile_ads',
      StandardMethodCodec(AdMessageCodec()),
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    final requestedIds = <int>[];
    addTearDown(() {
      messenger.setMockMethodCallHandler(consentChannel, null);
      messenger.setMockMethodCallHandler(adChannel, null);
    });
    messenger.setMockMethodCallHandler(consentChannel, (call) async {
      if (call.method == fails) throw PlatformException(code: 'failed');
      switch (call.method) {
        case 'ConsentInformation#requestConsentInfoUpdate':
        case 'UserMessagingPlatform#loadAndShowConsentFormIfRequired':
          return null;
        case 'ConsentInformation#canRequestAds':
          return consent;
        default:
          throw MissingPluginException(call.method);
      }
    });
    messenger.setMockMethodCallHandler(adChannel, (call) async {
      if (call.method == fails) throw PlatformException(code: 'failed');
      switch (call.method) {
        case '_init':
          return null;
        case 'MobileAds#initialize':
          return InitializationStatus({});
        // google_mobile_ads >= 9.2 sizes the large anchored banner natively
        // (9.1 ignored isLarge, so the slot was twice the creative); 200 is
        // what the mock reports for it. The standard anchored one (100 here) is
        // only for windows narrower than the fixed 320 dp banner.
        case 'AdSize#getLargeAnchoredAdaptiveBannerAdSize':
          sizeCalls.add(call.method);
          return noSize ? null : 200;
        case 'AdSize#getAnchoredAdaptiveBannerAdSize':
          sizeCalls.add(call.method);
          return 100;
        case 'loadBannerAd':
          requestedIds.add(call.arguments['adId'] as int);
          return null;
        case 'loadInterstitialAd':
          interstitials?.add(call.arguments['adId'] as int);
          return null;
        case 'loadRewardedAd':
        case 'showAdWithoutView':
          return null;
        case 'disposeAd':
          disposed?.add(call.arguments['adId'] as int);
          return null;
        default:
          throw MissingPluginException(call.method);
      }
    });

    return requestedIds;
  }

  testWidgets('a tall phone gets the large anchored banner, no dead band',
      (tester) async {
    tester.view.physicalSize = const Size(411, 891);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final sizeCalls = <String>[];
    final requestedIds = mockBannerPlugin(tester, sizeCalls);
    await tester.pumpWidget(const MaterialApp(home: Center(child: AdBanner())));
    await tester.pumpAndSettle();
    expect(sizeCalls, ['AdSize#getLargeAnchoredAdaptiveBannerAdSize']);
    expect(tester.getSize(find.byType(AdBanner)).height, 200);
    expect(requestedIds, hasLength(1));
  });

  testWidgets('a short phone gets the 50 dp banner so the settings keep room',
      (tester) async {
    tester.view.physicalSize = const Size(360, kLargeBannerMinScreenHeight - 1);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final sizeCalls = <String>[];
    final requestedIds = mockBannerPlugin(tester, sizeCalls);
    await tester.pumpWidget(const MaterialApp(home: Center(child: AdBanner())));
    await tester.pumpAndSettle();
    expect(sizeCalls, isEmpty);
    expect(tester.getSize(find.byType(AdBanner)),
        Size(AdSize.banner.width.toDouble(), 50));
    expect(requestedIds, hasLength(1));
  });

  // Round 4, finding 5: the fixed 320 dp banner got no ad in a narrower window.
  testWidgets('a window under 320 dp gets an adaptive banner of its width',
      (tester) async {
    tester.view.physicalSize = const Size(300, 500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final sizeCalls = <String>[];
    final requestedIds = mockBannerPlugin(tester, sizeCalls);
    await tester.pumpWidget(const MaterialApp(home: Center(child: AdBanner())));
    await tester.pumpAndSettle();
    expect(sizeCalls, ['AdSize#getAnchoredAdaptiveBannerAdSize']);
    expect(tester.getSize(find.byType(AdBanner)), const Size(300, 100));
    expect(requestedIds, hasLength(1));
  });

  // Round 4, finding 2: the size was picked once, so the large slot stayed in a
  // window resized (split screen) to where it leaves the settings no room.
  testWidgets('a resized window gets a banner picked for its new size',
      (tester) async {
    tester.view.physicalSize = const Size(411, 891);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final sizeCalls = <String>[];
    final disposedIds = <int>[];
    final requestedIds =
        mockBannerPlugin(tester, sizeCalls, disposed: disposedIds);
    await tester.pumpWidget(const MaterialApp(home: Center(child: AdBanner())));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(AdBanner)).height, 200);

    // A resize in steps (a dragged divider) is one new request, not one per step.
    for (final height in [700.0, 500.0, 420.0]) {
      tester.view.physicalSize = Size(411, height);
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(requestedIds, hasLength(1));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(AdBanner)),
        Size(AdSize.banner.width.toDouble(), 50));
    expect(requestedIds, hasLength(2));
    expect(disposedIds, [requestedIds.first]);

    // Back to the full screen before the pick: the banner on screen stays.
    tester.view.physicalSize = const Size(411, 891);
    await tester.pump(const Duration(milliseconds: 100));
    tester.view.physicalSize = const Size(411, 420);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(requestedIds, hasLength(2));

    tester.view.physicalSize = const Size(411, 891);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(AdBanner)).height, 200);
    expect(requestedIds, hasLength(3));
    expect(disposedIds, requestedIds.sublist(0, 2));
  });

  testWidgets('granting entitlement collapses and disposes an active banner',
      (tester) async {
    tester.view.physicalSize = const Size(411, 891);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final disposedIds = <int>[];
    final requestedIds =
        mockBannerPlugin(tester, <String>[], disposed: disposedIds);
    expect(Ads.removed.value, isFalse);
    await tester.pumpWidget(const MaterialApp(home: Center(child: AdBanner())));
    await tester.pumpAndSettle();
    final banner = find.byType(AdBanner);
    expect(tester.getSize(banner).height, 200);
    expect(requestedIds, hasLength(1));
    expect(disposedIds, isEmpty);

    Ads.removed.value = true;
    await tester.pump();
    expect(tester.getSize(banner), Size.zero);
    expect(disposedIds, requestedIds);
  });

  // The slot's height is known only after consent and the size pick, so every
  // launch moved the buttons once. It is now remembered for the next one.
  const banner = Center(child: AdBanner());

  void window(WidgetTester tester, double width, double height) {
    tester.view.physicalSize = Size(width, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  /// A new process over the same prefs, as main() starts one. Returns after the
  /// first frame: nothing asynchronous has answered yet.
  Future<void> launch(WidgetTester tester,
      [Widget app = const MaterialApp(home: banner)]) async {
    await tester.pumpWidget(const SizedBox());
    Ads.resetForTesting();
    await Ads.loadEntitlement();
    await tester.pumpWidget(app);
  }

  double slot(WidgetTester tester) =>
      tester.getSize(find.byType(AdBanner)).height;

  for (final (size, height) in [
    (const Size(411, 891), 200.0),
    (const Size(360, 640), 50.0),
  ]) {
    testWidgets(
        'a second launch reserves the $height dp slot from frame one and no '
        'button moves at $size', (tester) async {
      SharedPreferences.setMockInitialValues({'guideShown': true});
      final messenger = tester.binding.defaultBinaryMessenger;
      const audio = MethodChannel('com.dailightstudio.echomic/audio');
      const events = EventChannel('com.dailightstudio.echomic/events');
      messenger.setMockMethodCallHandler(
          audio,
          (call) async =>
              call.method == 'routeInfo' ? <String, Object?>{} : null);
      messenger.setMockStreamHandler(
          events, MockStreamHandler.inline(onListen: (args, sink) {}));
      addTearDown(() {
        messenger.setMockMethodCallHandler(audio, null);
        messenger.setMockStreamHandler(events, null);
      });
      window(tester, size.width, size.height);
      mockBannerPlugin(tester, <String>[]);

      await launch(tester, const EchomicApp());
      expect(slot(tester), 0, reason: 'a first launch has nothing to go by');
      await tester.pumpAndSettle();
      expect(slot(tester), height);
      final settled = tester.getRect(find.byKey(_deck));

      await launch(tester, const EchomicApp());
      expect(slot(tester), height);
      expect(tester.getRect(find.byKey(_deck)), settled);
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byKey(_deck)), settled);
    });
  }

  testWidgets('no slot is reserved for a premium user', (tester) async {
    window(tester, 411, 891);
    mockBannerPlugin(tester, <String>[]);
    await launch(tester);
    await tester.pumpAndSettle();
    await launch(tester);
    expect(slot(tester), 200);
    await Ads.grantRemoveAds();
    await launch(tester);
    expect(slot(tester), 0);
    await tester.pumpAndSettle();
    expect(slot(tester), 0);
  });

  testWidgets('without consent the slot is given up and forgotten',
      (tester) async {
    window(tester, 411, 891);
    mockBannerPlugin(tester, <String>[]);
    await launch(tester);
    await tester.pumpAndSettle();
    mockBannerPlugin(tester, <String>[], consent: false);
    await launch(tester);
    expect(slot(tester), 200, reason: 'consent has not answered yet');
    await tester.pumpAndSettle();
    expect(slot(tester), 0);
    await launch(tester);
    expect(slot(tester), 0);
    await tester.pumpAndSettle();
    expect(slot(tester), 0);
  });

  testWidgets('a pick that returns no size forgets the slot', (tester) async {
    window(tester, 411, 891);
    mockBannerPlugin(tester, <String>[]);
    await launch(tester);
    await tester.pumpAndSettle();
    mockBannerPlugin(tester, <String>[], noSize: true);
    await launch(tester);
    expect(slot(tester), 200);
    await tester.pumpAndSettle();
    expect(slot(tester), 0);
    await launch(tester);
    expect(slot(tester), 0);
    await tester.pumpAndSettle();
  });

  for (final step in [
    'ConsentInformation#canRequestAds',
    'AdSize#getLargeAnchoredAdaptiveBannerAdSize',
  ]) {
    testWidgets('a pick that throws at $step gives the slot back and retries',
        (tester) async {
      window(tester, 411, 891);
      mockBannerPlugin(tester, <String>[]);
      await launch(tester);
      await tester.pumpAndSettle();

      mockBannerPlugin(tester, <String>[], fails: step);
      await launch(tester);
      expect(slot(tester), 200);
      await tester.pumpAndSettle();
      expect(slot(tester), 0);
      await launch(tester);
      expect(slot(tester), 200, reason: 'a passing error forgets nothing');
      await tester.pumpAndSettle();

      final requested = mockBannerPlugin(tester, <String>[]);
      tester.view.physicalSize = const Size(411, 890);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(requested, hasLength(1));
      expect(slot(tester), 200);
    });
  }

  /// An interstitial loaded and handed to the SDK: [send] reports its events,
  /// [over] turns true when [StopInterstitial.maybeShow] completes.
  Future<({Future<void> Function(String) send, bool Function() over})>
      showInterstitial(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({'adSessions': 3});
    final ids = <int>[];
    mockBannerPlugin(tester, <String>[], interstitials: ids);
    unawaited(StopInterstitial.preload());
    await tester.pump();

    Future<void> send(String event) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'plugins.flutter.io/google_mobile_ads',
          StandardMethodCodec(AdMessageCodec())
              .encodeMethodCall(MethodCall('onAdEvent', {
            'adId': ids.first,
            'eventName': event,
            // ignore: invalid_use_of_protected_member
            'error': AdError(0, 'test', 'test'),
          })),
          null);
      await tester.pump();
    }

    await send('onAdLoaded');
    var over = false;
    unawaited(StopInterstitial.maybeShow(const Duration(minutes: 5))
        .then((shown) => over = shown));
    await tester.pump();
    return (send: send, over: () => over);
  }

  testWidgets('the stop flow waits for the interstitial to be dismissed',
      (tester) async {
    final ad = await showInterstitial(tester);
    await ad.send('onAdShowedFullScreenContent');
    await tester.pump(const Duration(minutes: 1));
    expect(ad.over(), isFalse);
    await ad.send('onAdDismissedFullScreenContent');
    expect(ad.over(), isTrue);
  });

  testWidgets('an interstitial that fails to show ends the wait',
      (tester) async {
    final ad = await showInterstitial(tester);
    expect(ad.over(), isFalse);
    await ad.send('onFailedToShowFullScreenContent');
    expect(ad.over(), isTrue);
  });

  testWidgets('back in front after the ad counts as dismissed', (tester) async {
    final ad = await showInterstitial(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(minutes: 5));
    expect(ad.over(), isFalse, reason: 'the ad still has the screen');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(ad.over(), isTrue);
  });

  testWidgets('an interstitial nothing is heard of ends the wait after 5 s',
      (tester) async {
    final ad = await showInterstitial(tester);
    await tester.pump(const Duration(seconds: 4));
    expect(ad.over(), isFalse);
    await tester.pump(const Duration(seconds: 2));
    expect(ad.over(), isTrue);
  });

  testWidgets('a shown interstitial never reported dismissed ends after 2 min',
      (tester) async {
    final ad = await showInterstitial(tester);
    await ad.send('onAdShowedFullScreenContent');
    await tester.pump(const Duration(seconds: 119));
    expect(ad.over(), isFalse);
    await tester.pump(const Duration(seconds: 2));
    expect(ad.over(), isTrue);
  });

  testWidgets('the slot is remembered per window width and height class',
      (tester) async {
    window(tester, 411, 891);
    mockBannerPlugin(tester, <String>[]);
    await launch(tester);
    await tester.pumpAndSettle();

    for (final other in [const Size(360, 891), const Size(411, 640)]) {
      tester.view.physicalSize = other;
      await launch(tester);
      expect(slot(tester), 0, reason: '$other was never seen');
      await tester.pumpAndSettle();
      expect(slot(tester), other.height < 700 ? 50 : 200);
    }

    tester.view.physicalSize = const Size(411, 891);
    await launch(tester);
    expect(slot(tester), 200);
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(411, 640);
    await launch(tester);
    expect(slot(tester), 50);
    await tester.pumpAndSettle();
    expect(slot(tester), 50);
  });
}
