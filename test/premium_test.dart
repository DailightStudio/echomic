import 'package:echomic/ads.dart';
import 'package:echomic/premium.dart';
import 'package:flutter/widgets.dart';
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
    SharedPreferences.setMockInitialValues({
      'premiumTrialUntil': ahead,
      'premiumTrialStart': t0.millisecondsSinceEpoch,
      'premiumTrialUsedMs': 0,
    });
    await Premium.load();
    expect(Premium.active.value, isTrue);
    // Within the slack, but one trial never offers more than 15 minutes.
    expect(Premium.trialLeft, const Duration(minutes: 15));
    Premium.reset();
    installClocks();
    final beyond = t0.add(const Duration(minutes: 21)).millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({
      'premiumTrialUntil': beyond,
      'premiumTrialStart': t0.millisecondsSinceEpoch,
      'premiumTrialUsedMs': 0,
    });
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

  test('a clock step back of seconds keeps the trial, minutes end it',
      () async {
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
    Premium.refresh(); // saves the used budget, one tick ahead
    clock = t0; // wound back 10 min: wall clock alone would say 15 left
    await Future<void>.delayed(Duration.zero); // let the save finish
    Premium.reset();
    installClocks();
    mono = Duration.zero; // new process
    await Premium.load();
    expect(Premium.active.value, isTrue);
    // The save was not a clean flush, so the running 30 s segment is paid.
    expect(Premium.trialLeft, const Duration(minutes: 4, seconds: 30));
    mono = const Duration(minutes: 4, seconds: 30);
    Premium.refresh();
    expect(Premium.active.value, isFalse);
  });

  test('a clean flush on pause saves the exact used time', () async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    mono = const Duration(minutes: 10);
    clock = t0.add(const Duration(minutes: 10));
    TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(AppLifecycleState.paused);
    clock = t0;
    await Future<void>.delayed(Duration.zero);
    Premium.reset();
    installClocks();
    mono = Duration.zero;
    await Premium.load();
    expect(Premium.trialLeft, const Duration(minutes: 5));
    Premium.reset();
  });

  test('200 kill + wind-back + cold-start cycles of 29 s stay within 15:30',
      () async {
    await Premium.load();
    await Premium.grantTrial(const Duration(minutes: 15));
    var used = Duration.zero; // real app-open time the user got
    var cycles = 0;
    for (; cycles < 200; cycles++) {
      Premium.reset(); // killed: no flush
      installClocks();
      mono = Duration.zero; // new process
      clock = t0; // wall clock wound back to the grant
      await Premium.load();
      if (!Premium.entitled) break;
      mono = const Duration(seconds: 29); // used 29 s, then killed
      used += mono;
      await Future<void>.delayed(Duration.zero);
    }
    expect(Premium.entitled, isFalse, reason: 'ended after $cycles cycles');
    expect(used <= const Duration(minutes: 15, seconds: 30), isTrue,
        reason: '$used');
    expect((await SharedPreferences.getInstance()).getInt('premiumTrialUntil'),
        isNull);
  });

  group('stored state is validated as a whole', () {
    Map<String, Object> good() => {
          'premiumTrialUntil':
              t0.add(const Duration(minutes: 10)).millisecondsSinceEpoch,
          'premiumTrialStart': t0.millisecondsSinceEpoch,
          'premiumTrialUsedMs': const Duration(minutes: 5).inMilliseconds,
        };

    Future<void> expectCleared() async {
      final p = await SharedPreferences.getInstance();
      expect(Premium.active.value, isFalse);
      expect(Premium.trialLeft, isNull);
      for (final k in [
        'premiumTrialUntil',
        'premiumTrialStart',
        'premiumTrialUsedMs'
      ]) {
        expect(p.containsKey(k), isFalse, reason: k);
      }
    }

    test('the untampered state loads', () async {
      SharedPreferences.setMockInitialValues(good());
      await Premium.load();
      expect(Premium.active.value, isTrue);
      expect(Premium.trialLeft, const Duration(minutes: 10));
      Premium.reset();
    });

    test('an expiry without a grant time is no trial', () async {
      SharedPreferences.setMockInitialValues({
        'premiumTrialUntil': good()['premiumTrialUntil']!,
      });
      await Premium.load();
      await expectCleared();
    });

    test('a missing used time is no trial', () async {
      SharedPreferences.setMockInitialValues(
          good()..remove('premiumTrialUsedMs'));
      await Premium.load();
      await expectCleared();
    });

    test('leftover keys without an expiry are removed', () async {
      SharedPreferences.setMockInitialValues(
          good()..remove('premiumTrialUntil'));
      await Premium.load();
      await expectCleared();
    });

    for (final bad in <String, Object>{
      'premiumTrialUsedMs': -1,
      'premiumTrialUsedMs ': const Duration(minutes: 16).inMilliseconds,
      'premiumTrialStart':
          t0.add(const Duration(minutes: 11)).millisecondsSinceEpoch,
    }.entries) {
      test('${bad.key.trim()} = ${bad.value} clears everything', () async {
        SharedPreferences.setMockInitialValues(
            good()..[bad.key.trim()] = bad.value);
        await Premium.load();
        await expectCleared();
      });
    }

    for (final key in [
      'premiumTrialUntil',
      'premiumTrialStart',
      'premiumTrialUsedMs'
    ]) {
      test('a wrong-typed $key clears everything, valid siblings included',
          () async {
        SharedPreferences.setMockInitialValues(good()..[key] = 'garbage');
        await Premium.load();
        await expectCleared();
      });
    }
  });

  test('cold load with the budget already used is inactive and cleared',
      () async {
    SharedPreferences.setMockInitialValues({
      'premiumTrialUntil':
          t0.add(const Duration(minutes: 15)).millisecondsSinceEpoch,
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
