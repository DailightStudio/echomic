import 'package:flutter/foundation.dart';
import 'package:in_app_review/in_app_review.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'analytics.dart';

class Engagement {
  Engagement._();

  static const _realSessionsKey = 'engRealSessions';
  static const _savedRecsKey = 'engSavedRecordings';
  static const _reviewAskedKey = 'reviewAsked';
  static bool _checkingReview = false;

  static Future<int> _increment(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final count = (prefs.getInt(key) ?? 0) + 1;
      await prefs.setInt(key, count);
      return count;
    } catch (e) {
      debugPrint('engagement counter $key failed: $e');
      return 0;
    }
  }

  static Future<void> recordingSaved() async {
    await _increment(_savedRecsKey);
  }

  static Future<int> realSessionEnded() => _increment(_realSessionsKey);

  static Future<void> maybeAskReview({
    required bool adShown,
    required bool Function() canPrompt,
  }) async {
    if (adShown || _checkingReview) return;
    _checkingReview = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_reviewAskedKey) == true || !canPrompt()) return;
      final String trigger;
      if ((prefs.getInt(_savedRecsKey) ?? 0) >= 2) {
        trigger = 'recordings';
      } else if ((prefs.getInt(_realSessionsKey) ?? 0) >= 3) {
        trigger = 'sessions';
      } else {
        return;
      }

      final review = InAppReview.instance;
      if (!await review.isAvailable() || !canPrompt()) return;
      if (!await prefs.setBool(_reviewAskedKey, true)) return;
      if (!canPrompt()) {
        await prefs.remove(_reviewAskedKey);
        return;
      }
      await review.requestReview();
      Analytics.reviewPromptShown(trigger);
    } catch (e) {
      debugPrint('review request failed: $e');
    } finally {
      _checkingReview = false;
    }
  }
}
