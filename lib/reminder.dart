import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import 'analytics.dart';

class Reminder {
  Reminder._();

  static const _id = 1001;
  static const _payload = 'd1';
  static const _enabledKey = 'reminderEnabled';
  static const _scheduledKey = 'reminderScheduled';
  static const _atKey = 'reminderAt';
  static const _setOnKey = 'reminderSetOn';
  static final _notifications = FlutterLocalNotificationsPlugin();
  static bool _scheduling = false;

  static Future<void> init() async {
    try {
      tzdata.initializeTimeZones();
      await _notifications.initialize(
        settings: const InitializationSettings(
          android: AndroidInitializationSettings('ic_stat_mic'),
          iOS: DarwinInitializationSettings(
            requestAlertPermission: false,
            requestBadgePermission: false,
            requestSoundPermission: false,
          ),
        ),
        onDidReceiveNotificationResponse: _onOpen,
      );
      final launch = await _notifications.getNotificationAppLaunchDetails();
      if (launch?.didNotificationLaunchApp == true) {
        _onOpen(launch?.notificationResponse);
      }
    } catch (e) {
      debugPrint('reminder init failed: $e');
    }
    await cancelIfReturned();
  }

  static void _onOpen(NotificationResponse? response) {
    if (response?.payload == _payload) Analytics.reminderOpen();
  }

  static bool _enabled(SharedPreferences prefs) =>
      prefs.getBool(_enabledKey) ?? true;

  static Future<bool> isEnabled() async =>
      _enabled(await SharedPreferences.getInstance());

  static Future<void> setEnabled(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_enabledKey, enabled);
      if (!enabled) await _cancel(prefs);
    } catch (e) {
      debugPrint('reminder setting failed: $e');
    }
  }

  static Future<void> _cancel(SharedPreferences prefs) async {
    await _notifications.cancel(id: _id);
    // Keep the one-time flag even when the user returns early or opts out.
    await prefs.remove(_atKey);
    await prefs.remove(_setOnKey);
  }

  static Future<void> cancelIfReturned() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();
      final at = prefs.getInt(_atKey);
      if (at == null || at <= now.millisecondsSinceEpoch) return;
      final today = DateTime(now.year, now.month, now.day);
      final setOn = prefs.getInt(_setOnKey);
      if (!_enabled(prefs) ||
          (setOn != null && setOn < today.millisecondsSinceEpoch)) {
        await _cancel(prefs);
      }
    } catch (e) {
      debugPrint('reminder cancellation failed: $e');
    }
  }

  static Future<bool> _hasPermission() async {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return Permission.notification.isGranted;
    }
    final ios = _notifications.resolvePlatformSpecificImplementation<
        IOSFlutterLocalNotificationsPlugin>();
    return await ios?.requestPermissions(alert: true, sound: true) ?? false;
  }

  static DateTime _deliveryTime(DateTime now) {
    final when = now.add(const Duration(hours: 23));
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    if (when.isBefore(tomorrow)) {
      return DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 10);
    }
    if (when.hour < 10) return DateTime(when.year, when.month, when.day, 10);
    if (when.hour >= 22) return DateTime(when.year, when.month, when.day, 21);
    return when;
  }

  static Future<void> maybeScheduleAfterSession({
    required DateTime endedAt,
    required bool adShown,
  }) async {
    if (adShown || _scheduling) return;
    _scheduling = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!_enabled(prefs) || prefs.getBool(_scheduledKey) == true) return;
      if (!await _hasPermission() || !_enabled(prefs)) return;

      final when = _deliveryTime(endedAt);
      await _notifications.zonedSchedule(
        id: _id,
        title: '에코마이크',
        body: '오늘도 한 곡 불러볼까요? 어제 설정 그대로 준비돼 있어요.',
        scheduledDate: tz.TZDateTime.from(when.toUtc(), tz.UTC),
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails('reminder', '다시 부르기 알림'),
          iOS: DarwinNotificationDetails(),
        ),
        payload: _payload,
      );
      await prefs.setBool(_scheduledKey, true);
      await prefs.setInt(_setOnKey, endedAt.millisecondsSinceEpoch);
      await prefs.setInt(_atKey, when.millisecondsSinceEpoch);
      if (!_enabled(prefs)) {
        await _cancel(prefs);
        return;
      }
      Analytics.reminderScheduled();
    } catch (e) {
      debugPrint('reminder scheduling failed: $e');
    } finally {
      _scheduling = false;
    }
  }
}
