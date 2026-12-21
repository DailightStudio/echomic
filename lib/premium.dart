import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ads.dart';

/// Premium entitlement: owning remove_ads (lifetime) or a temporary trial
/// earned by watching a rewarded ad. Denies by default: [active] is false until
/// [load] proves otherwise. Ownership is read from [Ads.removed], never stored
/// a second time.
class Premium {
  Premium._();

  static const _trialKey = 'premiumTrialUntil';
  static const _startKey = 'premiumTrialStart';
  static const _usedKey = 'premiumTrialUsedMs';

  /// Length of one rewarded unlock. Longer requests are clamped to this.
  static const trialLength = Duration(minutes: 15);

  /// An expiry further out than this was not written by us (clock set far
  /// back, tampering or corruption): [trialLength] plus 5 minutes of slack so
  /// a small clock correction (NTP) does not wipe an earned trial.
  ///
  /// This alone does NOT stop repeated small wind-backs (run 14 minutes, set
  /// the clock back 14 minutes, repeat). That is what the monotonic budget is
  /// for: a grant allows at most [trialLength] of app-open time ([_used]),
  /// measured with a [Stopwatch], whatever the wall clock says.
  static const _maxAhead = Duration(minutes: 20);

  /// A clock this far before the grant time (or less) is still treated as
  /// "not before the grant", so an NTP correction of a few seconds does not
  /// end a trial. Larger wind-backs end it; smaller ones are capped by the
  /// monotonic budget anyway.
  static const _skew = Duration(minutes: 1);

  /// How often a running trial is re-checked and its used time saved. A save
  /// charges this much ahead (see [_persist]), so a killed process cannot get
  /// more than this much unpaid use out of the budget.
  static const _tick = Duration(seconds: 30);

  /// Overridable clock for tests.
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  static final Stopwatch _stopwatch = Stopwatch()..start();

  /// Overridable monotonic clock for tests: time since this process started,
  /// unaffected by changes to the wall clock.
  @visibleForTesting
  static Duration Function() uptime = _defaultUptime;
  static Duration _defaultUptime() => _stopwatch.elapsed;

  /// True while owned or while a trial is running.
  static final ValueNotifier<bool> active = ValueNotifier(false);

  static DateTime? _trialUntil;
  static DateTime? _trialStart; // wall time of the grant
  static Duration _usedBase = Duration.zero; // saved budget used by this grant
  static Duration _segStart = Duration.zero; // uptime when _usedBase was read
  static final _Lifecycle _lifecycle = _Lifecycle();
  static bool _observing = false;
  static Timer? _timer;
  static bool _listening = false;

  static bool get owned => Ads.removed.value;

  /// App-open time consumed by the current grant (saved part plus what the
  /// [Stopwatch] has counted since). Never a wall-clock difference.
  static Duration get _used {
    final d = _usedBase + (uptime() - _segStart);
    return d < Duration.zero ? Duration.zero : d;
  }

  /// Time left on the trial, or null when none is running. The smaller of the
  /// wall-clock time to the expiry and what remains of the monotonic budget.
  /// Null too when the clock reads earlier than the grant (set back) or the
  /// expiry is further ahead than we could have written.
  static Duration? get trialLeft {
    final until = _trialUntil, start = _trialStart;
    if (until == null || start == null) return null;
    final t = now();
    if (t.isBefore(start.subtract(_skew))) return null;
    final wall = until.difference(t);
    if (wall > _maxAhead) return null;
    final budget = trialLength - _used;
    final left = wall < budget ? wall : budget;
    return left > Duration.zero ? left : null;
  }

  /// Authoritative entitlement check: owned, or a trial that is still running
  /// by the clock right now. Unlike [active] it does not depend on the expiry
  /// [Timer] having fired, which does not run while the device sleeps.
  static bool get entitled => owned || trialLeft != null;

  /// Re-evaluate against the clock. Call on app resume.
  static void refresh() => _refresh();

