import 'package:echomic/ads.dart';
import 'package:echomic/premium.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final t0 = DateTime(2026, 12, 21, 12);
  var clock = t0;
  var mono = Duration.zero; // fake monotonic clock (Stopwatch hook)

  void installClocks() {
    Premium.now = () => clock;
    Premium.uptime = () => mono;
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    Ads.removed.value = false;
    Premium.reset();
    clock = t0;
    mono = Duration.zero;
    installClocks();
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
    installClocks();
    mono = Duration.zero; // new process, new stopwatch
    clock = t0.add(const Duration(minutes: 5));
    Premium.uptime = () => mono + const Duration(minutes: 5);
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
    // Within the slack, but one trial never offers more than 15 minutes.
    expect(Premium.trialLeft, const Duration(minutes: 15));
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

  test('a clock step back of seconds keeps the trial, minutes end it', () async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    clock = t0.subtract(const Duration(seconds: 30)); // NTP correction
    Premium.refresh();
    expect(Premium.active.value, isTrue);
    clock = t0.subtract(const Duration(minutes: 3)); // before the grant
    expect(Premium.trialLeft, isNull);
    Premium.refresh();
    expect(Premium.active.value, isFalse);
    expect(await storedTrial(), isNull);
  });

  test('repeated small wind-backs cannot extend the trial past 15 min of use',
      () async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    Duration? endedAt;
    // 40 x: 14 minutes of real use (1 min steps), then wind the clock back 14.
    for (var round = 0; round < 40 && endedAt == null; round++) {
      for (var m = 0; m < 14 && endedAt == null; m++) {
        mono += const Duration(minutes: 1);
        clock = clock.add(const Duration(minutes: 1));
        Premium.refresh();
        if (!Premium.active.value) endedAt = mono;
      }
      clock = clock.subtract(const Duration(minutes: 14));
      Premium.refresh();
    }
    expect(endedAt, isNotNull, reason: 'trial must end');
    expect(endedAt! <= const Duration(minutes: 15), isTrue, reason: '$endedAt');
    expect(Premium.entitled, isFalse);
    expect(await storedTrial(), isNull);

    // Cold load afterwards (new process, clock still wound back) stays off.
    Premium.reset();
    installClocks();
    mono = Duration.zero;
    await Premium.load();
    expect(Premium.active.value, isFalse);
    expect(Premium.entitled, isFalse);
  });

  test('used budget survives a cold load; the rest is all that is left',
      () async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    mono = const Duration(minutes: 10);
    clock = t0.add(const Duration(minutes: 10));
    Premium.refresh(); // flushes the used budget
    clock = t0; // wound back 10 min: wall clock alone would say 15 left
    await Future<void>.delayed(Duration.zero); // let the save finish
    Premium.reset();
    installClocks();
    mono = Duration.zero; // new process
    await Premium.load();
    expect(Premium.active.value, isTrue);
    expect(Premium.trialLeft, const Duration(minutes: 5));
    mono = const Duration(minutes: 5);
    Premium.refresh();
    expect(Premium.active.value, isFalse);
  });

  test('cold load with the budget already used is inactive and cleared',
      () async {
    SharedPreferences.setMockInitialValues({
      'premiumTrialUntil': t0.add(const Duration(minutes: 15)).millisecondsSinceEpoch,
      'premiumTrialStart': t0.millisecondsSinceEpoch,
      'premiumTrialUsedMs': const Duration(minutes: 15).inMilliseconds,
    });
    await Premium.load();
    expect(Premium.active.value, isFalse);
    expect(Premium.entitled, isFalse);
    expect(await storedTrial(), isNull);
  });

  test('owned wins over a used-up budget', () async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    mono = const Duration(minutes: 16);
    Ads.removed.value = true;
    Premium.refresh();
    expect(Premium.entitled, isTrue);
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
