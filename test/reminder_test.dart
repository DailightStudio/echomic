import 'package:echomic/reminder.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dexterous.com/flutter/local_notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final now = DateTime.now();
  final earlyStop = DateTime(now.year, now.month, now.day + 1, 0, 30);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    IOSFlutterLocalNotificationsPlugin.registerWith();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'initialize' || call.method == 'requestPermissions') {
        return true;
      }
      return null;
    });
    await Reminder.init();
    calls.clear();
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('00:30 stop schedules for 10:00 on the next local date', () async {
    await Reminder.maybeScheduleAfterSession(
        endedAt: earlyStop, adShown: false);

    final prefs = await SharedPreferences.getInstance();
    final expected =
        DateTime(earlyStop.year, earlyStop.month, earlyStop.day + 1, 10);
    expect(prefs.getInt('reminderAt'), expected.millisecondsSinceEpoch);
    expect(prefs.getInt('reminderSetOn'), earlyStop.millisecondsSinceEpoch);
    expect(calls.where((call) => call.method == 'zonedSchedule'), hasLength(1));
  });

  test('ad defers iOS permission until a later ad-free stop', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('engRealSessions', 1);
    await Reminder.maybeScheduleAfterSession(endedAt: earlyStop, adShown: true);

    expect(calls, isEmpty);
    expect(prefs.getBool('reminderScheduled'), isNull);

    await prefs.setInt('engRealSessions', 2);
    await Reminder.maybeScheduleAfterSession(
      endedAt: earlyStop.add(const Duration(hours: 1)),
      adShown: false,
    );
    await Reminder.maybeScheduleAfterSession(
      endedAt: earlyStop.add(const Duration(hours: 2)),
      adShown: false,
    );

    expect(calls.map((call) => call.method), [
      'requestPermissions',
      'zonedSchedule',
    ]);
    expect(prefs.getBool('reminderScheduled'), isTrue);
  });
}
