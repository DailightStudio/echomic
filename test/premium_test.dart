import 'package:echomic/ads.dart';
import 'package:echomic/premium.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final t0 = DateTime(2026, 12, 21, 12);
  var clock = t0;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    Ads.removed.value = false;
    Premium.reset();
    clock = t0;
    Premium.now = () => clock;
  });
  tearDown(() {
    Premium.reset();
    Ads.removed.value = false;
  });

  Future<int?> storedTrial() async =>
      (await SharedPreferences.getInstance()).getInt('premiumTrialUntil');

  test('inactive by default, before and after load', () async {
    expect(Premium.active.value, isFalse);
    await Premium.load();
    expect(Premium.active.value, isFalse);
    expect(Premium.trialLeft, isNull);
  });

  test('owned is active', () async {
    Ads.removed.value = true;
    await Premium.load();
    expect(Premium.owned, isTrue);
    expect(Premium.active.value, isTrue);
  });

  test('grantTrial while owned is a no-op', () async {
    Ads.removed.value = true;
    await Premium.load();
    expect(await Premium.grantTrial(const Duration(minutes: 15)), isFalse);
    expect(Premium.trialLeft, isNull);
    expect(await storedTrial(), isNull);
  });

  testWidgets('trial expires exactly at 15 minutes', (tester) async {
    await Premium.load();
    expect(await Premium.grantTrial(const Duration(minutes: 15)), isTrue);
    expect(Premium.active.value, isTrue);
    expect(Premium.trialLeft, const Duration(minutes: 15));

    clock = t0.add(const Duration(minutes: 14, seconds: 59));
    await tester.pump(const Duration(minutes: 14, seconds: 59));
    expect(Premium.active.value, isTrue);
    expect(Premium.trialLeft, const Duration(seconds: 1));

    clock = t0.add(const Duration(minutes: 15));
    await tester.pump(const Duration(seconds: 1));
    expect(Premium.active.value, isFalse);
    expect(Premium.trialLeft, isNull);
    expect(await storedTrial(), isNull);
  });

  testWidgets('purchase during a trial stays active and clears the trial',
      (tester) async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    expect(await storedTrial(), isNotNull);

    Ads.removed.value = true;
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    expect(Premium.active.value, isTrue);
    expect(Premium.trialLeft, isNull);
    expect(await storedTrial(), isNull);

    // The cancelled timer must not flip it off later.
    clock = t0.add(const Duration(minutes: 20));
    await tester.pump(const Duration(minutes: 20));
    expect(Premium.active.value, isTrue);
  });

  test('a running trial survives a restart', () async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    Premium.reset();
    Premium.now = () => clock = t0.add(const Duration(minutes: 5));
    await Premium.load();
    expect(Premium.active.value, isTrue);
    expect(Premium.trialLeft, const Duration(minutes: 10));
    Premium.reset();
  });

  test('corrupt or far-future stored value is cleared', () async {
    final far = t0.add(const Duration(hours: 5)).millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({'premiumTrialUntil': far});
    await Premium.load();
    expect(Premium.active.value, isFalse);
    expect(await storedTrial(), isNull);
  });

  test('stored expiry within the slack survives a small clock correction',
      () async {
    final ahead = t0.add(const Duration(minutes: 19)).millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({'premiumTrialUntil': ahead});
    await Premium.load();
    expect(Premium.active.value, isTrue);
    expect(Premium.trialLeft, const Duration(minutes: 19));
    Premium.reset();
    final beyond = t0.add(const Duration(minutes: 21)).millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({'premiumTrialUntil': beyond});
    await Premium.load();
    expect(Premium.active.value, isFalse);
    expect(await storedTrial(), isNull);
  });

  test('setting the clock back a day mid-trial ends it', () async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    expect(Premium.active.value, isTrue);
    clock = t0.subtract(const Duration(days: 1));
    expect(Premium.trialLeft, isNull);
    expect(Premium.entitled, isFalse);
    Premium.refresh();
    expect(Premium.active.value, isFalse);
    expect(await storedTrial(), isNull);
  });

  test('a small clock step back keeps the trial', () async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    clock = t0.subtract(const Duration(minutes: 3));
    Premium.refresh();
    expect(Premium.active.value, isTrue);
  });

  testWidgets('entitled follows the clock when the expiry timer never fires',
      (tester) async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    // Deep sleep: the clock moved on, the Timer did not run.
    clock = t0.add(const Duration(minutes: 40));
    expect(Premium.active.value, isTrue);
    expect(Premium.entitled, isFalse);
    Premium.refresh();
    expect(Premium.active.value, isFalse);
  });

  test('expired stored value is cleared', () async {
    final past = t0.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({'premiumTrialUntil': past});
    await Premium.load();
    expect(Premium.active.value, isFalse);
    expect(await storedTrial(), isNull);
  });

  test('wrong-typed stored value does not crash or grant', () async {
    SharedPreferences.setMockInitialValues({'premiumTrialUntil': 'garbage'});
    await Premium.load();
    expect(Premium.active.value, isFalse);
  });

  test('grantTrial clamps to 15 minutes and rejects non-positive', () async {
    await Premium.load();
    expect(await Premium.grantTrial(Duration.zero), isFalse);
    expect(await Premium.grantTrial(const Duration(hours: 3)), isTrue);
    expect(Premium.trialLeft, const Duration(minutes: 15));
  });
}
