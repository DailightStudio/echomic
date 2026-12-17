import 'package:echomic/ads.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() => Ads.removed.value = false);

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

  testWidgets('banner has no ad or reserved space when removed',
      (tester) async {
    Ads.removed.value = true;
    await tester.pumpWidget(const MaterialApp(home: Center(child: AdBanner())));
    expect(find.byType(AdWidget), findsNothing);
    expect(tester.getSize(find.byType(AdBanner)), Size.zero);
  });
}