  /// Call after [Ads.loadEntitlement]. Never throws.
  static Future<void> load() async {
    if (!_listening) {
      _listening = true;
      Ads.removed.addListener(_onOwnedChanged);
    }
    if (!_observing) {
      try {
        WidgetsBinding.instance.addObserver(_lifecycle);
        _observing = true;
      } catch (e) {
        debugPrint('premium lifecycle observer unavailable: $e');
      }
    }
    _clearState();
    try {
      final prefs = await SharedPreferences.getInstance();
      final untilMs = prefs.get(_trialKey);
      final startMs = prefs.get(_startKey);
      final usedMs = prefs.get(_usedKey);
      if (untilMs != null || startMs != null || usedMs != null) {
        // All three or nothing: a missing or odd key means the pair was not
        // written by us (or half-written), so no trial is better than a guess.
        if (untilMs is int &&
            startMs is int &&
            usedMs is int &&
            usedMs >= 0 &&
            usedMs <= trialLength.inMilliseconds &&
            startMs <= untilMs) {
          _trialUntil = DateTime.fromMillisecondsSinceEpoch(untilMs);
          _trialStart = DateTime.fromMillisecondsSinceEpoch(startMs);
          _usedBase = Duration(milliseconds: usedMs);
          _segStart = uptime();
        }
        if (trialLeft == null) {
          _clearState();
          await _persist();
        }
      }
    } catch (e) {
      _clearState();
      debugPrint('loading premium trial failed: $e');
    }
    _refresh();
  }

  /// Start a trial of [d] (at most [trialLength]). Refused when already owned
  /// or when [d] is not positive. Returns whether a trial was granted.
  static Future<bool> grantTrial(Duration d) async {
    if (owned || d <= Duration.zero) return false;
    if (d > trialLength) d = trialLength;
    final t = now();
    _trialStart = t;
    _trialUntil = t.add(d);
    // A shorter grant leaves the rest of the budget unusable, so the budget
    // is trialLength minus (trialLength - d) already used.
    _usedBase = trialLength - d;
    _segStart = uptime();
    _refresh();
    await _persist();
    return true;
  }

  static void _clearState() {
    _trialUntil = null;
    _trialStart = null;
    _usedBase = Duration.zero;
    _segStart = Duration.zero;
  }

  static void _onOwnedChanged() {
    if (owned && _trialUntil != null) {
      _clearState();
      _persist();
    }
    _refresh();
  }

  /// Recompute [active], save the used budget and arm a timer for the next
  /// check or the end of the trial, whichever comes first.
  static void _refresh() {
    _timer?.cancel();
    _timer = null;
    final left = trialLeft;
    if (left == null && _trialUntil != null) {
      _clearState();
      _persist();
    }
    active.value = owned || left != null;
    if (!owned && left != null) {
      _persist(); // flush the used budget
      _timer = Timer(left < _tick ? left : _tick, _refresh);
    }
  }

  /// Save the used budget now (app going to the background).
  static void _flush() {
    if (!owned && _trialUntil != null) _persist(exact: true);
  }

  /// Writes the current trial, or removes it when there is none. Reads the
  /// state before the first await so a later change cannot be overwritten.
  ///
  /// Unless [exact], the saved used time is charged one [_tick] ahead: if the
  /// process is killed before the next save, the segment it was running is
  /// already paid for, so kill + clock wind-back cannot farm free minutes. A
  /// clean flush ([exact]) writes the true value back.
  static Future<void> _persist({bool exact = false}) async {
    final until = _trialUntil, start = _trialStart;
    var usedD = exact ? _used : _used + _tick;
    if (usedD > trialLength) usedD = trialLength;
    final used = usedD.inMilliseconds;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (until == null || start == null) {
        await prefs.remove(_trialKey);
        await prefs.remove(_startKey);
        await prefs.remove(_usedKey);
      } else {
        await prefs.setInt(_trialKey, until.millisecondsSinceEpoch);
        await prefs.setInt(_startKey, start.millisecondsSinceEpoch);
        await prefs.setInt(_usedKey, used);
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
    _clearState();
    if (_observing) {
      WidgetsBinding.instance.removeObserver(_lifecycle);
      _observing = false;
    }
    if (_listening) {
      Ads.removed.removeListener(_onOwnedChanged);
      _listening = false;
    }
    now = DateTime.now;
    uptime = _defaultUptime;
    active.value = false;
  }
}

class _Lifecycle with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      Premium.refresh();
    } else {
      Premium._flush();
    }
  }
}
