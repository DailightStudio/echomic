import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ads.dart';

/// Premium entitlement: owning remove_ads (lifetime) or a temporary trial
/// earned by watching a rewarded ad. Denies by default: [active] is false until
/// [load] proves otherwise. Ownership is read from [Ads.removed], never stored
/// a second time.
class Premium {
  Premium._();

  static const _trialKey = 'premiumTrialUntil';

  /// Length of one rewarded unlock. Longer requests are clamped to this.
  static const trialLength = Duration(minutes: 15);

  /// A stored expiry further out than this was not written by us (clock
  /// tampering or corruption) and is discarded.
  static const _maxStoredAhead = Duration(minutes: 16);

  /// Overridable clock for tests.
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  /// True while owned or while a trial is running.
  static final ValueNotifier<bool> active = ValueNotifier(false);

  static DateTime? _trialUntil;
  static Timer? _timer;
  static bool _listening = false;

  static bool get owned => Ads.removed.value;

  /// Time left on the trial, or null when none is running.
  static Duration? get trialLeft {
    final until = _trialUntil;
    if (until == null) return null;
    final left = until.difference(now());
    return left > Duration.zero ? left : null;
  }

  /// Call after [Ads.loadEntitlement]. Never throws.
  static Future<void> load() async {
    if (!_listening) {
      _listening = true;
      Ads.removed.addListener(_onOwnedChanged);
    }
    _trialUntil = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      final ms = prefs.getInt(_trialKey);
      if (ms != null) {
        final until = DateTime.fromMillisecondsSinceEpoch(ms);
        final t = now();
        if (until.isAfter(t) && !until.isAfter(t.add(_maxStoredAhead))) {
          _trialUntil = until;
        } else {
          await prefs.remove(_trialKey);
        }
      }
    } catch (e) {
      debugPrint('loading premium trial failed: $e');
    }
    _refresh();
  }

  /// Start a trial of [d] (at most [trialLength]). Refused when already owned
  /// or when [d] is not positive. Returns whether a trial was granted.
  static Future<bool> grantTrial(Duration d) async {
    if (owned || d <= Duration.zero) return false;
    if (d > trialLength) d = trialLength;
    _trialUntil = now().add(d);
    _refresh();
    await _persist(_trialUntil);
    return true;
  }

  static void _onOwnedChanged() {
    if (owned && _trialUntil != null) {
      _trialUntil = null;
      _persist(null);
    }
    _refresh();
  }

  /// Recompute [active] and arm a timer for the moment the trial ends.
  static void _refresh() {
    _timer?.cancel();
    _timer = null;
    final left = trialLeft;
    if (left == null && _trialUntil != null) {
      _trialUntil = null;
      _persist(null);
    }
    active.value = owned || left != null;
    if (!owned && left != null) _timer = Timer(left, _refresh);
  }

  static Future<void> _persist(DateTime? until) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (until == null) {
        await prefs.remove(_trialKey);
      } else {
        await prefs.setInt(_trialKey, until.millisecondsSinceEpoch);
      }
    } catch (e) {
      debugPrint('saving premium trial failed: $e');
    }
  }

  /// Test hook: forget all state and stop the timer.
  @visibleForTesting
  static void reset() {
    _timer?.cancel();
    _timer = null;
    _trialUntil = null;
    if (_listening) {
      Ads.removed.removeListener(_onOwnedChanged);
      _listening = false;
    }
    now = DateTime.now;
    active.value = false;
  }
}
