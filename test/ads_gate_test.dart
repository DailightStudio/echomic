import 'dart:async';

import 'package:echomic/ads.dart';
import 'package:echomic/analytics.dart';
import 'package:echomic/premium.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:google_mobile_ads/src/ad_instance_manager.dart';
import 'package:google_mobile_ads/src/ump/user_messaging_codec.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));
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

  testWidgets('granting entitlement collapses and disposes an active banner',
      (tester) async {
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
    final disposedIds = <int>[];
    addTearDown(() {
      messenger.setMockMethodCallHandler(consentChannel, null);
      messenger.setMockMethodCallHandler(adChannel, null);
    });
    messenger.setMockMethodCallHandler(consentChannel, (call) async {
      switch (call.method) {
        case 'ConsentInformation#requestConsentInfoUpdate':
        case 'UserMessagingPlatform#loadAndShowConsentFormIfRequired':
          return null;
        case 'ConsentInformation#canRequestAds':
          return true;
        default:
          throw MissingPluginException(call.method);
      }
    });
    messenger.setMockMethodCallHandler(adChannel, (call) async {
      switch (call.method) {
        case '_init':
          return null;
        case 'MobileAds#initialize':
          return InitializationStatus({});
        // What a phone reports: the large slot is about twice the height of the
        // creative AdMob serves into it, a dead band around the ad.
        case 'AdSize#getLargeAnchoredAdaptiveBannerAdSize':
          return 200;
        case 'AdSize#getAnchoredAdaptiveBannerAdSize':
          return 100;
        case 'loadBannerAd':
          requestedIds.add(call.arguments['adId'] as int);
          return null;
        case 'disposeAd':
          disposedIds.add(call.arguments['adId'] as int);
          return null;
        default:
          throw MissingPluginException(call.method);
      }
    });

    expect(Ads.removed.value, isFalse);
    await tester.pumpWidget(const MaterialApp(home: Center(child: AdBanner())));
    await tester.pumpAndSettle();
    final banner = find.byType(AdBanner);
    expect(tester.getSize(banner).height, 100);
    expect(requestedIds, hasLength(1));
    expect(disposedIds, isEmpty);

    Ads.removed.value = true;
    await tester.pump();
    expect(tester.getSize(banner), Size.zero);
    expect(disposedIds, requestedIds);
  });
}
