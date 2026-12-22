import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'ads.dart';
import 'analytics.dart';
import 'recording_share.dart';
import 'audio_engine.dart';
import 'echo_session.dart';
import 'engagement.dart';
import 'mr.dart';
import 'mr_import.dart';
import 'mr_player.dart';
import 'pitch.dart';
import 'pitch_panel.dart';
import 'pitch_score.dart';
import 'file_echo.dart';
import 'latency.dart';
import 'premium.dart';
import 'premium_sheet.dart';
import 'premium_widgets.dart';
import 'purchases.dart';
import 'recordings_screen.dart';
import 'reminder.dart';
import 'ui_colors.dart';
import 'ui_kit.dart';
import 'waveform.dart';

part 'mr_card.dart';

// Echo/reverb presets. The first one (karaoke) is also the fresh-install
// default, so the first Start already sounds like one.
class _Preset {
  const _Preset(this.name, this.delayMs, this.feedback, this.reverb,
      {this.tone = 0.0, this.premium = false});
  final String name;
  final double delayMs;
  final double feedback;
  final double reverb;
  final double tone; // 0 = bright repeats, 1 = dark (low-passed) repeats
  final bool premium;
}

const List<_Preset> _kPresets = [
  _Preset('노래방', 120.0, 0.35, 0.25),
  _Preset('콘서트홀', 220.0, 0.25, 0.6),
  _Preset('동굴', 380.0, 0.55, 0.45),
  _Preset('원음', 0.0, 0.0, 0.0),
  // Premium styles. On the speaker kSpeakerMaxFeedback still caps their repeats.
  _Preset('빈티지', 300.0, 0.45, 0.25, tone: 0.7, premium: true),
  _Preset('터널', 420.0, 0.5, 0.7, tone: 0.9, premium: true),
  _Preset('우주', 500.0, 0.3, 0.85, tone: 0.35, premium: true),
];
final _Preset _kDefaultPreset = _kPresets.first;

// Advanced-settings defaults, restored by the reset button.
const bool _kDefaultBoost = false;
const double _kDefaultGain = 2.0;
const double _kDefaultGateDb = -40.0;
// On by default: most phones have no headphone jack, so the first Start is
// on the speaker, and the shifter is what keeps that from howling
// (tools/dsp_sim: stable to +6 dB loop gain vs howl at 0 dB without it).
const bool _kDefaultFreqShift = true;
// 1.0.2 and earlier saved the old off default under 'freqShift' for everyone,
// so the new default needs a new key to reach existing installs.
const String _kFreqShiftKey = 'freqShift2';

// Speaker mode: platform echo cancellation while the built-in speaker plays.
const String _kSpeakerAecKey = 'speakerAec';
const bool _kDefaultSpeakerAec = true;
// Echo-feedback ceiling in speaker mode: the comb's peak gain is 1/(1-fb), so
// 0.35 (the karaoke preset) is +3.7 dB and leaves the frequency shifter's
// ~6 dB anti-howl margin intact. The stored/UI value is left alone.
const double kSpeakerMaxFeedback = 0.35;
double effectiveFeedback(double fb, bool speakerMode) =>
    speakerMode ? min(fb, kSpeakerMaxFeedback) : fb;

const String _kGuideShownKey = 'guideShown';
const String _kPitchViewKey = 'pitchView';
const String _kPitchBestKey = 'pitchBest';

// EQ bands, low to high: 100 Hz, 400 Hz, 1 kHz, 3 kHz, 8 kHz (native order).
const List<String> _kEqBands = ['저음', '중저음', '중음', '중고음', '고음'];

// Round first, then sign: 0.3 dB is '0 dB', not '+0 dB'.
String _signedDb(double db) {
  final r = db.round();
  return '${r > 0 ? '+' : ''}$r dB';
}

const String _kStartFailed = '마이크를 시작하지 못했습니다. 마이크를 쓰는 다른 앱을 닫고 다시 시작해 주세요.';
const String _kBackgroundHint = '앱 화면을 연 채로 시작을 눌러 주세요.';
const String _kRestartHint = '오디오 상태를 받지 못했습니다. 앱을 닫았다가 다시 열어 주세요.';

// Why the engine stopped on its own (native 'reason'), in the user's words.
String _stoppedMessage(String? reason) => switch (reason) {
      'unplug' => '이어폰이 빠져서 멈췄습니다. 다시 꽂고 시작해 주세요.',
      'interruption' => '전화나 다른 앱 소리 때문에 멈췄습니다. 다시 시작해 주세요.',
      _ => '마이크 연결이 끊겨 멈췄습니다. 다시 시작해 주세요.',
    };

/// Clock for session start and length; tests move it to fake a long session.
@visibleForTesting
DateTime Function() sessionClock = DateTime.now;

/// Monotonic clock for the length of a take (the free cap): unlike [sessionClock] it ignores wall clock
/// changes. The level events carry no recorded duration, so the take is timed from the record-start event.
@visibleForTesting
Duration Function() recordClock = _processUptime;
final Stopwatch _uptimeWatch = Stopwatch()..start();
Duration _processUptime() => _uptimeWatch.elapsed;

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final AudioEngine _engine = AudioEngine.instance;

  bool _running = false;
  EchoSession? _session;
  bool _busy = false;
  bool _recording = false;
  Duration? _recStart; // recordClock at the record-start event
  // A stop for the MR free cap is on its way: native reports it as a user stop, the reason is ours.
  bool _mrCapStop = false;
  // The user's own stop is on its way: it keeps its reason, the cap must not claim it.
  bool _userStopPending = false;
  // The session's Stop was tapped while a take was recording: native sends the take's end from its 50 ms
  // poll, which can come after the stop has replied (however late: a slow close takes seconds). Cleared by the
  // next 'record' event or the next session start, not by a clock.
  bool _sessionStopPending = false;
  // A Start/Stop or Record tap is settling: its snackbar hides, native's poll and the frames that follow are
  // still to come ([_kTapSettle]). [_releaseStaleHold] waits it out.
  bool _tapSettling = false;
  Timer? _tapSettleTimer;
  // A release of the captions' hold was asked for at a moment that is no tap
  // and refused ([_releaseStaleHold]): it is settled when what refused it
  // clears ([_settleOwedRelease]), not lost.
  bool _releaseOwed = false;
  // Fingers down on the deck: nothing under them moves.
  final Set<int> _deckPointers = {};
  // [_kStopEndBound] after a stop's reply: no take end is coming for it.
  Timer? _stopEndTimer;
  // The snackbar that tells a take was lost: its closing ends the hold it explained.
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _lostBar;
  // The last notice that replaced another (a lapsed trial's, a re-offer's, the
  // MR's): what a lost-take notice hidden inside a tap's window waits for.
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _notice;
  // How long [_notice] was meant to stay up ([SnackBar.duration]).
  Duration _noticeSpan = Duration.zero;
  // The notice a release waits for ([_notice] when a lost-take notice was
  // hidden inside a tap's window): until it is gone, or has been up for as long
  // as it was meant to, the release is owed. A notice with an action never
  // times out (it waits to be swiped): the user may never, so it is waited for
  // by its own span ([_noticeWaitTimer]), not until it is gone.
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _noticeWait;
  Timer? _noticeWaitTimer;
  // The take started entitled (an owner, or a trial running): it is never cut by the free cap, even if the
  // trial ends during it. A purchase during the take lifts the cap too (Premium.entitled is checked live).
  bool _takeEntitled = false;
  // Momentary auto-tune: on while the pad is pressed or the latch is set.
  bool _tunePressed = false;
  bool _tuneLatched = false;
  DateTime? _tuneStart;
  // Elapsed recording seconds; ticked from the 50 ms level event so only the
  // record button label rebuilds.
  final ValueNotifier<int> _recSeconds = ValueNotifier(0);
  // The whole page (`homePage`) scrolls with its own controller. The settings
  // (`homeScroll`) are the route's primary scroll view: the iOS status-bar tap
  // scrolls the primary one to the top, and the page is reversed (0 = bottom).
  final ScrollController _pageScroll = ScrollController();
  // The status-bar tap's scroll of the page while it runs: the top of the page
  // (max extent) it is going to, and which drive it is.
  double? _pageDriveTop;
  int _pageDrives = 0;
  // This screen's route, from [_RouteProbe]: the tap is for the screen in front.
  ModalRoute<Object?>? _route;
  // The take that was just saved, offered for sharing until dismissed.
  _SavedTake? _saved;
  // The line of the saved take's card that says why it ended: where it is on
  // screen decides whether the notice above the page says it ([_CutNoticeSlot]).
  final GlobalKey _savedReason = GlobalKey();
  // Whether that notice has its row, and what the deck gave up for it.
  final _CutRow _cutRow = _CutRow();
  // Short state for the stage header; _hint carries the sentence that says
  // what to do, below it, where it can wrap at any font size.
  String _status = '대기 중';
  String? _hint;

  bool _boostEnabled = false;
  double _gain = _kDefaultGain;
  double _echoDelayMs = _kDefaultPreset.delayMs;
  double _echoFeedback = _kDefaultPreset.feedback;
  double _reverbMix = _kDefaultPreset.reverb;
  double _echoTone = _kDefaultPreset.tone;
  double _masterVolume = 1.0;
  double _gateThresholdDb = _kDefaultGateDb;
  final List<double> _eqGains = [0.0, 0.0, 0.0, 0.0, 0.0]; // dB per band
  bool _freqShiftEnabled = _kDefaultFreqShift;
  bool _speakerAecAuto = _kDefaultSpeakerAec; // user policy
  bool _reminderEnabled = true;
  bool _speakerAec = false; // what the engine is actually running
  // Level updates arrive every 50 ms; only the meter listens so the rest of
  // the screen (header image filter, ten sliders) is not rebuilt each time.
  final ValueNotifier<double> _rmsLevel = ValueNotifier(0.0); // 0.0~1.0 선형
  // Pitch panel: the same level events carry the detected Hz while the native
  // monitor is on; only the panel listens.
  final PitchSmoother _pitchSmoother = PitchSmoother();
  final PitchHistory _pitchHistory = PitchHistory(100); // ~5 s at 50 ms
  final PitchScorer _pitchScorer = PitchScorer(); // one session, see _toggle
  final ValueNotifier<double?> _pitch = ValueNotifier(null);
  final ValueNotifier<int> _pitchTick = ValueNotifier(0);
  bool _pitchView = true;
  AudioOutput _output = AudioOutput.other;
  int _routeEvents = 0; // native route events seen, see _refreshRoute
  double? _latencyMs;
  final LatencyMemory _latency = LatencyMemory();
  Timer? _latencyTimer;
  StreamSubscription? _eventSub;
  final MrController _mr = MrController();
  Future<void> _mrInit = Future.value();
  bool _fileEchoSupported = false;

  final Map<String, DateTime> _lastParamSend = {};
  final Map<String, Timer> _pendingSend = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pageScroll.addListener(_guardPageDrive);
    StopInterstitial.preload();
    RewardedUnlock.preload();
    Premium.active.addListener(_onPremiumChanged);
    _loadPrefs();
    FileEcho.instance.supported.then((v) {
      if (mounted && v) setState(() => _fileEchoSupported = true);
    });
    _latency.load().then((_) {
      if (mounted) setState(() {});
    });
    _mr.onMessage = (m) {
      if (!mounted) return;
      _showNotice(SnackBar(content: Text(m)));
    };
    _mrInit =
        _mr.init().catchError((Object e) => debugPrint('mr init failed: $e'));
    try {
      _eventSub = _engine.audioEvents.listen(
        (event) {
          if (!mounted) return;
          final type = event['type'] as String?;
          if (type == 'level') {
            _mr.onLevel(event);
            final rms = (event['rms'] as double? ?? 0.0).clamp(0.0, 1.0);
            if ((rms - _rmsLevel.value).abs() > 0.005) _rmsLevel.value = rms;
            if (_pitchView) {
              final m =
                  _pitchSmoother.add((event['hz'] as num?)?.toDouble() ?? 0);
              // Nothing to redraw while silent: skip the 20 Hz repaint.
              final changed =
                  m != null || _pitchHistory.values.any((v) => v != null);
              _pitch.value = m;
              _pitchHistory.add(m);
              if (_running) _pitchScorer.add(m);
              if (changed) _pitchTick.value++;
            }
            final recStart = _recStart;
            if (recStart != null) {
              final elapsed = recordClock() - recStart;
              _recSeconds.value = elapsed.inSeconds;
              _checkMrFreeCap(elapsed);
            }
          } else if (type == 'record') {
            final rec = event['recording'] as bool? ?? false;
            _SavedTake? saved;
            // A take that ends under a finger on the take buttons (Record,
            // or Stop of the session) does not give the captions back.
            final byTap = _userStopPending || _sessionStopPending;
            final ended = !rec && _recording;
            if (!rec && _recording) {
              var reason = event['reason'] as String? ?? 'unknown';
              if (_mrCapStop && reason == 'user') reason = kMrFreeCapReason;
              final path = event['path'] as String?;
              final durationMs = (event['durationMs'] as num?)?.toInt() ?? 0;
              Analytics.recordStop(reason, durationMs, mr: _mr.playedInTake);
              final failed = reason == 'no_space' || reason == 'error';
              // A take cut short by a write error is not a "saved recording" for the review prompt.
              if (path != null &&
                  reason != 'engine' &&
                  !failed &&
                  durationMs >= 10000) {
                Engagement.recordingSaved();
              }
              // A take cut short by a write error keeps what was written, unless that
              // is a blip (then the file is deleted and there is nothing to share).
              // Why a take ended is said by its card ([_SavedCard]), aloud too,
              // and by the notice above the page while that line of the card
              // is not whole on screen ([_CutNoticeSlot]).
              if (!failed || (path != null && durationMs >= _kMinKeptTakeMs)) {
                saved = _SavedTake(path, durationMs,
                    reason: reason, failure: failed ? reason : null);
              }
              if (failed) {
                Analytics.saveFail('record', Analytics.saveFailReason(reason));
                if (saved == null) _recordingLost(reason, path);
              }
            }
            _mrCapStop = false;
            _userStopPending = false;
            _sessionStopPending = false;
            _stopEndTimer?.cancel();
            if (rec && !_recording) {
              _recStart = recordClock();
              _takeEntitled = Premium.entitled;
            }
            _mr.setRecording(rec);
            if (!rec) _recStart = null;
            _recSeconds.value = 0;
            setState(() {
              _recording = rec;
              if (rec) _saved = null; // a new take replaces the old card
              if (saved != null) {
                _saved = saved;
                _releaseOwed = false; // the card keeps the hold now
                _noticeWait = null;
              }
              // No card to explain the hold, and no tap to move under:
              // a take lost on its own (a write error) gives them back.
              if (ended && !byTap) _releaseStaleHold();
            });
            // What waited for a moment that is no tap: not the tap's own take
            // end (a tap's moment too); a debt left then is settled by the
            // next moment that is none ([_settleOwedRelease] callers).
            if (!byTap) _settleOwedRelease();
            _announceCut(saved);
          } else if (type == 'route') {
            _routeEvents++;
            _applyRoute(RouteInfo.fromMap(event));
            _refreshRouteAfterSwitch();
            // The streams reopen after the event: only a read taken once they
            // have settled is worth remembering (see _refreshRoute).
            if (_running) _scheduleLatencySample();
          } else if (type == 'mr') {
            _mr.onMrEvent(event);
          } else if (type == 'state') {
            final running = event['running'] as bool? ?? false;
            final reason = event['reason'] as String?;
            // 정지 in the notification. No interstitial for it: the app may
            // be in the background, and a full-screen ad there breaks policy.
            final byUser = reason == 'user';
            if (running && !_running) {
              WakelockPlus.enable();
              _session ??= EchoSession(sessionClock(), _output, _speakerAec);
              _pitchScorer.reset();
              _mr.setRunning(true);
              setState(() {
                _running = true;
                _status = _runningStatus();
                _hint = null;
              });
              _refreshRoute();
              _setPitchMonitor(_pitchView);
            } else if (!running && _running) {
              _engine.stop(); // make sure nothing is left capturing
              _cancelLatencySample();
              WakelockPlus.disable();
              _resetLiveState();
              // The route comes from the session, not _output/_speakerAec: a
              // route event can arrive before this stop event and has already
              // moved them (unplug reads as speaker).
              final session = _session;
              Analytics.echoStop(
                reason ?? 'unknown',
                session?.elapsed(sessionClock()),
                session?.output ?? _output,
                session?.speakerAec ?? _speakerAec,
                freqShift: _freqShiftEnabled,
              );
              var lapsed = false;
              _mr.setRunning(false);
              setState(() {
                _running = false;
                _speakerAec = false;
                _session = null;
                _latencyMs = null;
                _status = byUser ? '정지됨' : '멈춤';
                _hint = byUser
                    ? null
                    : reason == 'background'
                        ? _kBackgroundHint
                        : _stoppedMessage(reason);
                // Same as a stop from the button: a trial that ended while
                // singing takes its sound with it.
                lapsed = _fallBackIfLapsed();
                // The session ended and no tap of ours did it (unplug, an
                // interruption, 정지 in the notification): a hold with no card
                // has no tap to move under. Not while our own Stop is in
                // flight: that is the tap.
                if (!_busy) _releaseStaleHold();
              });
              if (lapsed) _onLapsed();
              _sessionEnded(lapsed: lapsed);
            }
          }
        },
        onError: (Object error) {
          debugPrint('audioEvents error: $error');
          if (!mounted) return;
          setState(() {
            _status = '연결 오류';
            _hint = _kRestartHint;
          });
        },
      );
    } catch (e) {
      // 네이티브 이벤트 채널이 아직 준비되지 않았더라도 UI는 계속 렌더링한다.
      debugPrint('audioEvents init failed: $e');
      _status = '연결 오류';
      _hint = _kRestartHint;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final why = _saved?.why;
      if (_cutUnsaid && why != null) _say(why);
      _cutUnsaid = false;
      // Not while a Start is in progress (the permission dialog just closed):
      // the take buttons are being tapped, the next moment that is no tap
      // gives the captions back.
      if (_cutRow.held && _saved == null) setState(_releaseStaleHold);
      Reminder.cancelIfReturned();
      Purchases.init();
      Premium.refresh(); // the trial's expiry timer does not run in deep sleep
      if (_running && _pitchView) {
        _clearPitch();
        _pitchScorer.add(null); // the pause is not part of a held note
        _setPitchMonitor(true);
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // The engine keeps running in the background; nobody sees the panel.
      _setPitchMonitor(false);
      if (state == AppLifecycleState.paused) {
        // The app may be killed from here: a deleted MR's undo window is over.
        _mr.commitDelete(notify: true);
      }
    }
  }

  // Lock icons follow the entitlement. A premium style that is already playing
  // when a trial ends keeps playing until the next preset change.
  void _onPremiumChanged() {
    if (!mounted) return;
    // Stopped: the premium sound goes with the entitlement. Running: it plays
    // on until stop. In between ([_busy]) the engine may already have been
    // given the sound the screen would drop here, so [_toggle] settles it.
    final fellBack = !_running && !_busy && _fallBackIfLapsed();
    setState(() {});
    if (fellBack) _onLapsed();
  }

  // The tone (and with it every premium style, all of which have one) does not
  // outlive the entitlement. The free sliders (length, repeat, reverb) keep what
  // the user set. Changes fields only (call inside setState or before one);
  // true when something changed and the prefs need saving.
  bool _fallBackIfLapsed() {
    if (Premium.entitled || _echoTone == 0) return false;
    _echoTone = _kDefaultPreset.tone;
    return true;
  }

  // A lapse the user can see happen (not the one found at launch): save, and say what changed.
  void _onLapsed() {
    _savePrefs();
    if (!mounted) return;
    _showNotice(SnackBar(
      content: const Text('체험이 끝나 기본 스타일로 돌아왔어요'),
      duration: const Duration(seconds: 6),
      action: SnackBarAction(
        label: '프리미엄',
        onPressed: () => showPremiumSheet(context, feature: 'trial_end'),
      ),
    ));
  }

  /// A notice that replaces the one on screen. [_notice] is it while it is up.
  void _showNotice(SnackBar bar) {
    final shown = (ScaffoldMessenger.of(context)..hideCurrentSnackBar())
        .showSnackBar(bar);
    _notice = shown;
    _noticeSpan = bar.duration;
    shown.closed.then((_) {
      if (_notice == shown) _notice = null;
    });
  }

  // The Premium sheet was closed mid-song without a trial: the session is over, offer the ad once more.
  void _sessionEnded({bool lapsed = false}) {
    if (_running)
      return; // another session started: the offer waits for its end
    final again = takeTrialReoffer();
    if (!again || lapsed || !mounted) return;
    _showNotice(SnackBar(
      content: const Text('노래가 끝났어요. 광고를 보면 15분 동안 프리미엄을 써 볼 수 있어요'),
      duration: const Duration(seconds: 8),
      action: SnackBarAction(
        label: '광고 보고 15분',
        onPressed: () => showPremiumSheet(context, feature: 'trial_reoffer'),
      ),
    ));
  }

  // iOS status-bar tap. The Scaffold sends the primary scroll view (the
  // settings) to its top. Unpinned they cannot scroll and the page does:
  // reversed, its top is its max extent. Pinned that is 0, where it is.
  // Not during a session, nor while one is starting or stopping ([_busy]):
  // the top of an unpinned page is a screen away from Stop, which has to stay
  // within reach while the mic is live.
  @override
  void handleStatusBarTap() {
    super.handleStatusBarTap();
    if (_running ||
        _busy ||
        !_pageScroll.hasClients ||
        _route?.isCurrent == false) {
      return;
    }
    _drivePageToTop();
  }

  // Scrolls the page to the top it has now.
  void _drivePageToTop() {
    final position = _pageScroll.position;
    final top = position.maxScrollExtent;
    final drive = ++_pageDrives;
    _pageDriveTop = top;
    position
        .animateTo(top,
            duration: const Duration(milliseconds: 1000),
            curve: Curves.easeOutCirc)
        .whenComplete(() {
      if (drive == _pageDrives) _pageDriveTop = null;
    });
  }

  // The drive's target is a fixed offset: the top of the page it started on.
  // When the page changes under it (the banner is sized, a card comes or goes,
  // the window is resized) it would stop short of the new top or run on past
  // it. It goes on to the top there is now. A page with no top left to reach
  // (the chrome is pinned again: its top is 0) is put inside its extent.
  void _guardPageDrive() {
    if (_pageDriveTop == null) return;
    final position = _pageScroll.position;
    final top = position.maxScrollExtent;
    if (top == _pageDriveTop) return;
    if (!_running && position.pixels < top) {
      _drivePageToTop();
    } else {
      _pageDriveTop = null;
      position
          .jumpTo(clampDouble(position.pixels, position.minScrollExtent, top));
    }
  }

  // A session has started: the page is back at the buttons (0), wherever a
  // status-bar tap's scroll, running or finished, or the user had left it.
  // Stop has to be on screen while the mic is live.
  void _pageToButtons() {
    _pageDriveTop = null;
    if (!_pageScroll.hasClients) return;
    final position = _pageScroll.position;
    if (position.hasPixels) position.jumpTo(0);
  }

  // [_running] only changes in here.
  @override
  void setState(VoidCallback fn) {
    final was = _running;
    super.setState(fn);
    if (_running && !was) _pageToButtons();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    Premium.active.removeListener(_onPremiumChanged);
    _cancelLatencySample();
    _tapSettleTimer?.cancel();
    _noticeWaitTimer?.cancel();
    _stopEndTimer?.cancel();
    _eventSub?.cancel();
    _mr.dispose();
    _rmsLevel.dispose();
    _pitch.dispose();
    _pitchTick.dispose();
    _recSeconds.dispose();
    _pageDriveTop = null;
    _pageScroll.dispose();
    _cutRow.dispose();
    for (final t in _pendingSend.values) {
      t.cancel();
    }
    super.dispose();
  }

  // What to do, and where the sound goes; the latency chip sits under it.
  String _runningStatus() => switch (_output) {
        AudioOutput.speaker => '노래하세요 · 스피커',
        AudioOutput.bluetooth => '노래하세요 · 블루투스',
        AudioOutput.wired => '노래하세요 · 이어폰',
        AudioOutput.other => '노래하세요',
      };

  void _applyRoute(RouteInfo info) {
    if (!mounted) return;
    final wasSpeakerOut = _output == AudioOutput.speaker;
    final wasSpeakerAec = _speakerAec;
    _mr.onRoute(info.output);
    setState(() {
      _output = info.output;
      _latencyMs = info.latencyMs;
      _speakerAec = info.speakerAec;
      if (_running) _status = _runningStatus();
    });
    if (info.speakerAec != wasSpeakerAec ||
        (info.output == AudioOutput.speaker) != wasSpeakerOut) {
      _sendFeedback();
    }
  }

  // The one place route advice is given while singing (no snackbars).
  String? get _routeTip => switch (_output) {
        AudioOutput.speaker => '이어폰을 연결하면 하울링 없이 더 크게 들을 수 있어요',
        AudioOutput.bluetooth => '블루투스 때문에 목소리가 늦게 들려요. 유선 이어폰은 지연이 더 짧아요',
        _ => null,
      };

  // Capped whenever the sound comes out of the phone speaker, whether or not
  // speaker mode (AEC) is on: the loop gain is what howls.
  bool get _onSpeaker => _output == AudioOutput.speaker;

  Future<void> _sendFeedback() =>
      _engine.setEchoFeedback(effectiveFeedback(_echoFeedback, _onSpeaker));

  // [since]: the _routeEvents count when this read was asked for; defaults to
  // now. Delayed reads pass the count from when they were scheduled.
  // [sample]: the settled latency read; only that one is remembered. A route
  // event carries the new output with the OLD streams' latency (they reopen
  // ~300 ms later), so neither it nor the quick re-read may be saved.
  Future<RouteInfo?> _refreshRoute({Timer? sample, int? since}) async {
    final asked = since ?? _routeEvents;
    try {
      final info = await _engine.routeInfo();
      if (sample != null && sample != _latencyTimer) return null;
      _applyRoute(info);
      if (sample != null && _routeEvents == asked) {
        unawaited(
            _latency.record(info.output, info.latencyMs, aec: info.speakerAec));
      }
      // Only a polled read settles the session's route, and only if no route
      // event came in since it was asked for: that event can be an unplug
      // whose own stop event has not arrived yet, and this read may already
      // show the phone speaker. The stop has to log the route the session ran
      // on. A route event schedules its own read, which settles it later.
      if (_routeEvents == asked) {
        final session = _session;
        if (session != null) {
          session.captureRoute(info.output, info.speakerAec);
          Analytics.routeSettled(info.output);
        }
      }
      return info;
    } catch (e) {
      debugPrint('routeInfo failed: $e');
      return null;
    }
  }

  void _cancelLatencySample() {
    _latencyTimer?.cancel();
    _latencyTimer = null;
  }

  void _scheduleLatencySample() {
    _cancelLatencySample();
    final since = _routeEvents;
    _latencyTimer = Timer(const Duration(seconds: 2), () async {
      if (!mounted || !_running) return;
      final sample = _latencyTimer;
      final info = await _refreshRoute(sample: sample, since: since);
      // Stop and restart can both happen while the native query is in flight.
      if (!mounted || !_running || sample != _latencyTimer) return;
      _latencyTimer = null;
      Analytics.echoLatency(_output, _speakerAec, info?.latencyMs,
          estimated: info?.latencyEstimated ?? false);
    });
  }

  // Native switches speaker mode 300 ms after a route/policy change and sends
  // no event when it is done, so ask again once the reopen has settled.
  void _refreshRouteAfterSwitch() {
    if (!_running) return;
    final since = _routeEvents;
    Future.delayed(const Duration(milliseconds: 700), () {
      if (mounted && _running) _refreshRoute(since: since);
    });
  }

  // Shown once, on the first launch: how to actually sing with the app.
  Future<void> _showFirstRunGuide(SharedPreferences p) async {
    if (p.getBool(_kGuideShownKey) ?? false) return;
    // Whether this phone has the MR card is known once its init is through.
    await _mrInit.timeout(const Duration(seconds: 3), onTimeout: () {});
    // Singing already: the guide would cover the session, and it is still unseen for the next launch.
    if (!mounted || _running || _busy) return;
    final shown = showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('이렇게 쓰세요'),
        content: Text(
          '1. 유선 이어폰을 꽂으세요.\n'
          '2. 시작을 누르고 마이크 권한을 허용하세요.\n'
          '3. ${MrController.available ? '아래 MR 넣기로 반주를 고르세요.' : '유튜브나 멜론으로 MR을 틀고 노래하세요.'}\n\n'
          '다른 앱으로 넘어가도 목소리는 계속 나옵니다.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('알겠어요'),
          ),
        ],
      ),
    );
    // Marked seen only once it is on screen: a skipped or failed guide comes again.
    await p.setBool(_kGuideShownKey, true);
    await shown;
  }

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    final reminderEnabled = await Reminder.isEnabled();
    if (!mounted) return;
    var fellBack = false;
    setState(() {
      _reminderEnabled = reminderEnabled;
      _boostEnabled = p.getBool('boost') ?? _kDefaultBoost;
      _gain = (p.getDouble('gain') ?? _kDefaultGain).clamp(1.0, 4.0);
      _echoDelayMs = p.getDouble('echoDelayMs') ?? _kDefaultPreset.delayMs;
      _echoFeedback = p.getDouble('echoFeedback') ?? _kDefaultPreset.feedback;
      _reverbMix = p.getDouble('reverbMix') ?? _kDefaultPreset.reverb;
      _echoTone = (p.getDouble('echoTone') ?? 0.0).clamp(0.0, 1.0);
      fellBack = _fallBackIfLapsed();
      _masterVolume = p.getDouble('masterVolume') ?? 1.0;
      _gateThresholdDb = p.getDouble('gateThresholdDb') ?? _kDefaultGateDb;
      for (int i = 0; i < 5; i++) {
        _eqGains[i] = p.getDouble('eq$i') ?? 0.0;
      }
      _freqShiftEnabled = p.getBool(_kFreqShiftKey) ?? _kDefaultFreqShift;
      _speakerAecAuto = p.getBool(_kSpeakerAecKey) ?? _kDefaultSpeakerAec;
      _pitchView = p.getBool(_kPitchViewKey) ?? true;
    });
    if (fellBack) _savePrefs();
    if (_running) _setPitchMonitor(_pitchView);
    _showFirstRunGuide(p);
  }

  Future<void> _savePrefs() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('boost', _boostEnabled);
    await p.setDouble('gain', _gain);
    await p.setDouble('echoDelayMs', _echoDelayMs);
    await p.setDouble('echoFeedback', _echoFeedback);
    await p.setDouble('reverbMix', _reverbMix);
    await p.setDouble('echoTone', _echoTone);
    await p.setDouble('masterVolume', _masterVolume);
    await p.setDouble('gateThresholdDb', _gateThresholdDb);
    for (int i = 0; i < 5; i++) {
      await p.setDouble('eq$i', _eqGains[i]);
    }
    await p.setBool(_kFreqShiftKey, _freqShiftEnabled);
    await p.setBool(_kSpeakerAecKey, _speakerAecAuto);
    await p.setBool(_kPitchViewKey, _pitchView);
  }

  // One tap sets echo length, repeats and reverb together.
  void _applyPreset(_Preset preset) {
    Analytics.presetSelect(preset.name);
    setState(() {
      _echoDelayMs = preset.delayMs;
      _echoFeedback = preset.feedback;
      _reverbMix = preset.reverb;
      _echoTone = preset.tone;
    });
    _engine.setEchoDelay(_echoDelayMs);
    _sendFeedback();
    _engine.setReverbMix(_reverbMix);
    _engine.setEchoTone(_echoTone);
    _savePrefs();
  }

  // A premium chip applies only once the gate says yes.
  Future<void> _onPresetTap(_Preset preset) async {
    if (preset.premium && !await _premiumOk('style', label: preset.name))
      return;
    if (mounted) _applyPreset(preset);
  }

  // The sheet opens during a session too (to read and to buy); only its
  // rewarded ad waits for the mic to stop.
  Future<bool> _premiumOk(String feature, {String? label}) async =>
      await requirePremium(context, feature, label: label) && mounted;

  Future<void> _onToneLockedTap() async {
    if (await _premiumOk('tone') && mounted) {
      // Entitled now: the slider is live; nothing else to change.
      setState(() {});
    }
  }

  void _onEchoFeedback(double v) {
    setState(() => _echoFeedback = v);
    _sendParam('echoFeedback', _sendFeedback);
  }

  void _onVolume(double v) {
    setState(() => _masterVolume = v);
    _sendParam('master', () => _engine.setMasterVolume(v));
  }

  // Only worth saying when the slider asks for more than the speaker allows.
  bool get _capActive =>
      _onSpeaker &&
      (_echoFeedback * 100).round() > (kSpeakerMaxFeedback * 100).round();

  bool _isPresetActive(_Preset p) =>
      _echoDelayMs == p.delayMs &&
      _echoFeedback == p.feedback &&
      _reverbMix == p.reverb &&
      _echoTone == p.tone;

  // The undo bar of the last reset. Any advanced control touched after the reset makes it stale: the undo
  // would overwrite the new value with the one from before the reset.
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _resetUndoBar;

  void _dropResetUndo() {
    _resetUndoBar?.close();
    _resetUndoBar = null;
  }

  // Puts every advanced control back where a fresh install has it; the snackbar takes it back.
  void _resetAdvanced() {
    final before = (
      boost: _boostEnabled,
      gain: _gain,
      gate: _gateThresholdDb,
      eq: List<double>.of(_eqGains),
      freqShift: _freqShiftEnabled,
      speakerAec: _speakerAecAuto,
    );
    _setAdvanced(
      boost: _kDefaultBoost,
      gain: _kDefaultGain,
      gate: _kDefaultGateDb,
      eq: List<double>.filled(_eqGains.length, 0.0),
      freqShift: _kDefaultFreqShift,
      speakerAec: _kDefaultSpeakerAec,
    );
    final messenger = ScaffoldMessenger.of(context)..hideCurrentSnackBar();
    final bar = messenger.showSnackBar(SnackBar(
      content: const Text('고급 설정을 기본값으로 되돌렸어요'),
      action: SnackBarAction(
        label: '실행 취소',
        onPressed: () => _setAdvanced(
          boost: before.boost,
          gain: before.gain,
          gate: before.gate,
          eq: before.eq,
          freqShift: before.freqShift,
          speakerAec: before.speakerAec,
        ),
      ),
    ));
    _resetUndoBar = bar;
    bar.closed.whenComplete(() {
      if (_resetUndoBar == bar) _resetUndoBar = null;
    });
  }

  void _setAdvanced({
    required bool boost,
    required double gain,
    required double gate,
    required List<double> eq,
    required bool freqShift,
    required bool speakerAec,
  }) {
    if (!mounted) return;
    final aecChanged = speakerAec != _speakerAecAuto;
    setState(() {
      _boostEnabled = boost;
      _gain = gain;
      _gateThresholdDb = gate;
      for (int i = 0; i < _eqGains.length; i++) {
        _eqGains[i] = eq[i];
      }
      _freqShiftEnabled = freqShift;
      _speakerAecAuto = speakerAec;
    });
    _engine.setBoost(_boostEnabled);
    _engine.setGain(_gain);
    _engine.setGateThreshold(_gateThresholdDb);
    for (int i = 0; i < _eqGains.length; i++) {
      _engine.setEQBand(i, _eqGains[i]);
    }
    _engine.setFrequencyShift(_freqShiftEnabled);
    _engine.setSpeakerAec(_speakerAecAuto);
    _savePrefs();
    if (aecChanged) _refreshRouteAfterSwitch();
  }

  // Throttled, but the LAST value always goes out (trailing send), so the native
  // value ends equal to what the slider shows.
  void _sendParam(String key, VoidCallback send) {
    const window = Duration(milliseconds: 50);
    final now = DateTime.now();
    _pendingSend.remove(key)?.cancel();
    final last = _lastParamSend[key];
    if (last == null || now.difference(last) > window) {
      _lastParamSend[key] = now;
      send();
    } else {
      _pendingSend[key] = Timer(window, () {
        _lastParamSend[key] = DateTime.now();
        _pendingSend.remove(key);
        send();
      });
    }
  }

  Future<void> _shareRecording(String path) async {
    try {
      await shareRecording(path, 'post_record');
    } catch (e) {
      debugPrint('share failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('공유할 수 없습니다.')));
      }
    }
  }

  // Confirmation tick; a device or test host without a vibrator is not an error.
  void _haptic() => HapticFeedback.mediumImpact().catchError((Object _) {});

  // "파일에 에코 넣기" offers the same styles; when the sliders match none of
  // them the current settings come first, preselected.
  Future<void> _openRecordings({bool addEcho = false}) async {
    final presets = [
      for (final p in _kPresets)
        FileEchoPreset(p.name, p.delayMs, p.feedback, p.reverb,
            tone: p.tone, premium: p.premium),
    ];
    var selected = _kPresets.indexWhere(_isPresetActive);
    if (selected < 0) {
      presets.insert(
          0,
          FileEchoPreset('현재 설정', _echoDelayMs, _echoFeedback, _reverbMix,
              tone: _echoTone, premium: _echoTone > 0));
      selected = 0;
    }
    await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => RecordingsScreen(
              echoPresets: presets,
              echoSelected: selected,
              echoRunning: _running,
              autoAddEcho: addEcho,
            )));
    // Back from the list: a moment that is no tap. The card is where it was
    // (the list does not clear it), so its hold stays with it.
    if (mounted && _cutRow.held && _saved == null) {
      setState(_releaseStaleHold);
    }
  }

  /// How long after a Start/Stop or Record tap (and after its engine call
  /// returned) nothing gives the captions back. The longest thing a tap sets
  /// going is the hide of a snackbar (250 ms, then its `closed` fires) and
  /// native's take-end poll (50 ms, after the reply); 600 ms is twice that, for
  /// slow frames.
  static const _kTapSettle = Duration(milliseconds: 600);

  /// A take button was tapped, or its call came back: [_releaseStaleHold]
  /// waits [_kTapSettle] from now.
  void _markTap() {
    _tapSettling = true;
    _tapSettleTimer?.cancel();
    _tapSettleTimer = Timer(_kTapSettle, () {
      _tapSettling = false;
      _tapSettleTimer = null;
      _settleOwedRelease();
    });
  }

  /// How long after a stop's reply its take end can still come. Native sends
  /// it from a 50 ms poll, so it is there within a few polls; 4 s is 80 of
  /// them, for a loaded phone, and past the 3 s a late end was tested at
  /// (round 17). Then the stop is done with: its flag no longer decides whose
  /// a take end is, or a take end that never came would refuse every release
  /// for good.
  static const _kStopEndBound = Duration(seconds: 4);

  void _boundStopEnd() {
    _stopEndTimer?.cancel();
    _stopEndTimer = Timer(_kStopEndBound, () {
      _stopEndTimer = null;
      _userStopPending = false;
      _sessionStopPending = false;
      _settleOwedRelease();
    });
  }

  /// A release that was refused is asked again where what refused it has
  /// cleared: the settle window ended, a stop's take end came or was given up
  /// on, a finger left the deck. Still refused, it stays owed.
  void _settleOwedRelease() {
    if (!_releaseOwed || !mounted) return;
    setState(_releaseStaleHold);
  }

  void _deckPointer(int pointer, {required bool down}) {
    if (down) {
      _deckPointers.add(pointer);
      return;
    }
    if (!_deckPointers.remove(pointer) || _deckPointers.isNotEmpty) return;
    // After the tap's own handler ([_markTap]) has run: it comes later in the
    // same event.
    scheduleMicrotask(_settleOwedRelease);
  }

  /// The captions' hold ([_CutRow.held]) goes at a moment that is not a tap on
  /// the take buttons (a take lost on its own, a session that ended on its own,
  /// the notice of a lost take gone, back from the list, the app resumed) when
  /// no card is there to explain it. A card that is there keeps it until it is
  /// closed. Every caller is a moment that can fall just after a tap, so the
  /// guard is here: while a session starts or stops ([_busy]), a take's end
  /// is the tap's ([_userStopPending], [_sessionStopPending]), or a tap is
  /// settling, the hold stays for the next moment that is none of those.
  void _releaseStaleHold() {
    if (_saved != null) {
      _releaseOwed = false;
      _noticeWait = null;
      return;
    }
    if (_noticeWait != null ||
        _busy ||
        _userStopPending ||
        _sessionStopPending ||
        _tapSettling ||
        _deckPointers.isNotEmpty) {
      _releaseOwed = true;
      return;
    }
    _releaseOwed = false;
    _cutRow.release();
  }

  /// The take has run [elapsed] and the MR played in it: without Premium it is cut here, saved as it is.
  /// The MR and the monitoring keep running; only the recording stops.
  void _checkMrFreeCap(Duration elapsed) {
    if (_mrCapStop ||
        _userStopPending ||
        !mrFreeCapReached(
            mrPlayed: _mr.playedInTake,
            elapsed: elapsed,
            entitled: _takeEntitled || Premium.entitled)) {
      return;
    }
    _mrCapStop = true;
    _engine.stopRecording().catchError((Object e) {
      debugPrint('mr free cap stop failed: $e');
      _mrCapStop = false;
    });
  }

  /// The take stopped on a write error (disk full, or another failure) with
  /// less than [_kMinKeptTakeMs] written: the file is dropped. No card comes
  /// for it, so its end is told in a snackbar. The bar lies over the bottom of
  /// the screen: its text is capped like the chrome there, or at large text
  /// sizes it covers Stop (and past 3x, the screen).
  void _recordingLost(String reason, String? path) {
    if (path != null) {
      File(path).delete().catchError((Object e) {
        debugPrint('partial take not deleted: $e');
        return File(path);
      });
    }
    // This notice replaces whatever the release was waiting for: it hides it
    // on account of this take end (a tap's own one, or none), and that hide's
    // close is not a moment to settle at. The hold is this notice's now: its
    // closing releases it, not the closing of the one it hid.
    _noticeWait = null;
    _noticeWaitTimer?.cancel();
    _noticeWaitTimer = null;
    _releaseOwed = false;
    final messenger = ScaffoldMessenger.of(context)..hideCurrentSnackBar();
    final bar = messenger.showSnackBar(SnackBar(
      content: MediaQuery.withClampedTextScaling(
        maxScaleFactor: kPinnedTextScaleMax,
        child: Text(recordingLostMessage(reason)),
      ),
      duration: const Duration(seconds: 5),
    ));
    _lostBar = bar;
    // A take dropped with no card leaves a hold that only this notice
    // explains: when it is gone (and no later one has taken its place), so is
    // the reason to keep it.
    // However it went (ran out, dismissed, replaced by a lapsed trial's or a
    // re-offer's notice), it releases, and a release a tap's window refuses is
    // owed ([_releaseStaleHold]). A notice hidden or replaced inside a tap's
    // window is the tap's own snackbar, not a moment of its own: nothing moves
    // under the tap on account of it. The release is never dropped: it is owed,
    // and asked again when the notice that took its place is gone, or has been
    // up as long as it was meant to (one with an action stays until swiped, the
    // user may never). Not at the window's end: the buttons do not move a
    // moment after the tap for it.
    bar.closed.then((reason) {
      if (_lostBar != bar) return;
      _lostBar = null;
      if (!mounted) return;
      if (_tapSettling &&
          (reason == SnackBarClosedReason.hide ||
              reason == SnackBarClosedReason.remove)) {
        _releaseOwed = true;
        final next = _notice;
        if (next != null) {
          _noticeWait = next;
          // Not if a lost-take notice took it over meanwhile
          // ([_recordingLost] clears the wait): that hide is no moment.
          void settled() {
            if (_noticeWait != next) return;
            _noticeWait = null;
            _noticeWaitTimer?.cancel();
            _noticeWaitTimer = null;
            _settleOwedRelease();
          }

          next.closed.then((_) => settled());
          _noticeWaitTimer?.cancel();
          _noticeWaitTimer = Timer(_noticeSpan, settled);
        }
        return;
      }
      setState(_releaseStaleHold);
    });
  }

  /// Why a take was cut, read out once as its card comes, wherever the line
  /// is on screen (no live region on the card or the notice: a region is read
  /// again when it scrolls in or out, or a route is popped). A take cut while
  /// the app is not in front is read when it is ([_cutUnsaid]).
  ///
  /// [SemanticsService.sendAnnouncement] stays although Android has
  /// deprecated announcements (View.announceForAccessibility, and the note on
  /// [SemanticsService.sendAnnouncement]): deprecated is not removed, and on
  /// API 36 the engine only logs a warning and makes the same call
  /// (AccessibilityBridge.announce, https://github.com/flutter/flutter/issues/165510).
  /// The replacement the platform asks for is a live region, which is read
  /// again by every scroll (see above). Revisit when the engine drops the
  /// event.
  void _announceCut(_SavedTake? take) {
    final why = take?.why;
    _cutUnsaid = why != null &&
        WidgetsBinding.instance.lifecycleState != null &&
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed;
    if (why == null || _cutUnsaid) return;
    _say(why);
  }

  /// A take was cut while the app was not in front: nothing is read into the
  /// background, and it is read once the app is back, if its card still is.
  bool _cutUnsaid = false;

  void _say(String why) {
    final view = View.maybeOf(context);
    if (view == null) return;
    SemanticsService.sendAnnouncement(view, why, Directionality.of(context));
  }

  /// The notice that says why the saved take was cut was tapped
  /// ([_CutNotice]): to Premium where the free limit cut it, like the line of
  /// the card it stands for, else to the card. The page moves no further than
  /// brings the card in, and shows the top of a card taller than itself.
  void _onCutNotice() {
    final take = _saved;
    if (take == null) return;
    if (take.premiumLink) {
      requirePremium(context, 'mr_rec');
      return;
    }
    BuildContext? within;
    _savedReason.currentContext?.visitAncestorElements((element) {
      within = element;
      return element.widget is! _SavedCard;
    });
    final card = within?.findRenderObject();
    if (card == null || !_pageScroll.hasClients) return;
    final position = _pageScroll.position;
    final page = RenderAbstractViewport.of(card);
    // The page is reversed: the top of the card is its trailing edge.
    final top = page.getOffsetToReveal(card, 1).offset;
    final bottom = page.getOffsetToReveal(card, 0).offset;
    final to = clampDouble(clampDouble(position.pixels, top, max(top, bottom)),
        position.minScrollExtent, position.maxScrollExtent);
    _pageDriveTop = null;
    if (MediaQuery.disableAnimationsOf(context)) {
      position.jumpTo(to);
    } else {
      position.animateTo(to,
          duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
    }
  }

  Future<void> _toggleRecording() async {
    // The native side reports start/stop through the 'record' event; the
    // UI follows that event rather than these calls.
    _markTap();
    try {
      if (_recording) {
        _haptic();
        if (!_mrCapStop) {
          _userStopPending = true;
          _stopEndTimer?.cancel();
        }
        try {
          await _engine.stopRecording();
          if (_userStopPending) _boundStopEnd();
        } catch (_) {
          _userStopPending = false;
          rethrow;
        }
        return;
      }
      final result = await _engine.startRecording();
      if (!mounted) return;
      if (result == RecordStart.ok) {
        _haptic();
        Analytics.recordStart();
      } else {
        if (result == RecordStart.diskFull)
          Analytics.saveFail('record', 'no_space');
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(result == RecordStart.diskFull
              ? '저장 공간이 부족하여 녹음을 시작할 수 없습니다.'
              : '녹음을 시작하지 못했습니다. 다시 시도해 주세요.'),
          duration: const Duration(seconds: 3),
        ));
      }
    } catch (e) {
      debugPrint('recording toggle failed: $e');
    } finally {
      if (mounted) _markTap();
    }
  }

  bool get _tuneOn => _tunePressed || _tuneLatched;

  // Applies a press/latch change and tells native only on an on/off edge, so
  // pressing the pad while latched neither re-sends nor logs a second hold.
  void _setTune({bool? pressed, bool? latched}) {
    final wasOn = _tuneOn;
    setState(() {
      _tunePressed = pressed ?? _tunePressed;
      _tuneLatched = latched ?? _tuneLatched;
    });
    final on = _tuneOn;
    if (on == wasOn) return;
    _engine
        .setAutotuneHold(on)
        .catchError((Object e) => debugPrint('setAutotuneHold failed: $e'));
    if (on) {
      _tuneStart = DateTime.now();
    } else {
      final started = _tuneStart;
      _tuneStart = null;
      if (started != null) {
        Analytics.autotuneHold(
            DateTime.now().difference(started).inMilliseconds);
      }
    }
  }

  // Engine stopped (by the user or on its own): drop press/latch so the next
  // session starts dry, and zero the meter so it does not freeze on the last
  // level.
  void _resetLiveState() {
    if (_tuneOn) _setTune(pressed: false, latched: false);
    _rmsLevel.value = 0.0;
    _setPitchMonitor(false);
    _clearPitch();
  }

  void _clearPitch() {
    _pitchSmoother.reset();
    _pitchHistory.clear();
    _pitch.value = null;
    _pitchTick.value++;
  }

  // Fire-and-forget like the other engine setters; the panel just stays empty
  // if the native side is unavailable.
  void _setPitchMonitor(bool on) {
    _engine.setPitchMonitor(on).catchError((Object e) {
      debugPrint('setPitchMonitor failed: $e');
    });
  }

  Future<void> _showPitchScore(PitchScore score) async {
    final p = await SharedPreferences.getInstance();
    final previous = p.getInt(_kPitchBestKey);
    final isBest = previous == null || score.total > previous;
    if (isBest) await p.setInt(_kPitchBestKey, score.total);
    Analytics.pitchScore(score.total, best: isBest && previous != null);
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled:
          true, // the ring makes it taller than the 9/16 default
      useSafeArea: true,
      builder: (_) => PitchScoreSheet(
        score: score,
        best: isBest ? score.total : previous,
        // The very first score has nothing to beat: no "new best", no confetti.
        isNewBest: isBest && previous != null,
      ),
    );
  }

  Future<void> _afterUserStop(Duration played, PitchScore? score) async {
    final endedAt = DateTime.now();
    // The score sheet is the natural break: no interstitial on top of it.
    // The session still counts toward the interstitial grace period.
    final adShown =
        await StopInterstitial.maybeShow(played, show: score == null);
    if (score != null) await _showPitchScore(score);
    if (played < const Duration(seconds: 60)) return;
    await Engagement.realSessionEnded();
    await Reminder.maybeScheduleAfterSession(
        endedAt: endedAt, adShown: adShown);
    await Engagement.maybeAskReview(
      adShown: adShown,
      canPrompt: () => mounted && !_running && !_busy,
    );
  }

  Future<void> _toggle() async {
    if (_busy) return;
    _markTap();
    setState(() => _busy = true);
    // Start reached the engine: a later throw is not a start failure.
    bool engineStarted = false;
    try {
      if (_running) {
        // A take is recording: its end is the Stop tap's, wherever native
        // sends it (before the reply, or from its poll after it).
        if (_recording) {
          _sessionStopPending = true;
          _stopEndTimer?.cancel();
        }
        await _engine.stop();
        if (_sessionStopPending) _boundStopEnd();
        _cancelLatencySample();
        WakelockPlus.disable();
        // The MR's bleed into the mic can steer the detector: no score then.
        final pitchScore = _mr.speakerTainted ? null : _pitchScorer.result();
        _resetLiveState();
        var lapsed = false;
        _mr.setRunning(false);
        setState(() {
          _running = false;
          _speakerAec = false;
          _latencyMs = null;
          _status = '정지됨';
          _hint = null;
          // A trial that ended while singing: the premium sound ends too.
          lapsed = _fallBackIfLapsed();
        });
        if (lapsed) _onLapsed();
        final session = _session;
        _session = null;
        final played = session?.elapsed(sessionClock());
        Analytics.echoStop(
          'user',
          played,
          session?.output ?? _output,
          session?.speakerAec ?? false,
          freqShift: _freqShiftEnabled,
        );
        if (played != null) {
          _afterUserStop(played, pitchScore)
              .whenComplete(() => _sessionEnded(lapsed: lapsed));
        } else {
          _sessionEnded(lapsed: lapsed);
        }
      } else {
        // A new session: no take of the last one is left to end.
        _sessionStopPending = false;
        final PermissionStatus mic = await Permission.microphone.request();
        if (!mic.isGranted) {
          Analytics.startFailed(mic.isPermanentlyDenied
              ? 'permission_permanent'
              : 'permission_denied');
          setState(() {
            _status = '권한 필요';
            _hint = '마이크 권한을 허용해야 시작할 수 있습니다.';
          });
          if (mic.isPermanentlyDenied && mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('설정에서 마이크 권한을 허용해 주세요'),
                action:
                    SnackBarAction(label: '설정 열기', onPressed: openAppSettings),
              ),
            );
          }
          return;
        }

        // The microphone FGS notification (with its 정지 button) only shows if
        // this is granted. Asked here, at Start, so the reason is obvious.
        // Android stops showing the dialog by itself after two denials.
        if (Platform.isAndroid) await Permission.notification.request();

        // A style or tone from an earlier trial must not reach the engine.
        if (_fallBackIfLapsed()) {
          setState(() {});
          _onLapsed();
        }
        await _engine.setBoost(_boostEnabled);
        await _engine.setGain(_gain);
        await _engine.setEchoDelay(_echoDelayMs);
        await _sendFeedback();
        await _engine.setReverbMix(_reverbMix);
        await _engine.setEchoTone(_echoTone);
        await _engine.setMasterVolume(_masterVolume);
        await _engine.setGateThreshold(_gateThresholdDb);
        for (int i = 0; i < 5; i++) {
          await _engine.setEQBand(i, _eqGains[i]);
        }
        await _engine.setFrequencyShift(_freqShiftEnabled);
        await _engine.setSpeakerAec(_speakerAecAuto);

        final bool ok = await _engine.start();
        engineStarted = ok;
        if (ok) {
          WakelockPlus.enable();
          _session = EchoSession(sessionClock(), _output, _speakerAec);
          _pitchScorer.reset();
          _mr.setRunning(true);
          await _refreshRoute();
          final session = _session;
          if (!mounted || session == null) return;
          Analytics.echoStart(session.output, session.speakerAec);
          _scheduleLatencySample();
          _setPitchMonitor(_pitchView);
        } else {
          Analytics.startFailed('engine');
        }
        // The trial can end after the check above, while the engine was being
        // set up: it has the premium sound by now, so take that back.
        var lapsed = false;
        setState(() {
          _running = ok;
          _status = ok ? _runningStatus() : '시작 못 함';
          _hint = ok ? null : _kStartFailed;
          lapsed = _fallBackIfLapsed();
        });
        if (lapsed) {
          _onLapsed();
          await _engine.setEchoDelay(_echoDelayMs);
          await _sendFeedback();
          await _engine.setReverbMix(_reverbMix);
          await _engine.setEchoTone(_echoTone);
        }
      }
    } catch (e) {
      debugPrint('toggle failed: $e');
      // A stop that threw ends no session here: the sheet's re-offer must not wait for an unrelated one.
      if (_running) {
        takeTrialReoffer();
        _sessionStopPending = false; // the stop failed: the session goes on
      }
      if (!_running && !engineStarted) {
        Analytics.startFailed(e is PlatformException && e.code == 'background'
            ? 'background'
            : 'error');
      }
      if (e is PlatformException && e.code == 'background') {
        setState(() {
          _status = '시작 못 함';
          _hint = _kBackgroundHint;
        });
        return;
      }
      setState(() {
        _status = _running ? '연결 오류' : '시작 못 함';
        _hint = _running ? _kRestartHint : _kStartFailed;
      });
    } finally {
      if (mounted) {
        _markTap(); // what this tap set going (a hidden snackbar) is still to come
        // A start that did not happen: what [_onPremiumChanged] left alone
        // while busy is settled here.
        var lapsed = false;
        setState(() {
          _busy = false;
          lapsed = !_running && _fallBackIfLapsed();
        });
        if (lapsed) _onLapsed();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final TextTheme tt = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(
        title: const AppLogo(),
        centerTitle: false,
        actions: [
          // Reading and buying are fine mid-song; only the ad waits (sheet).
          const PremiumAction(enabled: true),
          const SizedBox(width: 4),
          IconButton(
            icon: const Icon(Icons.queue_music_rounded),
            tooltip: _running ? '노래를 끝낸 뒤 열 수 있어요' : '녹음 목록',
            onPressed: _running ? null : _openRecordings,
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            _RouteProbe((route) => _route = route),
            // App Review 2.5.14: a clear, always-on indicator while the mic is live.
            // A fixed row outside every scroll view: whatever the window, text size
            // or state does to the page below, it stays on screen for the whole
            // session. Its height ([_MicLivePill.rowHeight]) comes off the
            // page's viewport.
            if (_running)
              MediaQuery.withClampedTextScaling(
                maxScaleFactor: kPinnedTextScaleMax,
                child: Padding(
                  padding: _MicLivePill.rowPadding,
                  child: _MicLivePill(recording: _recording),
                ),
              ),
            // Everything above the ad slot. Laid out after the slot, so its height is
            // what is really left (AppBar, system bars and the banner already taken).
            // Whether the chrome is pinned around the settings, and at what text
            // scale, is decided in layout from the height it really takes.
            Expanded(
              child: LayoutBuilder(
                builder: (context, box) {
                  final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
                  final plans = PinnedPlan.ladder(scale);
                  final settingsScroll =
                      PrimaryScrollController.maybeOf(context);
                  // The page's height during a session, known while idle too
                  // (the mic row is the only thing a session takes from it).
                  // The deck is drawn to fit that in either state: by the
                  // height it has now, Start would move it.
                  final liveViewport = box.maxHeight -
                      (_running ? 0 : _MicLivePill.rowHeight(context));
                  // Built once: every plan the layout tries gets this same widget.
                  final settings = SingleChildScrollView(
                    key: const Key('homeScroll'),
                    primary: true,
                    padding: const EdgeInsets.only(bottom: 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (!_running)
                          _StageHeader(
                              status: _status,
                              again: _status == '정지됨' || _status == '멈춤'),
                        if (_hint != null)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                            child: Text(
                              _hint!,
                              textAlign: TextAlign.center,
                              style: tt.bodyMedium?.copyWith(color: cs.error),
                            ),
                          ),
                        if (_running && _routeTip != null)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                            child: Row(
                              key: const Key('speakerEarphoneTip'),
                              children: [
                                Icon(Icons.info_outline,
                                    size: 14, color: cs.onSurfaceVariant),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    _routeTip!,
                                    textAlign: TextAlign.start,
                                    style: tt.bodySmall
                                        ?.copyWith(color: cs.onSurfaceVariant),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        if (_running && _pitchView) ...[
                          PitchPanel(
                              current: _pitch,
                              history: _pitchHistory,
                              tick: _pitchTick),
                          const SizedBox(height: 12),
                        ],
                        _MrCard(
                            controller: _mr,
                            sideAction: _fileEchoSupported
                                ? FilledButton.tonalIcon(
                                    key: const Key('homeFileEcho'),
                                    icon: const Icon(Icons.graphic_eq_rounded),
                                    label: const Text('파일에 에코 넣기'),
                                    onPressed: _running
                                        ? null
                                        : () => _openRecordings(addEcho: true))
                                : null),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // One line, the note at the right edge; at large text
                              // sizes the note drops to its own line.
                              Wrap(
                                alignment: WrapAlignment.spaceBetween,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text('에코 스타일',
                                      style: tt.titleMedium?.copyWith(
                                          fontWeight: FontWeight.w700)),
                                  if (!_kPresets.any(_isPresetActive))
                                    Text('직접 조절',
                                        style: tt.bodySmall?.copyWith(
                                            color: cs.onSurfaceVariant)),
                                ],
                              ),
                              const SizedBox(height: 10),
                              // Presets as a single-select row; the active one stays
                              // lit until a slider below moves off it.
                              // Wrap, not a side-scroll: a chip cut at the edge
                              // read as broken on 360 dp phones.
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  for (final preset in _kPresets)
                                    PremiumChip(
                                      label: preset.name,
                                      premium: preset.premium,
                                      locked:
                                          preset.premium && !Premium.entitled,
                                      selected: _isPresetActive(preset),
                                      onSelected: () => _onPresetTap(preset),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              _SliderTile(
                                label: '에코 길이',
                                value: _echoDelayMs,
                                min: 0.0,
                                max: 500.0,
                                valueLabel: '${_echoDelayMs.round()} ms',
                                onChanged: (v) {
                                  setState(() => _echoDelayMs = v);
                                  _sendParam('echoDelay',
                                      () => _engine.setEchoDelay(v));
                                },
                                onChangeEnd: (_) => _savePrefs(),
                              ),
                              // While singing, 에코 반복 and 볼륨 live in the pinned
                              // row above the deck instead.
                              if (!_running)
                                _SliderTile(
                                  label: '에코 반복',
                                  value: _echoFeedback,
                                  min: 0.0,
                                  max: 0.8,
                                  valueLabel:
                                      '${(_echoFeedback * 100).round()}%',
                                  onChanged: _onEchoFeedback,
                                  onChangeEnd: (_) => _savePrefs(),
                                ),
                              _SliderTile(
                                label: '리버브',
                                value: _reverbMix,
                                min: 0.0,
                                max: 1.0,
                                valueLabel: '${(_reverbMix * 100).round()}%',
                                onChanged: (v) {
                                  setState(() => _reverbMix = v);
                                  _sendParam(
                                      'reverb', () => _engine.setReverbMix(v));
                                },
                                onChangeEnd: (_) => _savePrefs(),
                              ),
                              if (Premium.entitled)
                                _SliderTile(
                                  label: '에코 음색',
                                  value: _echoTone,
                                  min: 0.0,
                                  max: 1.0,
                                  valueLabel: _echoTone == 0
                                      ? '밝게'
                                      : '${(_echoTone * 100).round()}%',
                                  onChanged: (v) {
                                    // The trial can end while the thumb is down.
                                    if (!Premium.entitled) {
                                      setState(() {});
                                      return;
                                    }
                                    setState(() => _echoTone = v);
                                    _sendParam('echoTone',
                                        () => _engine.setEchoTone(v));
                                  },
                                  onChangeEnd: (_) => _savePrefs(),
                                )
                              else
                                LockedSlider(
                                  label: '에코 음색',
                                  value: _echoTone,
                                  min: 0.0,
                                  max: 1.0,
                                  onTap: _onToneLockedTap,
                                ),
                              if (!_running)
                                _SliderTile(
                                  label: '볼륨',
                                  value: _masterVolume,
                                  min: 0.0,
                                  max: 1.0,
                                  valueLabel:
                                      '${(_masterVolume * 100).round()}%',
                                  onChanged: _onVolume,
                                  onChangeEnd: (_) => _savePrefs(),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                        // Fine-tuning most singers never need; kept out of the first screen.
                        // 4 + the tile's 16 = the 20 dp inset of the effect rows above.
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Column(
                            children: [
                              const Divider(indent: 16, endIndent: 16),
                              ExpansionTile(
                                leading: const Icon(Icons.tune),
                                title: const Text('고급 설정'),
                                shape: const Border(),
                                collapsedShape: const Border(),
                                tilePadding:
                                    const EdgeInsets.symmetric(horizontal: 16),
                                childrenPadding:
                                    const EdgeInsets.fromLTRB(16, 0, 16, 8),
                                maintainState: true,
                                children: [
                                  SwitchListTile(
                                    title: const Text('증폭'),
                                    subtitle: Text(_boostEnabled
                                        ? '목소리를 키워서 내보냅니다'
                                        : '목소리를 원래 크기 그대로 내보냅니다'),
                                    value: _boostEnabled,
                                    onChanged: (v) {
                                      _dropResetUndo();
                                      setState(() => _boostEnabled = v);
                                      _engine.setBoost(v);
                                      _savePrefs();
                                    },
                                    contentPadding: EdgeInsets.zero,
                                    dense: true,
                                  ),
                                  _SliderTile(
                                    label: '증폭 크기',
                                    value: _gain,
                                    min: 1.0,
                                    max:
                                        4.0, // native caps gain at 4x (8x clipped through the limiter)
                                    valueLabel: _boostEnabled
                                        ? '${_gain.toStringAsFixed(1)}배'
                                        : '1.0배',
                                    // Native pins gain to 1.0 while boost is off.
                                    onChanged: _boostEnabled
                                        ? (v) {
                                            _dropResetUndo();
                                            setState(() => _gain = v);
                                            _sendParam('gain',
                                                () => _engine.setGain(v));
                                          }
                                        : null,
                                    onChangeEnd: (_) => _savePrefs(),
                                  ),
                                  _SliderTile(
                                    label: '노이즈 게이트',
                                    value: _gateThresholdDb,
                                    min: -60.0,
                                    max: -10.0,
                                    valueLabel:
                                        '${_gateThresholdDb.round()} dB',
                                    onChanged: (v) {
                                      _dropResetUndo();
                                      setState(() => _gateThresholdDb = v);
                                      _sendParam('gate',
                                          () => _engine.setGateThreshold(v));
                                    },
                                    onChangeEnd: (_) => _savePrefs(),
                                  ),
                                  // Horizontal like every other slider: vertical EQ sliders
                                  // grabbed the page's scroll drag and silently moved bands.
                                  for (int band = 0;
                                      band < _kEqBands.length;
                                      band++)
                                    _SliderTile(
                                      label: 'EQ ${_kEqBands[band]}',
                                      value: _eqGains[band],
                                      min: -12,
                                      max: 12,
                                      valueLabel: _signedDb(_eqGains[band]),
                                      onChanged: (v) {
                                        _dropResetUndo();
                                        setState(() => _eqGains[band] = v);
                                        _sendParam('eq$band',
                                            () => _engine.setEQBand(band, v));
                                      },
                                      onChangeEnd: (_) => _savePrefs(),
                                    ),
                                  SwitchListTile(
                                    title: const Text('하울링 억제'),
                                    subtitle: const Text('스피커에서 삐 소리가 나면 켜세요'),
                                    value: _freqShiftEnabled,
                                    onChanged: (v) {
                                      _dropResetUndo();
                                      setState(() => _freqShiftEnabled = v);
                                      _engine.setFrequencyShift(v);
                                      _savePrefs();
                                    },
                                    contentPadding: EdgeInsets.zero,
                                    dense: true,
                                  ),
                                  SwitchListTile(
                                    title: const Text('스피커 모드 자동'),
                                    subtitle: Text(_speakerAecAuto
                                        ? '스피커로 쓰면 에코 제거를 자동으로 켭니다'
                                        : '항상 끕니다 (하울링 주의)'),
                                    value: _speakerAecAuto,
                                    onChanged: (v) {
                                      _dropResetUndo();
                                      setState(() => _speakerAecAuto = v);
                                      _engine.setSpeakerAec(v);
                                      _savePrefs();
                                      _refreshRouteAfterSwitch();
                                    },
                                    contentPadding: EdgeInsets.zero,
                                    dense: true,
                                  ),
                                  SwitchListTile(
                                    title: const Text('음정 표시'),
                                    subtitle: const Text(
                                        '노래하는 음과 최근 5초 음정 그래프를 보여줍니다'),
                                    value: _pitchView,
                                    onChanged: (v) {
                                      setState(() => _pitchView = v);
                                      _pitchScorer
                                          .add(null); // frames stop or restart
                                      if (_running) _setPitchMonitor(v);
                                      if (!v) _clearPitch();
                                      _savePrefs();
                                    },
                                    contentPadding: EdgeInsets.zero,
                                    dense: true,
                                  ),
                                  SwitchListTile(
                                    title: const Text('다음 날 알림'),
                                    subtitle:
                                        const Text('처음 쓴 다음 날 한 번만 알려드려요'),
                                    value: _reminderEnabled,
                                    onChanged: (v) {
                                      setState(() => _reminderEnabled = v);
                                      Reminder.setEnabled(v);
                                    },
                                    contentPadding: EdgeInsets.zero,
                                    dense: true,
                                  ),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: TextButton.icon(
                                      onPressed: _resetAdvanced,
                                      icon: const Icon(Icons.restart_alt),
                                      label: const Text('기본값으로 되돌리기'),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                  final why = _saved?.why;
                  return _CutNoticeSlot(
                    key: const Key('homeBox'),
                    line: why == null ? null : _savedReason,
                    pageScroll: _pageScroll,
                    row: _cutRow,
                    // Only where Stop stays whole under the row, with the
                    // captions gone: smaller windows do without it.
                    room: liveViewport - _CutNotice.rowHeight(context) >=
                        _ControlDeck.stopFloor,
                    notice: why == null
                        ? const SizedBox.shrink()
                        : _CutNotice(
                            why: why,
                            premium: _saved!.premiumLink,
                            onTap: _onCutNotice),
                    page: SingleChildScrollView(
                      key: const Key('homePage'),
                      controller: _pageScroll,
                      // From the bottom: when the chrome has to scroll, the Start
                      // button is what shows first and it stays put as content grows.
                      reverse: true,
                      child: _FirstFit(
                        count: plans.length,
                        builder: (context, i) {
                          final plan = plans[i];
                          return _PinnedBody(
                            viewport: box.maxHeight,
                            settingsScroll: settingsScroll,
                            pageScroll: _pageScroll,
                            top: plan.scaled(_running
                                ? _LiveStage(
                                    status: _status,
                                    output: _output,
                                    latencyMs: _latency.ms(_output, _latencyMs,
                                        aec: _speakerAec),
                                    latency: _latency.label(_output, _latencyMs,
                                        aec: _speakerAec),
                                    level: _rmsLevel)
                                : const SizedBox.shrink()),
                            body: settings,
                            card: _saved == null
                                ? const SizedBox.shrink()
                                : plan.scaled(_SavedCard(
                                    take: _saved!,
                                    running: _running,
                                    reasonKey: _savedReason,
                                    onShare: () =>
                                        _shareRecording(_saved!.path!),
                                    onOpenList: _openRecordings,
                                    onDismiss: () => setState(() {
                                      _saved = null;
                                      _releaseOwed = false;
                                      _cutRow.release();
                                    }),
                                    onPremium: () =>
                                        requirePremium(context, 'mr_rec'),
                                  )),
                            // The plan draws what is above the buttons. The
                            // buttons themselves are drawn one way whatever the
                            // state ([_ControlDeck]), or they would move. The
                            // buttons move in places that are no tap on
                            // them: where the row of a cut take first takes
                            // the captions (the cut card arrives: 39 dp at
                            // 360x350 and 1.0x), where the card is closed,
                            // and, with no card left, at the next moment that
                            // is no tap ([_releaseStaleHold]). Nothing moves
                            // as the row goes, a take begins or ends, the
                            // card is shared or the list opened, or the
                            // session starts or stops: the captions stay clear
                            // of the row until then ([_CutRow.held]).
                            deck: Listener(
                              onPointerDown: (e) =>
                                  _deckPointer(e.pointer, down: true),
                              onPointerUp: (e) =>
                                  _deckPointer(e.pointer, down: false),
                              onPointerCancel: (e) =>
                                  _deckPointer(e.pointer, down: false),
                              child: KeyedSubtree(
                                key: const Key('controlDeck'),
                                child: _ControlDeck(
                                  header: _running
                                      ? plan.scaled(_PinnedMix(
                                          volume: _masterVolume,
                                          echo: _echoFeedback,
                                          capNote: _capActive
                                              ? '스피커에서는 에코 반복이 최대 ${(kSpeakerMaxFeedback * 100).round()}%예요'
                                              : null,
                                          stacked: plan.stacked,
                                          onVolume: _onVolume,
                                          onEcho: _onEchoFeedback,
                                          onChangeEnd: () => _savePrefs(),
                                        ))
                                      : null,
                                  viewport: liveViewport,
                                  row: _cutRow,
                                  running: _running,
                                  busy: _busy,
                                  recording: _recording,
                                  recSeconds: _recSeconds,
                                  // The limit is shown as soon as an MR is loaded, before it is played: an MR started after 60 s
                                  // cuts the take at once.
                                  freeCapped: () =>
                                      _mr.loaded != null &&
                                      !_takeEntitled &&
                                      !Premium.entitled,
                                  tuneOn: _tuneOn,
                                  tuneLatched: _tuneLatched,
                                  onToggle: _toggle,
                                  onRecord: _toggleRecording,
                                  onTakeLift: _markTap,
                                  onTunePressed: (down) =>
                                      _setTune(pressed: down),
                                  onTuneLatchChanged: (on) =>
                                      _setTune(latched: on),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  );
                },
              ),
            ),
            // AdMob: keep the banner clear of the Start/Stop button so a thumb
            // aimed at the button cannot land on the ad. The deck's captions and
            // padding plus the banner slot's own margin already give that gap, so
            // only a small spacer here (24 dp made a dead band above the ad).
            const Divider(height: 1),
            const SizedBox(height: 8),
            const AdBanner(),
          ],
        ),
      ),
    );
  }
}

/// The chrome outside the settings scroll view (live card, saved take, control
/// deck) has no room to grow. Where it does not fit at the system text size it
/// is capped at this scale (see [PinnedPlan]); the scrolling content keeps the
/// full scale. The deck's buttons and captions are always capped at it, fit or
/// not: a scale chosen by what fits changes with the state (idle fits more
/// than live), and the buttons would move with it.
const double kPinnedTextScaleMax = 1.3;

/// From this text scale the pinned volume/echo sliders stack, one per row:
/// side by side their tracks shrink below what a thumb can use.
const double kPinnedStackScale = 1.1;

/// The settings keep at least this much height (dp) under pinned chrome. Chrome
/// that cannot leave it is not pinned: it scrolls with the settings. A saved
/// take's card may take it while it is shown (the card is closed, or the take
/// is replaced, and the settings are back).
const double kMinScrollArea = 120;

/// One way to draw the chrome above the deck's buttons (live card, saved take,
/// volume/echo): how far it follows the system text size and whether the
/// volume/echo sliders stack.
class PinnedPlan {
  const PinnedPlan({this.maxScale, required this.stacked});

  /// Cap on the chrome's text scale; null follows the system.
  final double? maxScale;

  /// One volume/echo slider per row.
  final bool stacked;

  /// The plans to try, in order, at system text scale [scale]: as the system
  /// asks, capped at [kPinnedTextScaleMax], the sliders side by side, then at
  /// 1.0. Plans that would draw the same thing as an earlier one are left out.
  /// Which one is used is decided by laying each out for real ([_FirstFit]):
  /// the first whose chrome is pinned ([_RenderPinnedBody.pinned]). When none
  /// is the chrome scrolls, drawn by the last (most compact) plan.
  static List<PinnedPlan> ladder(double scale) {
    final capped = min(scale, kPinnedTextScaleMax);
    final seen = <(double, bool)>{};
    return [
      for (final (cap, stacked) in [
        (null, scale > kPinnedStackScale),
        (kPinnedTextScaleMax, capped > kPinnedStackScale),
        (kPinnedTextScaleMax, false),
        (1.0, false),
      ])
        if (seen.add((min(scale, cap ?? scale), stacked)))
          PinnedPlan(maxScale: cap, stacked: stacked),
    ];
  }

  /// [child] under this plan's text scale. Always the same widget type, so
  /// moving between plans updates the chrome instead of rebuilding its State.
  Widget scaled(Widget child) => MediaQuery.withClampedTextScaling(
        maxScaleFactor: maxScale ?? double.infinity,
        child: child,
      );
}

/// Builds its child during layout: `builder(0)`, `builder(1)`, ... until the
/// [_PinnedBody] it returns comes out pinned, so the choice is made from the
/// sizes the widgets really take. When none does the chrome scrolls, drawn by
/// the last option (the most compact one).
///
/// Pinned chrome is never given up for chrome that scrolls. A card that comes
/// takes its height from the settings, all of it if need be, so the option
/// chosen without it stays while the chrome and the card fit the page:
/// neither the text nor the sliders change under a thumb, and what is above
/// the buttons (the live card) stays on screen. Where they do not fit, the
/// first smaller option in which they do is used, and the chrome scrolls only
/// when there is none.
///
/// Nothing is remembered from one layout to the next. The option is what the
/// window, the text size and the state on screen give, however they came about:
/// an option that was pinned before the banner or the window changed says
/// nothing about the page there is now.
class _FirstFit extends RenderObjectWidget {
  const _FirstFit({required this.count, required this.builder});

  final int count;
  final Widget Function(BuildContext context, int option) builder;

  @override
  RenderObjectElement createElement() => _FirstFitElement(this);

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderFirstFit()..count = count;

  @override
  void updateRenderObject(BuildContext context, _RenderFirstFit renderObject) =>
      renderObject.count = count;
}

// The single-child, build-in-layout element of LayoutBuilder, with the option
// to build passed in by the render object.
class _FirstFitElement extends RenderObjectElement {
  _FirstFitElement(_FirstFit super.widget);

  @override
  _RenderFirstFit get renderObject => super.renderObject as _RenderFirstFit;

  Element? _child;
  int? _built; // the option [_child] was last built for
  bool _needsBuild = true;

  @override
  void visitChildren(ElementVisitor visitor) {
    if (_child != null) visitor(_child!);
  }

  @override
  void forgetChild(Element child) {
    _child = null;
    super.forgetChild(child);
  }

  @override
  void mount(Element? parent, Object? newSlot) {
    super.mount(parent, newSlot);
    renderObject.build = _build;
  }

  @override
  void update(_FirstFit newWidget) {
    super.update(newWidget);
    _needsBuild = true;
    renderObject.scheduleLayoutCallback();
  }

  @override
  void performRebuild() {
    _needsBuild = true;
    renderObject.scheduleLayoutCallback();
    super.performRebuild();
  }

  @override
  void unmount() {
    renderObject.build = null;
    super.unmount();
  }

  void _build(int option) {
    owner!.buildScope(
        this,
        _needsBuild || option != _built
            ? () {
                _child = updateChild(
                    _child, (widget as _FirstFit).builder(this, option), null);
                _needsBuild = false;
                _built = option;
              }
            : null);
  }

  @override
  void insertRenderObjectChild(RenderBox child, Object? slot) =>
      renderObject.child = child;

  @override
  void moveRenderObjectChild(
      RenderObject child, Object? oldSlot, Object? newSlot) {}

  @override
  void removeRenderObjectChild(RenderObject child, Object? slot) =>
      renderObject.child = null;
}

class _RenderFirstFit extends RenderProxyBox
    with RenderObjectWithLayoutCallbackMixin {
  int count = 1;
  void Function(int option)? build;
  int _option = 0;
  bool _mayUnpin = false;

  @override
  void layoutCallback() {
    build!(_option);
    // Set here, where a layout may change its subtree: the child lays out
    // again when the same option goes from measured to laid out unpinned.
    (child! as _RenderPinnedBody).mayUnpin = _mayUnpin;
  }

  /// Lays the child out by [option]. An option that does not fit is only
  /// measured (the settings and their scroll offset are left alone) unless
  /// [mayUnpin]. Returns whether it is pinned.
  bool _layoutOption(int option, {required bool mayUnpin}) {
    _option = option;
    _mayUnpin = mayUnpin;
    runLayoutCallback();
    child!.layout(constraints, parentUsesSize: true);
    return (child! as _RenderPinnedBody).pinned;
  }

  @override
  void performLayout() {
    // The last one is used whatever comes of it: it is laid out either way.
    for (var i = 0; i < count; i++) {
      if (_layoutOption(i, mayUnpin: i == count - 1)) break;
    }
    size = constraints.constrain(child!.size);
  }
}

/// [top], [body], [card] and [deck] in a column [viewport] dp tall, inside a
/// scroll view. [top], [card] and [deck] (the chrome) take the height they
/// need. When [top] and [deck] leave [body] (a scroll view itself)
/// [kMinScrollArea], it gets the rest and they stay pinned around it. [card]
/// is the chrome that comes and goes within a state (empty when there is
/// none): it takes its height from [body], down to nothing, and the chrome
/// stays pinned while it fits. Otherwise [body] is as tall as its content and
/// all four scroll together in the outer scroll view. Either way nothing can
/// overflow.
///
/// [settingsScroll] and [pageScroll] are the controllers of [body] and of the
/// outer scroll view (reversed: 0 is the bottom). Unpinned, [body] cannot
/// scroll and its offset would be lost: it is kept, and given back when the
/// chrome is pinned again, less what the page was scrolled up meanwhile. The
/// page itself opens at the bottom, where the buttons are.
class _PinnedBody extends MultiChildRenderObjectWidget {
  _PinnedBody({
    required this.viewport,
    required this.settingsScroll,
    required this.pageScroll,
    required Widget top,
    required Widget body,
    required Widget card,
    required Widget deck,
  }) : super(children: [top, body, card, deck]);

  final double viewport;
  final ScrollController? settingsScroll;
  final ScrollController pageScroll;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderPinnedBody(viewport)
        ..settingsScroll = settingsScroll
        ..pageScroll = pageScroll;

  @override
  void updateRenderObject(
          BuildContext context, _RenderPinnedBody renderObject) =>
      renderObject
        ..viewport = viewport
        ..settingsScroll = settingsScroll
        ..pageScroll = pageScroll;
}

class _PinnedBodyParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderPinnedBody extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _PinnedBodyParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _PinnedBodyParentData> {
  _RenderPinnedBody(this._viewport);

  double _viewport;
  set viewport(double value) {
    if (value == _viewport) return;
    _viewport = value;
    markNeedsLayout();
  }

  ScrollController? settingsScroll;
  ScrollController? pageScroll;

  /// Whether the last layout pinned the chrome: without the card it leaves
  /// the settings [kMinScrollArea], and with it the chrome fits the viewport.
  bool pinned = true;

  /// False while [_RenderFirstFit] is trying options: chrome that does not fit
  /// is then only measured, and the body keeps its layout and scroll offset.
  bool _mayUnpin = true;
  set mayUnpin(bool value) {
    if (value == _mayUnpin) return;
    _mayUnpin = value;
    markNeedsLayout();
  }

  bool? _bodyPinned; // how the body was last laid out
  double? _keptSettings; // the settings' offset when the chrome was unpinned

  static ScrollPosition? _position(ScrollController? controller) {
    if (controller == null || controller.positions.length != 1) return null;
    final position = controller.positions.single;
    return position.hasPixels && position.hasContentDimensions
        ? position
        : null;
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _PinnedBodyParentData) {
      child.parentData = _PinnedBodyParentData();
    }
  }

  @override
  void performLayout() {
    final top = firstChild!;
    final body = childAfter(top)!;
    final card = childAfter(body)!;
    final deck = lastChild!;
    final wide = BoxConstraints.tightFor(width: constraints.maxWidth);
    top.layout(wide, parentUsesSize: true);
    card.layout(wide, parentUsesSize: true);
    deck.layout(wide, parentUsesSize: true);
    final bare = top.size.height + deck.size.height;
    final chrome = bare + card.size.height;
    pinned = bare + kMinScrollArea <= _viewport && chrome <= _viewport;
    if (!pinned && !_mayUnpin) {
      size = constraints.constrain(Size(constraints.maxWidth, _viewport));
      return;
    }
    // Laid out unbounded the settings cannot scroll: their offset drops to 0.
    if (_bodyPinned == true && !pinned) {
      _keptSettings = _position(settingsScroll)?.pixels;
    }
    // The page is read before this layout changes it. It was left at the
    // bottom (0); scrolling it up counts against the offset that was kept.
    final page = _bodyPinned == false && pinned ? _position(pageScroll) : null;
    body.layout(pinned ? wide.tighten(height: _viewport - chrome) : wide,
        parentUsesSize: true);
    final settings = page == null ? null : _position(settingsScroll);
    if (page != null && settings != null) {
      settings.correctPixels(clampDouble(
          (_keptSettings ?? page.maxScrollExtent) - page.pixels,
          settings.minScrollExtent,
          settings.maxScrollExtent));
    }
    _bodyPinned = pinned;
    final height = max(_viewport, chrome + body.size.height);
    (body.parentData! as BoxParentData).offset = Offset(0, top.size.height);
    (card.parentData! as BoxParentData).offset =
        Offset(0, height - deck.size.height - card.size.height);
    (deck.parentData! as BoxParentData).offset =
        Offset(0, height - deck.size.height);
    size = constraints.constrain(Size(constraints.maxWidth, height));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}

/// [page], and over it [notice] on a row of its own while the line of the
/// saved take's card that says why the take was cut ([line]) is not whole in
/// this box. [line] is null when no take was cut: there is no notice then.
///
/// The row is taken from the top of [page], which is anchored at its bottom
/// (the page is a reversed scroll view): nothing under the row moves as it
/// comes or goes. The deck keeps its captions clear of the row only while it
/// is there ([_CutRow], [_CaptionFit]), which moves the card down by what the
/// captions give up ([_CutRow.given]): whether the line is whole is judged
/// where it would be without that, or the row would take itself away and come
/// back. It is read from where the line really is once a frame is done
/// (layout may not read what is below it), and the row comes in the frame
/// after, with the captions: as a card comes, as the window or the text
/// changes, as the page scrolls ([pageScroll]: a scroll lays nothing out by
/// itself). Chrome that is pinned has the card whole on screen, so only a page
/// that scrolls ever gives up the row.
///
/// There is no row ([room] false) where Stop would not be whole under it even
/// with the captions gone: a window that small says why on the card, if it
/// can, and aloud.
class _CutNoticeSlot extends MultiChildRenderObjectWidget {
  _CutNoticeSlot({
    super.key,
    required this.line,
    required this.pageScroll,
    required this.row,
    required this.room,
    required Widget notice,
    required Widget page,
  }) : super(children: [notice, page]);

  final GlobalKey? line;
  final ScrollController pageScroll;
  final _CutRow row;
  final bool room;

  @override
  MultiChildRenderObjectElement createElement() => _CutNoticeSlotElement(this);

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderCutNoticeSlot(line, pageScroll, row, room);

  @override
  void updateRenderObject(
          BuildContext context, _RenderCutNoticeSlot renderObject) =>
      renderObject
        ..line = line
        ..pageScroll = pageScroll
        ..room = room;
}

/// Whether the notice of a cut take has its row ([_RenderCutNoticeSlot] says,
/// [_ControlDeck] listens), and what the deck gave up to keep Stop whole under
/// it.
///
/// What the row took from the captions is kept once the row has been shown
/// ([held]), whether the row is there or not: the row goes when a new take is
/// started (its card goes), and the buttons it took the room for must not move
/// under the finger that just pressed Record, Stop or Start. The hold goes with
/// the card, not with the row: a plain card that replaces a cut card (the
/// singer's own take) carries it until that card is closed, and sharing the
/// card or opening the list leaves it, the card being there still. It is given
/// back ([release]) when the card is closed, or, with no card left (a take
/// that was lost with no file), at the next moment that is no tap on the take
/// buttons: a take that ends on its own, back from the list, the app resumed. A restart of the app starts with nothing held.
class _CutRow extends ValueNotifier<bool> {
  _CutRow() : super(false);

  /// How much taller the deck would be without the row: the captions that give
  /// way to it ([_RenderCaptionFit]).
  double given = 0;

  bool _held = false;

  /// Whether the captions keep clear of the row, row or no row: it was shown
  /// and its card (or a plain one in its place) is there, or nothing but the
  /// take buttons has acted since.
  bool get held => _held;

  /// The captions come back (the caller rebuilds the deck).
  void release() => _held = false;

  @override
  set value(bool newValue) {
    if (newValue) _held = true;
    super.value = newValue;
  }
}

// A notice that is not shown is off stage, like the captions [_CaptionFit]
// does not show.
class _CutNoticeSlotElement extends MultiChildRenderObjectElement {
  _CutNoticeSlotElement(_CutNoticeSlot super.widget);

  @override
  void debugVisitOnstageChildren(ElementVisitor visitor) {
    final slot = renderObject as _RenderCutNoticeSlot;
    for (final child in children) {
      if (slot.shown || child.renderObject != slot.firstChild) visitor(child);
    }
  }
}

class _CutNoticeSlotParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderCutNoticeSlot extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CutNoticeSlotParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CutNoticeSlotParentData> {
  _RenderCutNoticeSlot(this._line, this._pageScroll, this._row, this._room);

  GlobalKey? _line;
  set line(GlobalKey? value) {
    if (value == _line) return;
    _line = value;
    markNeedsLayout();
  }

  ScrollController _pageScroll;
  set pageScroll(ScrollController value) {
    if (value == _pageScroll) return;
    if (attached) _pageScroll.removeListener(_scrolled);
    _pageScroll = value;
    if (attached) _pageScroll.addListener(_scrolled);
    markNeedsLayout();
  }

  final _CutRow _row;

  bool _room;
  set room(bool value) {
    if (value == _room) return;
    _room = value;
    markNeedsLayout();
  }

  /// Whether the last layout gave the notice its row.
  bool shown = false;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _pageScroll.addListener(_scrolled);
  }

  @override
  void detach() {
    _pageScroll.removeListener(_scrolled);
    super.detach();
  }

  // The line moved on screen.
  void _scrolled() => _checkAfterFrame();

  bool _checking = false;

  /// Where the line is is read when the frame is done: layout may not read
  /// what is laid out below it (a descendant's size, a paint transform), and
  /// the page puts itself inside a new extent while it lays out. One frame
  /// later the row comes or goes, with nothing under it moved.
  void _checkAfterFrame() {
    if ((_line == null && !shown) || _checking) return;
    _checking = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _checking = false;
      if (attached) _check();
    });
  }

  void _check() {
    final line = _lineIn(lastChild!);
    var cut = false;
    if (line != null && _room) {
      // In this box, where the page's bottom is this box's whether the row is
      // there or not, and the line where it is without the row's captions.
      final real = line.localToGlobal(Offset.zero, ancestor: this).dy;
      final bottom = real + line.size.height;
      final top = real - (shown ? _row.given : 0);
      cut = top < -precisionErrorTolerance ||
          top + line.size.height > size.height + precisionErrorTolerance;
      if (shown && _row.held) {
        // The captions stay as they are whether the row goes or not, so the
        // line is where it is and the row goes only where it is whole there:
        // it would come back at once otherwise. A line that is whole there
        // but was cut where it would be without the captions keeps the row
        // (the hysteresis, [cut] as judged above). It is bounded by the
        // sizes, so no bound is tested here: the captions give up at most 39
        // dp at 1.0x and 31 dp from 1.3x ([_CutRow.given]) and the row is 24
        // or 30 dp, so the line is under the row by less than twice the
        // row's height.
        final now = real < -precisionErrorTolerance ||
            bottom > size.height + precisionErrorTolerance;
        cut = now || cut;
      }
    }
    if (cut != shown) {
      shown = cut;
      _row.value = cut;
      markNeedsLayout();
    }
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CutNoticeSlotParentData) {
      child.parentData = _CutNoticeSlotParentData();
    }
  }

  /// The line of the card, when a take was cut and its card is in [page].
  RenderBox? _lineIn(RenderBox page) {
    final line = _line?.currentContext?.findRenderObject();
    if (line is! RenderBox || !line.attached || !line.hasSize) return null;
    for (RenderObject? up = line; up != null; up = up.parent) {
      if (up == page) return line;
    }
    return null;
  }

  @override
  void performLayout() {
    final notice = firstChild!;
    final page = lastChild!;
    size = constraints.biggest;
    notice.layout(BoxConstraints.tightFor(width: size.width),
        parentUsesSize: true);
    // Loose in height: what is laid out again in the page is laid out again
    // here, and the notice placed by it.
    BoxConstraints under(bool row) => BoxConstraints(
        minWidth: size.width,
        maxWidth: size.width,
        maxHeight: max(0, size.height - (row ? notice.size.height : 0)));
    page.layout(under(shown), parentUsesSize: true);
    (page.parentData! as BoxParentData).offset =
        Offset(0, size.height - page.size.height);
    _checkAfterFrame();
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    for (final child in [if (shown) firstChild!, lastChild!]) {
      final at = (child.parentData! as BoxParentData).offset;
      if (result.addWithPaintOffset(
          offset: at,
          position: position,
          hitTest: (result, position) =>
              child.hitTest(result, position: position))) {
        return true;
      }
    }
    return false;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    _checkAfterFrame();
    for (final child in [lastChild!, if (shown) firstChild!]) {
      context.paintChild(
          child, offset + (child.parentData! as BoxParentData).offset);
    }
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    if (shown) visitor(firstChild!);
    visitor(lastChild!);
  }
}

class _SliderTile extends StatelessWidget {
  const _SliderTile({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.valueLabel,
    required this.onChanged,
    this.onChangeEnd,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final String valueLabel;
  final ValueChanged<double>? onChanged; // null = disabled
  final ValueChanged<double>? onChangeEnd; // nullable

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    final enabled = onChanged != null;
    // One row (48dp at least, taller when the text is scaled up): label,
    // slider, value. TalkBack otherwise reads a bare "slider, 35%" with no name.
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: Row(
        children: [
          SizedBox(
            width: scaledWidth(context, 88),
            child: Text(label,
                style: tt.bodyMedium,
                maxLines: 3,
                overflow: TextOverflow.ellipsis),
          ),
          Expanded(
            child: Semantics(
              label: label,
              value: valueLabel,
              child: SizedBox(
                height: 48,
                child: Slider(
                  value: value,
                  min: min,
                  max: max,
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  onChanged: onChanged,
                  onChangeEnd: onChangeEnd,
                ),
              ),
            ),
          ),
          SizedBox(
            width: scaledWidth(context, 64),
            child: Text(
              valueLabel,
              textAlign: TextAlign.end,
              style: tt.labelLarge?.copyWith(
                fontWeight: FontWeight.w700,
                color: enabled
                    ? const Color(0xFFC9A8FF)
                    : Theme.of(context).disabledColor,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Fixed bottom deck: record (left), start/stop (center), auto-tune pad (right).
class _ControlDeck extends StatelessWidget {
  const _ControlDeck({
    this.header,
    required this.viewport,
    required this.row,
    required this.running,
    required this.busy,
    required this.recording,
    required this.recSeconds,
    required this.freeCapped,
    required this.tuneOn,
    required this.tuneLatched,
    required this.onToggle,
    required this.onRecord,
    required this.onTakeLift,
    required this.onTunePressed,
    required this.onTuneLatchChanged,
  });

  /// Pinned 볼륨/에코 above the buttons while singing.
  final Widget? header;

  /// The height (dp) the page has during a session: the same number while
  /// idle, or the captions picked by it would change on Start.
  final double viewport;

  /// While the notice of a cut take has its row the captions keep clear of it.
  final _CutRow row;

  final bool running;
  final bool busy;
  final bool recording;
  final ValueListenable<int> recSeconds;

  /// The take in progress will be cut at the MR free limit (read on every tick: the MR can start mid-take).
  final bool Function() freeCapped;
  final bool tuneOn;
  final bool tuneLatched;
  final VoidCallback onToggle;
  final VoidCallback onRecord;
  // A finger lifted off Record or Start/Stop, whether the button is enabled
  // (so its onPressed runs) or not: a tap of the take buttons either way.
  final VoidCallback onTakeLift;
  final ValueChanged<bool> onTunePressed;
  final ValueChanged<bool> onTuneLatchChanged;

  static const _padding = EdgeInsets.fromLTRB(16, 14, 16, 12);

  /// Every control sits in a slot this tall (the Start/Stop disc fills it).
  static const double _slot = 84;

  /// The least the page can show of the deck with Stop whole: its slot and
  /// what is under it (the captions gone).
  static double get stopFloor => _slot + _padding.bottom + _edge;

  static const double _edge = 1;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final muted = cs.onSurfaceVariant.withValues(alpha: 0.7);

    // The captions under the three buttons, one third of the deck each, drawn
    // up to [maxScale] on [lines] lines at most, the second caption of each
    // only with [subs].
    //
    // The deck is anchored at the bottom with the buttons above their
    // captions, so a caption that grows a line moves every button. Each third
    // therefore lays out the captions of all its states and shows one: its
    // height is that of the tallest, whatever the state.
    Widget captionRow(
        {required double maxScale, required int lines, required bool subs}) {
      final overflow = lines == 1 ? TextOverflow.ellipsis : null;
      Widget captions(Widget caption, String? sub, {Color? subColor}) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              caption,
              if (subs && sub != null)
                ExcludeSemantics(
                  child: Text(sub,
                      textAlign: TextAlign.center,
                      maxLines: lines,
                      overflow: overflow,
                      style: subColor != null
                          ? tt.bodySmall?.copyWith(
                              color: subColor, fontWeight: FontWeight.w600)
                          : tt.bodySmall?.copyWith(color: muted)),
                ),
            ],
          );
      // Wraps to a second line at large text sizes instead of shrinking.
      Widget label(String text, {bool enabled = true}) => Text(
            text,
            textAlign: TextAlign.center,
            maxLines: lines,
            overflow: overflow,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: enabled ? cs.onSurface : muted,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          );

      // A take's captions: the time, and what is left of the free MR limit.
      Widget take(int sec, {required bool capped}) {
        const timeStyle = TextStyle(
          fontSize: 15,
          fontFeatures: [FontFeature.tabularFigures()],
        );
        final left =
            (kMrFreeRecordSeconds - sec).clamp(0, kMrFreeRecordSeconds);
        return captions(
          ExcludeSemantics(
            // One line that must stay whole: shrinks to its third of the deck
            // when the text is too large for it.
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_m(sec),
                      style: timeStyle.copyWith(
                          color: kRec, fontWeight: FontWeight.w800)),
                  if (capped) ...[
                    const SizedBox(width: 4),
                    Text('/ ${_m(kMrFreeRecordSeconds)}',
                        style: timeStyle.copyWith(
                            color: cs.onSurface, fontWeight: FontWeight.w600)),
                  ],
                ],
              ),
            ),
          ),
          capped ? '$left초 남음' : null,
          subColor: kRec,
        );
      }

      Widget third(int shown, List<Widget> states) => IndexedStack(
          index: shown, alignment: Alignment.topCenter, children: states);
      return MediaQuery.withClampedTextScaling(
        maxScaleFactor: maxScale,
        child: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: ValueListenableBuilder<int>(
                  valueListenable: recSeconds,
                  // The countdown is read per tick; the MR can start mid-take.
                  builder: (context, sec, _) => third(
                    recording ? 4 : (running ? 1 : 0),
                    [
                      captions(
                          ExcludeSemantics(child: label('녹음', enabled: false)),
                          '시작 후 가능'),
                      captions(ExcludeSemantics(child: label('녹음')), null),
                      // Both: the longer time is the shorter one where it has
                      // to shrink to its third.
                      take(0, capped: true),
                      take(0, capped: false),
                      if (recording) take(sec, capped: freeCapped()),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: third(
                  running ? 1 : 0,
                  [
                    for (final text in ['시작', '끝내기'])
                      ExcludeSemantics(child: label(text)),
                  ],
                ),
              ),
              Expanded(
                child: third(
                  tuneLatched ? 1 : 0,
                  [
                    for (final sub in ['누르는 동안', '고정됨'])
                      captions(
                          ExcludeSemantics(
                              child: label('오토튠', enabled: running)),
                          sub),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    final decoration = BoxDecoration(
      color: cs.surfaceContainerHigh,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      // Flutter only paints a radius with a uniform border; the bottom edge
      // is hidden by the divider below anyway.
      border:
          Border.all(width: _edge, color: Colors.white.withValues(alpha: 0.06)),
    );
    // What the Container keeps clear around its child: its padding and the
    // decoration's (the border).
    final inset =
        _padding.add(decoration.padding).resolve(Directionality.of(context));
    return Container(
      padding: _padding,
      decoration: decoration,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (header != null) ...[
            header!,
            const Divider(height: 1, color: kPanelBorder),
            const SizedBox(height: 12),
          ],
          // One text scale for the buttons and their captions in every state
          // and under every [PinnedPlan]: that puts the buttons at the same
          // height above the deck's bottom edge from Start to Stop.
          MediaQuery.withClampedTextScaling(
            maxScaleFactor: kPinnedTextScaleMax,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    for (final control in [
                      Listener(
                        behavior: HitTestBehavior.translucent,
                        onPointerUp: (_) => onTakeLift(),
                        child: _RecordButton(
                          enabled: running,
                          recording: recording,
                          seconds: recSeconds,
                          freeCapped: freeCapped,
                          onPressed: onRecord,
                        ),
                      ),
                      Listener(
                        behavior: HitTestBehavior.translucent,
                        onPointerUp: (_) => onTakeLift(),
                        child: _StartButton(
                            running: running,
                            busy: busy,
                            onPressed: onToggle),
                      ),
                      _TunePad(
                        enabled: running,
                        active: tuneOn,
                        latched: tuneLatched,
                        onPressed: onTunePressed,
                        onLatchChanged: onTuneLatchChanged,
                      ),
                    ])
                      Expanded(
                        child: SizedBox(
                            height: _slot, child: Center(child: control)),
                      ),
                  ],
                ),
                // The page shows its bottom [viewport] dp, and the buttons
                // are above the captions: in a window too short for both, it
                // is the captions that give way (smaller, then fewer, then
                // none), not the top of the Stop button. Under the captions
                // is the deck's whole bottom inset, border included. While the
                // notice of a cut take ([_CutNotice]) has its row, taken from
                // the top of the page, which keeps its bottom, the captions
                // leave that row too, or Stop would be cut by it. Once it has
                // been there they keep clear of it until its card is closed,
                // shared or the list opened ([_CutRow.held]), or the buttons
                // would move as the row goes, a take starts or it stops.
                // Otherwise nothing is reserved.
                ValueListenableBuilder<bool>(
                  valueListenable: row,
                  builder: (context, rowShown, _) => _CaptionFit(
                    maxHeight: viewport - _slot - inset.bottom,
                    reserve: rowShown || row.held
                        ? _CutNotice.rowHeight(context)
                        : 0,
                    row: row,
                    children: [
                      captionRow(
                          maxScale: kPinnedTextScaleMax, lines: 2, subs: true),
                      captionRow(maxScale: 1, lines: 1, subs: true),
                      captionRow(maxScale: 1, lines: 1, subs: false),
                      const SizedBox.shrink(),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Shows the first of [children] that is at most [maxHeight] less [reserve]
/// tall, else the last, and takes its size. What [reserve] takes from the
/// height it would have been without is left in [row]. Which one is decided in layout, from the height
/// each really takes (text size, wrapping), like the plans of [_FirstFit].
/// Nothing in it depends on the state of the session, so neither does the
/// choice.
class _CaptionFit extends MultiChildRenderObjectWidget {
  const _CaptionFit({
    required this.maxHeight,
    required this.reserve,
    required this.row,
    required super.children,
  });

  final double maxHeight;
  final double reserve;
  final _CutRow row;

  @override
  MultiChildRenderObjectElement createElement() => _CaptionFitElement(this);

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderCaptionFit(maxHeight, reserve, row);

  @override
  void updateRenderObject(
          BuildContext context, _RenderCaptionFit renderObject) =>
      renderObject
        ..maxHeight = maxHeight
        ..reserve = reserve;
}

// The children that are not shown are off stage, as in an IndexedStack.
class _CaptionFitElement extends MultiChildRenderObjectElement {
  _CaptionFitElement(_CaptionFit super.widget);

  @override
  void debugVisitOnstageChildren(ElementVisitor visitor) {
    final shown = (renderObject as _RenderCaptionFit).shown;
    for (final child in children) {
      if (child.renderObject == shown) visitor(child);
    }
  }
}

class _CaptionFitParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderCaptionFit extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CaptionFitParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CaptionFitParentData> {
  _RenderCaptionFit(this._maxHeight, this._reserve, this._row);

  final _CutRow _row;

  double _reserve;
  set reserve(double value) {
    if (value == _reserve) return;
    _reserve = value;
    markNeedsLayout();
  }

  double _maxHeight;
  set maxHeight(double value) {
    if (value == _maxHeight) return;
    _maxHeight = value;
    markNeedsLayout();
  }

  /// The child the last layout chose. The ones after it were not laid out.
  RenderBox? shown;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CaptionFitParentData) {
      child.parentData = _CaptionFitParentData();
    }
  }

  @override
  void performLayout() {
    shown = null;
    RenderBox? plain; // the one that fits without the reserve
    for (var child = firstChild; child != null; child = childAfter(child)) {
      child.layout(constraints, parentUsesSize: true);
      shown = child;
      if (plain == null &&
          child.size.height <= _maxHeight + precisionErrorTolerance) {
        plain = child;
      }
      if (child.size.height <=
          _maxHeight - _reserve + precisionErrorTolerance) {
        break;
      }
    }
    // The ones that are laid out are the ones up to the one shown, and that
    // is never before the one that fits without the reserve.
    _row.given = (plain ?? shown)?.size.height ?? 0;
    _row.given -= shown?.size.height ?? 0;
    size = constraints.constrain(shown?.size ?? Size.zero);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      shown?.hitTest(result, position: position) ?? false;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (shown != null) context.paintChild(shown!, offset);
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    if (shown != null) visitor(shown!);
  }
}

String _m(int sec) => '${sec ~/ 60}:${(sec % 60).toString().padLeft(2, '0')}';

/// 60dp record circle. Muted while the engine is off; while recording it is
/// filled, pulsing, and shows a check instead of a stop square (the only
/// square on screen is the session's 끝내기, so the two are never alike). The
/// elapsed time sits in the deck caption under it.
class _RecordButton extends StatefulWidget {
  const _RecordButton({
    required this.enabled,
    required this.recording,
    required this.seconds,
    required this.freeCapped,
    required this.onPressed,
  });

  final bool enabled;
  final bool recording;
  final ValueListenable<int> seconds;
  final bool Function() freeCapped;
  final VoidCallback onPressed;

  @override
  State<_RecordButton> createState() => _RecordButtonState();
}

class _RecordButtonState extends State<_RecordButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1000),
  );

  @override
  void initState() {
    super.initState();
    if (widget.recording) _pulse.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(_RecordButton old) {
    super.didUpdateWidget(old);
    if (widget.recording && !_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    } else if (!widget.recording && _pulse.isAnimating) {
      _pulse
        ..stop()
        ..value = 0;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.recording) return _body(context, 0, false);
    return ValueListenableBuilder<int>(
      valueListenable: widget.seconds,
      builder: (context, sec, _) => _body(context, sec, widget.freeCapped()),
    );
  }

  /// [sec]: elapsed seconds of the take; [capped]: it ends at [kMrFreeRecordSeconds] (free user, MR in it).
  Widget _body(BuildContext context, int sec, bool capped) {
    final enabled = widget.enabled;
    final recording = widget.recording;
    final dim = !enabled;
    final Widget icon = recording
        ? const Icon(Icons.check_rounded, color: Colors.white, size: 30)
        : Icon(Icons.fiber_manual_record,
            color: dim ? kRec.withValues(alpha: 0.5) : kRec, size: 26);
    final left = (kMrFreeRecordSeconds - sec).clamp(0, kMrFreeRecordSeconds);
    return Semantics(
      button: true,
      enabled: enabled,
      label: recording ? '녹음 정지' : '녹음',
      value: !recording
          ? null
          : '${sec ~/ 60}분 ${sec % 60}초 녹음됨${capped ? ', 무료 녹음 $left초 남음' : ''}',
      hint: enabled ? null : '시작한 뒤 녹음할 수 있습니다',
      excludeSemantics: true,
      onTap: enabled ? widget.onPressed : null,
      child: _ring(
        capped: capped,
        sec: sec,
        child: AnimatedBuilder(
          animation: _pulse,
          builder: (context, child) => Container(
            width: 60,
            height: 60,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              boxShadow: recording
                  ? [
                      BoxShadow(
                        color:
                            kRec.withValues(alpha: 0.25 + 0.35 * _pulse.value),
                        blurRadius: 8 + 10 * _pulse.value,
                      ),
                    ]
                  : null,
            ),
            child: child,
          ),
          child: Material(
            color: recording ? kRec : Colors.transparent,
            shape: CircleBorder(
              side: BorderSide(
                color: dim ? kRec.withValues(alpha: 0.35) : kRec,
                width: 2,
              ),
            ),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: enabled ? widget.onPressed : null,
              child: Center(child: icon),
            ),
          ),
        ),
      ),
    );
  }

  /// While the free MR limit applies, a progress ring around the circle fills toward it.
  Widget _ring(
      {required bool capped, required int sec, required Widget child}) {
    if (!capped) return child;
    return SizedBox(
      width: 72,
      height: 72,
      child: Stack(
        alignment: Alignment.center,
        children: [
          SizedBox.expand(
            child: CircularProgressIndicator(
              value: (sec / kMrFreeRecordSeconds).clamp(0.0, 1.0),
              strokeWidth: 3,
              color: kRec,
              backgroundColor: kRec.withValues(alpha: 0.2),
            ),
          ),
          child,
        ],
      ),
    );
  }
}

/// 84dp start/stop circle: neon gradient when stopped, error red when running.
class _StartButton extends StatelessWidget {
  const _StartButton({
    required this.running,
    required this.busy,
    required this.onPressed,
  });

  final bool running;
  final bool busy;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      enabled: !busy,
      label: running ? '끝내기' : '시작',
      excludeSemantics: true,
      onTap: busy ? null : onPressed,
      child: Container(
        width: 84,
        height: 84,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          // Running: dark disc with a neon ring, so it does not read as a
          // second red record button next to it.
          color: running ? cs.surfaceContainerHighest : null,
          border: running
              ? Border.all(color: const Color(0xFFB794FF), width: 2)
              : null,
          gradient: running
              ? null
              : const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [kNeonA, kNeonB],
                ),
          boxShadow: [
            BoxShadow(
                color: kNeonB.withValues(alpha: running ? 0.3 : 0.45),
                blurRadius: 18),
          ],
        ),
        child: Material(
          type: MaterialType.transparency,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: busy ? null : onPressed,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Icon(
                  running ? Icons.stop_rounded : Icons.play_arrow_rounded,
                  color: Colors.white.withValues(alpha: busy ? 0.5 : 1),
                  size: 40,
                ),
                if (busy)
                  const SizedBox(
                    width: 28,
                    height: 28,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: Colors.white,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Press-and-hold auto-tune DJ pad. Lit while held or latched; the pin badge
/// ("고정") keeps it on hands-free (and is the screen-reader path, since a long press
/// is awkward there).
class _TunePad extends StatelessWidget {
  const _TunePad({
    required this.enabled,
    required this.active,
    required this.latched,
    required this.onPressed,
    required this.onLatchChanged,
  });

  final bool enabled;
  final bool active;
  final bool latched;
  final ValueChanged<bool> onPressed;
  final ValueChanged<bool> onLatchChanged;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final lit = enabled && active;
    final iconColor = lit
        ? kStageBg
        : enabled
            ? kTune
            : kTune.withValues(alpha: 0.5);
    final latchTip = latched ? '오토튠 고정 해제' : '오토튠 고정';
    // 108x84 box: the badge's 48dp hit area has to stay inside the Stack (hits
    // outside a Stack's bounds are dropped); it only overlaps the pad's
    // rounded top-right corner.
    return SizedBox(
      width: 108,
      height: 84,
      child: Stack(
        children: [
          Positioned(
            left: 24,
            top: 24,
            width: 60,
            height: 60,
            child: Semantics(
              button: true,
              enabled: enabled,
              toggled: lit,
              label: '오토튠',
              hint: '누르고 있는 동안 음정이 보정됩니다',
              excludeSemantics: true,
              child: Listener(
                onPointerDown: enabled ? (_) => onPressed(true) : null,
                onPointerUp: (_) => onPressed(false),
                onPointerCancel: (_) => onPressed(false),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 80),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: lit ? kTune : Colors.transparent,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: enabled ? kTune : kTune.withValues(alpha: 0.35),
                      width: 2,
                    ),
                    boxShadow: lit
                        ? [
                            BoxShadow(
                              color: kTune.withValues(alpha: 0.6),
                              blurRadius: 20,
                            ),
                          ]
                        : null,
                  ),
                  child: Icon(Icons.graphic_eq, color: iconColor, size: 30),
                ),
              ),
            ),
          ),
          Positioned(
            left: 60,
            top: 0,
            width: 48,
            height: 48,
            child: Tooltip(
              message: latchTip,
              child: Semantics(
                button: true,
                enabled: enabled,
                toggled: latched,
                label: latchTip,
                excludeSemantics: true,
                onTap: enabled ? () => onLatchChanged(!latched) : null,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: enabled ? () => onLatchChanged(!latched) : null,
                  child: Center(
                    child: Container(
                      width: 24,
                      height: 24,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: latched && enabled
                            ? kTune
                            : cs.surfaceContainerHighest,
                        border: Border.all(
                          color:
                              enabled ? kTune : kTune.withValues(alpha: 0.35),
                        ),
                      ),
                      child: Icon(
                        latched ? Icons.push_pin : Icons.push_pin_outlined,
                        size: 14,
                        color: latched && enabled
                            ? kStageBg
                            : enabled
                                ? kTune
                                : kTune.withValues(alpha: 0.5),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Input level in the live card: 40 small segments, lit from the left in the
/// neon gradient.
class _LevelMeter extends StatelessWidget {
  const _LevelMeter({required this.level});
  final ValueListenable<double> level; // 0.0~1.0 선형 RMS

  static const int _segments = 40;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: level,
      builder: (context, level, _) {
        // dBFS 변환 (-60~0), 0이면 -60
        final db =
            level > 0 ? (20 * (log(level) / log(10))).clamp(-60.0, 0.0) : -60.0;
        final fraction = ((db + 60) / 60).clamp(0.0, 1.0); // 0~1
        final lit = (fraction * _segments).round();
        return Semantics(
          label: '입력 소리',
          value: '${(fraction * 100).round()}%',
          excludeSemantics: true,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              for (int i = 0; i < _segments; i++)
                Container(
                  width: 3,
                  height: 10,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(1.5),
                    // Unlit: a hollow slot (dark body, outline), lit: solid neon.
                    color: i < lit
                        ? Color.lerp(kNeonA, kNeonB, i / (_segments - 1))
                        : kTrackOff,
                    border: i < lit
                        ? null
                        : Border.all(color: kTrackEdge, width: 0.8),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// Idle hero: status eyebrow, title and hint on the left, the mic art on the
/// right. Once the mic is live it gives way to the compact [_LiveStage].
class _StageHeader extends StatelessWidget {
  const _StageHeader({required this.status, required this.again});

  final String status;

  /// A session just ended: the title asks for another take.
  final bool again;

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    const lavender = Color(0xFFC9A8FF);
    final failed = _stageFailedTitle(status);
    // At least 180 dp, taller when large text needs it. The text sits in the
    // flow (bottom-start) so it is never clipped; the art hangs off the top-right.
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 180),
      child: Stack(
        alignment: AlignmentDirectional.bottomStart,
        children: [
          Positioned(
            right: 0,
            top: 0,
            child: MockupImage(
              name: 'hero_mic.webp',
              width: 200,
              height: 170,
              fit: BoxFit.cover,
              fallback: heroFallback(),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 150, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                          color: failed != null ? cs.error : kNeonA,
                          shape: BoxShape.circle),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        status == '대기 중' ? '마이크 대기 중' : status,
                        style: tt.bodySmall?.copyWith(
                            color: failed != null ? cs.error : lavender),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Semantics(
                  header: true,
                  child: Text(
                    failed ?? (again ? '다시 불러 볼까요?' : '노래할 준비 됐나요?'),
                    style:
                        tt.headlineSmall?.copyWith(fontWeight: FontWeight.w800),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '이어폰을 연결하고 시작하세요.'
                  '${MrController.available ? '\n아래 MR 넣기로 반주를 고르세요.' : ''}',
                  style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The hero title when the last start failed (the title must not cheer "ready"
/// above an error line), else null.
String? _stageFailedTitle(String status) => switch (status) {
      '권한 필요' => '마이크 권한이 필요해요',
      '시작 못 함' => '시작하지 못했어요',
      '연결 오류' => '연결에 문제가 있어요',
      _ => null,
    };

/// The live card while the mic is live: route + latency, level meter. Pinned
/// above the scroll view so the effects and the deck stay on screen. (The
/// "마이크 사용 중" row is not in it: the card can scroll, see [_MicLivePill].)
class _LiveStage extends StatelessWidget {
  const _LiveStage({
    required this.status,
    required this.output,
    required this.latencyMs,
    required this.latency,
    required this.level,
  });

  final String status;
  final AudioOutput output;
  final int? latencyMs;
  final String? latency;
  final ValueListenable<double> level;

  IconData get _deviceIcon => switch (output) {
        AudioOutput.wired => Icons.headphones_rounded,
        AudioOutput.bluetooth => Icons.bluetooth_rounded,
        AudioOutput.speaker => Icons.speaker_rounded,
        AudioOutput.other => Icons.graphic_eq_rounded,
      };

  /// Under 60 ms is not noticed, over 120 ms is (same grading as [LatencyMemory.grade]).
  Widget _latencyPill(BuildContext context) {
    final ms = latencyMs;
    final Color fill;
    final Color? line;
    final Color text;
    if (ms == null || ms < 60) {
      fill = kFastFill;
      line = null;
      text = kTune;
    } else if (ms < 120) {
      fill = Colors.transparent;
      line = kNeutralLine;
      text = const Color(0xFFC9A8FF);
    } else {
      fill = kSlowFill;
      line = null;
      text = kPremium;
    }
    return Container(
      key: const Key('latencyPill'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: fill,
        border: line == null ? null : Border.all(color: line),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.timer_outlined, size: 14, color: text),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              latency!,
              key: const Key('latencyChip'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: text, fontSize: 12, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bigText = MediaQuery.textScalerOf(context).scale(14) > 14 * 1.2;
    return Panel(
      key: const Key('liveStage'),
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(_deviceIcon, size: 22, color: cs.onSurface),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  status,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (latency != null && !bigText) ...[
                const SizedBox(width: 8),
                _latencyPill(context),
              ],
            ],
          ),
          // Large text: the pill gets a line of its own instead of squeezing
          // the status (or overflowing the card).
          if (latency != null && bigText)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: _latencyPill(context),
              ),
            ),
          const SizedBox(height: 8),
          _LevelMeter(level: level),
        ],
      ),
    );
  }
}

/// "마이크 사용 중" row, on for the whole time the microphone is capturing
/// (App Store guideline 2.5.14: recording must be clearly indicated). It also
/// says whether anything is being saved. A fixed row above the page, outside
/// every scroll view: in the live card it scrolled off screen with the card
/// whenever the chrome could not be pinned.
/// Hands its route to [onRoute] and draws nothing. A widget of its own: to
/// read the route is to depend on it, and the screen that did would be rebuilt
/// with every dialog that opens over it.
class _RouteProbe extends StatelessWidget {
  const _RouteProbe(this.onRoute);

  final ValueChanged<ModalRoute<Object?>?> onRoute;

  @override
  Widget build(BuildContext context) {
    onRoute(ModalRoute.of(context));
    return const SizedBox.shrink();
  }
}

class _MicLivePill extends StatefulWidget {
  const _MicLivePill({required this.recording});

  final bool recording;

  /// Around the pill in its row above the page.
  static const rowPadding = EdgeInsets.fromLTRB(20, 4, 20, 2);

  /// The pill's height at [scaler]: one line, whatever the window.
  static double heightAt(TextScaler scaler) => scaler.scale(18).ceilToDouble();

  /// The height the pill's row takes from the page during a session, at the
  /// text size of [context] (it is drawn up to [kPinnedTextScaleMax]).
  static double rowHeight(BuildContext context) =>
      rowPadding.vertical +
      heightAt(MediaQuery.textScalerOf(context)
          .clamp(maxScaleFactor: kPinnedTextScaleMax));

  @override
  State<_MicLivePill> createState() => _MicLivePillState();
}

class _MicLivePillState extends State<_MicLivePill>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Reduced motion: a steady dot.
    if (MediaQuery.disableAnimationsOf(context)) {
      _pulse
        ..stop()
        ..value = 1;
    } else if (!_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rec = widget.recording;
    return Semantics(
      liveRegion: true,
      label: rec
          ? '마이크 사용 중. 녹음 중이며 이 기기에만 저장됩니다.'
          : '마이크 사용 중. 녹음 버튼을 누를 때만 저장합니다.',
      excludeSemantics: true,
      // One line that stays whole: it takes height from the page under it for
      // the whole session, so where the line is too long for the window (large
      // text, narrow window) it shrinks instead of wrapping. The height is a
      // whole number of dp either way: the page is laid out against it.
      child: Container(
        height: _MicLivePill.heightAt(MediaQuery.textScalerOf(context)),
        alignment: AlignmentDirectional.centerStart,
        child: FittedBox(
          key: const Key('micLivePill'),
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (rec)
                FadeTransition(
                  opacity: Tween<double>(begin: 0.35, end: 1).animate(_pulse),
                  child: const Icon(Icons.fiber_manual_record,
                      color: kLive, size: 6),
                )
              else
                const Icon(Icons.mic_none_rounded, color: kTune, size: 14),
              const SizedBox(width: 6),
              Text(rec ? '녹음 중' : '마이크 사용 중',
                  style: TextStyle(
                      color: rec ? kRec : kTune,
                      fontSize: 12,
                      fontWeight: FontWeight.w700)),
              const SizedBox(width: 8),
              Text(
                rec ? '이 기기에만 저장됩니다' : '녹음 버튼을 누를 때만 저장됩니다',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Stop reason of a take ended by native because the volume ran low on space (not a failure: the file is
/// complete and kept). The limit lives in native code (`RecordingFiles.STOP_FREE_BYTES`, `stopFreeBytes`).
const String _kLowSpaceReason = 'low_space';

/// What the user is told when a take was ended and saved because the space ran low.
@visibleForTesting
const String kLowSpaceMessage = '저장 공간이 부족해 여기까지 저장했어요';

/// A take cut short by a write error shorter than this is deleted, not offered.
const int _kMinKeptTakeMs = 1000;

/// What the user is told when a recording stopped on a write error, `no_space`
/// (storage full) or `error` (anything else), and nothing of it was kept.
@visibleForTesting
String recordingLostMessage(String reason) {
  final why = reason == 'no_space' ? '저장 공간이 부족하여' : '오류로';
  return '$why 녹음이 중단되었습니다. 저장된 녹음이 없습니다.';
}

/// Facts about the take that was just saved. [failure]: the native stop reason
/// when a write error cut it short (`no_space` | `error`), else null.
class _SavedTake {
  const _SavedTake(this.path, this.durationMs,
      {required this.reason, this.failure});
  final String? path;
  final int durationMs;

  /// The stop reason (`user`, `cap`, `mr_free_cap`, ...): says why a take is shorter than the singer sang.
  final String reason;
  final String? failure;

  /// Why the take ended, when it was not the singer who ended it.
  String? get why => failure == 'no_space'
      ? '저장 공간이 부족해 중단됐어요'
      : failure != null
          ? '오류로 중단됐어요'
          : switch (reason) {
              'cap' => '최대 시간에 도달해 저장했어요',
              kMrFreeCapReason => kMrFreeCapMessage,
              _kLowSpaceReason => kLowSpaceMessage,
              _ => null,
            };

  /// The free limit cut it and Premium would not have: what says so is the
  /// way to Premium.
  bool get premiumLink => reason == kMrFreeCapReason && !Premium.entitled;
}

String _clock(int ms) {
  final s = (ms / 1000).round();
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

/// "녹음 저장됨" with the way on: 공유 first, 목록 once the mic is off, and why
/// the take ended when the singer did not end it. Replaces the snackbars that
/// said so: they followed the user across screens and lay over the buttons.
/// (While that line is not whole on screen the notice above the page says it:
/// [_CutNoticeSlot].)
///
/// A take the free limit cut has the way to Premium on the line that says so:
/// the line is the link, 48 dp tall. A row of its own under it made the card
/// taller than the settings' floor ([kMinScrollArea]), and the card then
/// unpinned chrome that the plain card leaves pinned. With the link the card
/// is [kMinScrollArea] tall at 1.0x (the line on two lines at most, from
/// 320 dp of width): like the plain one it fits wherever the chrome is pinned
/// without it.
class _SavedCard extends StatelessWidget {
  const _SavedCard({
    required this.take,
    required this.running,
    required this.reasonKey,
    required this.onShare,
    required this.onOpenList,
    required this.onDismiss,
    required this.onPremium,
  });

  final _SavedTake take;
  final bool running;

  /// On the line under the title: [_CutNoticeSlot] looks for it.
  final Key reasonKey;
  final VoidCallback onShare;
  final VoidCallback onOpenList;
  final VoidCallback onDismiss;
  final VoidCallback onPremium;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final time = take.durationMs > 0 ? ' · ${_clock(take.durationMs)}' : '';
    final why = take.why;
    final link = take.premiumLink;
    // Not a live region: it is read out once, as the card comes
    // ([_HomeScreenState._announceCut]). Its own node inside the link, which
    // is read as what it does.
    final reason = Semantics(
      key: reasonKey,
      container: link,
      child: Text(why ?? '이 기기에만 저장됐어요',
          style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
    );
    return Panel(
      key: const Key('savedCard'),
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      // The link's row has the bottom padding in it, and 2 dp of the top.
      padding: link
          ? const EdgeInsets.fromLTRB(16, 2, 4, 0)
          : const EdgeInsets.fromLTRB(16, 4, 4, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.check_circle_outline_rounded,
                  color: kTune, size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                    take.failure != null ? '녹음 일부 저장됨$time' : '녹음 저장됨$time',
                    style:
                        tt.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
              ),
              if (take.path != null)
                IconButton(
                  icon: const Icon(Icons.ios_share_rounded),
                  tooltip: '공유',
                  onPressed: onShare,
                ),
              if (!running)
                IconButton(
                  icon: const Icon(Icons.queue_music_rounded),
                  tooltip: '녹음 목록',
                  onPressed: onOpenList,
                ),
              IconButton(
                icon: const Icon(Icons.close_rounded),
                tooltip: '닫기',
                onPressed: onDismiss,
              ),
            ],
          ),
          if (!link)
            Padding(padding: const EdgeInsets.only(right: 12), child: reason)
          else
            Semantics(
              container: true,
              button: true,
              label: '프리미엄으로 더 길게 녹음하기',
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  key: const Key('savedPremiumLink'),
                  onTap: onPremium,
                  borderRadius: BorderRadius.circular(12),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 48),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(0, 8, 8, 8),
                      child: Row(
                        children: [
                          Expanded(child: reason),
                          const SizedBox(width: 4),
                          const ExcludeSemantics(
                            child: Icon(Icons.workspace_premium_outlined,
                                color: kPremium, size: 18),
                          ),
                          const ExcludeSemantics(
                            child: Icon(Icons.chevron_right_rounded,
                                color: kPremium, size: 18),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Why the saved take was cut, on a row of its own above the page, outside
/// every scroll view like the row of [_MicLivePill] over it. It is there while
/// the line of the take's card that says so is not whole on screen
/// ([_CutNoticeSlot]): the card comes cut in a short window, or the page is
/// scrolled away from it. Being a row of the layout it lies over nothing, goes
/// nowhere with a route pushed over the screen and is placed again with every
/// layout.
///
/// It may stay a little over a line that is whole: the line is judged where it
/// would be without the captions the row takes, or the row would take itself
/// away and come back. That is the hysteresis, and it is bounded: in a session
/// (the captions stay as they are, [_CutRow.held]) the row goes once the line
/// is whole under it by the row's own height.
///
/// One line that stays whole, drawn like the pill up to [kPinnedTextScaleMax]:
/// it takes its height from the page under it, so where the line is too long
/// for the window it shrinks instead of wrapping. A tap goes where the line
/// of the card would: [premium], to Premium, else to the card.
class _CutNotice extends StatelessWidget {
  const _CutNotice(
      {required this.why, required this.premium, required this.onTap});

  final String why;
  final bool premium;
  final VoidCallback onTap;

  /// Around the line in its row.
  static const rowPadding = EdgeInsets.fromLTRB(20, 3, 12, 3);

  /// The height the row takes from the page while it is there, at the text
  /// size of [context]: the deck keeps its captions clear of it then
  /// ([_ControlDeck]).
  static double rowHeight(BuildContext context) =>
      rowPadding.vertical +
      _MicLivePill.heightAt(MediaQuery.textScalerOf(context)
          .clamp(maxScaleFactor: kPinnedTextScaleMax));

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: kPinnedTextScaleMax,
      child: Builder(
        builder: (context) => Semantics(
          container: true,
          button: true,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: const Key('savedCutNotice'),
              onTap: onTap,
              child: Padding(
                padding: rowPadding,
                child: SizedBox(
                  height:
                      _MicLivePill.heightAt(MediaQuery.textScalerOf(context)),
                  child: Row(
                    children: [
                      const ExcludeSemantics(
                        child: Icon(Icons.info_outline_rounded,
                            color: kPremium, size: 14),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: AlignmentDirectional.centerStart,
                          child: Text(why,
                              maxLines: 1,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: cs.onSurface)),
                        ),
                      ),
                      const SizedBox(width: 4),
                      ExcludeSemantics(
                        child: Icon(
                            premium
                                ? Icons.workspace_premium_outlined
                                : Icons.chevron_right_rounded,
                            color: kPremium,
                            size: 18),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 볼륨 and 에코 while singing, pinned above the deck so they never scroll
/// off. Shares state with the cards' sliders (which hide while running).
class _PinnedMix extends StatelessWidget {
  const _PinnedMix({
    required this.volume,
    required this.echo,
    required this.capNote,
    required this.stacked,
    required this.onVolume,
    required this.onEcho,
    required this.onChangeEnd,
  });

  final double volume;
  final double echo;
  final String? capNote;

  /// One slider per row (large text) instead of two side by side.
  final bool stacked;
  final ValueChanged<double> onVolume;
  final ValueChanged<double> onEcho;
  final VoidCallback onChangeEnd;

  /// One label + slider + value row; the same fixed label and value columns in
  /// both rows keep the two tracks the same length.
  Widget _mini(BuildContext context, String label, double value, double max,
      ValueChanged<double> onChanged) {
    final tt = Theme.of(context).textTheme;
    return Row(
      children: [
        SizedBox(
          width: scaledWidth(context, 30),
          child: Text(label, style: tt.labelLarge, maxLines: 1),
        ),
        Expanded(
          child: Semantics(
            label: label,
            value: '${(value * 100).round()}%',
            child: SizedBox(
              height: 48,
              child: Slider(
                value: value,
                max: max,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                onChanged: onChanged,
                onChangeEnd: (_) => onChangeEnd(),
              ),
            ),
          ),
        ),
        SizedBox(
          width: scaledWidth(context, 40),
          child: Text('${(value * 100).round()}%',
              textAlign: TextAlign.end,
              maxLines: 1,
              style: tt.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700, color: const Color(0xFFC9A8FF))),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: const Key('pinnedMix'),
      color: Colors.transparent,
      padding: const EdgeInsets.only(top: 0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Large text: one row per slider; side by side would leave tracks of a few dp.
          if (stacked) ...[
            _mini(context, '볼륨', volume, 1.0, onVolume),
            _mini(context, '에코', echo, 0.8, onEcho),
          ] else
            SizedBox(
              height: 48,
              child: Row(
                children: [
                  Expanded(child: _mini(context, '볼륨', volume, 1.0, onVolume)),
                  const SizedBox(width: 12),
                  Expanded(child: _mini(context, '에코', echo, 0.8, onEcho)),
                ],
              ),
            ),
          if (capNote != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(capNote!,
                  key: const Key('speakerCapNote'),
                  textAlign: TextAlign.center,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: cs.onSurfaceVariant)),
            ),
        ],
      ),
    );
  }
}

/// Shown after the user stops a session with enough singing to score.
class PitchScoreSheet extends StatelessWidget {
  const PitchScoreSheet({
    super.key,
    required this.score,
    required this.best,
    required this.isNewBest,
  });

  final PitchScore score;

  /// Best total including this session.
  final int? best;
  final bool isNewBest;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tt = theme.textTheme;
    final secs = score.voicedSeconds.round();
    Widget row(String label, String value) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(child: Text(label)),
              const SizedBox(width: 12),
              Flexible(
                  child: Text(value,
                      textAlign: TextAlign.end, style: tt.titleMedium)),
            ],
          ),
        );
    Widget bar(String label, int value, Color color) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(label),
                  Text('$value', style: tt.titleMedium),
                ],
              ),
              const SizedBox(height: 6),
              OutlinedTrack(
                child: LinearProgressIndicator(
                  value: (value / 100).clamp(0.0, 1.0),
                  minHeight: 8,
                  borderRadius: BorderRadius.circular(4),
                  color: color,
                  backgroundColor: kTrackOff,
                ),
              ),
            ],
          ),
        );
    final sheet = SingleChildScrollView(
      key: const Key('pitchScoreSheet'),
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text('이번 노래 점수',
                      style:
                          tt.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
                ),
              ),
              const SheetCloseButton(),
            ],
          ),
          const SizedBox(height: 12),
          Center(
            child: SizedBox.square(
              dimension: 200,
              child: CustomPaint(
                painter: _ScoreRingPainter(score.total / 100),
                // Scales down instead of overflowing the ring ("100" at large text).
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(28),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          Text('${score.total}',
                              key: const Key('pitchScoreTotal'),
                              style: tt.displayLarge
                                  ?.copyWith(fontWeight: FontWeight.w800)),
                          Text('점', style: tt.titleMedium),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          if (isNewBest)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.emoji_events_outlined,
                    color: kPremium, size: 20),
                const SizedBox(width: 6),
                Text('최고 기록이에요!',
                    key: const Key('pitchScoreNewBest'),
                    style: const TextStyle(
                        color: kPremium, fontWeight: FontWeight.w700)),
              ],
            )
          else if (best != null)
            Text('최고 점수 $best',
                textAlign: TextAlign.center, style: tt.bodyMedium),
          const SizedBox(height: 12),
          bar('음정', score.accuracy, kNeonA),
          bar('안정감', score.steadiness, kTune),
          const Divider(height: 24),
          row('음역', '${score.low.display} ~ ${score.high.display}'),
          row('노래한 시간', '${secs ~/ 60}분 ${secs % 60}초'),
          const SizedBox(height: 12),
          GradientButton(
            label: '확인',
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
    // A new best is celebrated once; with reduced motion the text line is all there is.
    if (!isNewBest || MediaQuery.disableAnimationsOf(context)) return sheet;
    return Stack(children: [
      sheet,
      const Positioned.fill(
        child: IgnorePointer(
          child:
              ExcludeSemantics(child: PitchConfetti(key: Key('pitchConfetti'))),
        ),
      ),
    ]);
  }
}

/// 300-degree score ring (60-degree gap at the bottom) with a neon sweep.
class _ScoreRingPainter extends CustomPainter {
  const _ScoreRingPainter(this.fraction);

  final double fraction;

  static const _start = pi * 2 / 3; // 120 degrees
  static const _span = pi * 5 / 3; // 300 degrees

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 10.0;
    final rect = Offset.zero & size;
    final arc = rect.deflate(stroke / 2);
    // Outline first, then the dark body 2 dp narrower on top.
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = kTrackEdge;
    canvas.drawArc(arc, _start, _span, false, track);
    canvas.drawArc(
        arc,
        _start,
        _span,
        false,
        track
          ..strokeWidth = stroke - 2
          ..color = kTrackOff);
    final sweep = _span * fraction.clamp(0.0, 1.0);
    if (sweep <= 0) return;
    final fill = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..shader = const SweepGradient(
        startAngle: 0,
        endAngle: _span,
        colors: kNeonGradient,
        transform: GradientRotation(_start),
      ).createShader(rect);
    canvas.drawArc(arc, _start, sweep, false, fill);
  }

  @override
  bool shouldRepaint(_ScoreRingPainter old) => old.fraction != fraction;
}

/// Opacity of a confetti piece at [progress] 0..1 of the burst: full for the
/// first 65%, then fading out.
@visibleForTesting
double confettiAlpha(double progress) =>
    progress <= 0.65 ? 1.0 : ((1 - progress) / 0.35).clamp(0.0, 1.0);

/// One burst of confetti over the score sheet (about 2.2 s, then nothing is
/// drawn). Pieces fly up from behind the score and fall with gravity.
class PitchConfetti extends StatefulWidget {
  const PitchConfetti({super.key});

  @override
  State<PitchConfetti> createState() => _PitchConfettiState();
}

class _PitchConfettiState extends State<PitchConfetti>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2200),
  )..forward();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return RepaintBoundary(
      child: CustomPaint(
        painter: ConfettiPainter(
          _c,
          [cs.primary, kTune, cs.tertiary, _kConfettiGold, kRec],
        ),
      ),
    );
  }
}

const _kConfettiGold = Color(0xFFFFC857);

@visibleForTesting
class ConfettiPainter extends CustomPainter {
  ConfettiPainter(this.t, this.colors) : super(repaint: t);

  final Animation<double> t;
  final List<Color> colors;

  // Fixed seed: the same burst every time. angle: radians (up and out),
  // speed: share of the sheet width per second, spin: turns per second.
  static final List<({double angle, double speed, double spin, double size})>
      _pieces = () {
    final r = Random(109);
    return List.generate(
      36,
      (_) => (
        angle: -pi * (0.12 + 0.76 * r.nextDouble()),
        speed: 0.5 + 0.9 * r.nextDouble(),
        spin: -2 + 4 * r.nextDouble(),
        size: 5 + 5 * r.nextDouble(),
      ),
    );
  }();

  @override
  void paint(Canvas canvas, Size size) {
    final p = t.value;
    if (p >= 1) return;
    final s = p * 2.2;
    final alpha = confettiAlpha(p);
    final ox = size.width / 2, oy = size.height * 0.28;
    final paint = Paint();
    for (var i = 0; i < _pieces.length; i++) {
      final c = _pieces[i];
      final x = ox + cos(c.angle) * c.speed * size.width * 0.5 * s;
      final y = oy +
          sin(c.angle) * c.speed * size.height * 0.5 * s +
          0.5 * size.height * 1.1 * s * s;
      paint.color = colors[i % colors.length].withValues(alpha: alpha);
      canvas
        ..save()
        ..translate(x, y)
        ..rotate(c.spin * s * 2 * pi)
        ..drawRect(
            Rect.fromCenter(
                center: Offset.zero, width: c.size, height: c.size * 0.55),
            paint)
        ..restore();
    }
  }

  // A fresh list of the same colours is the same burst: compare by value, or every build repaints.
  @override
  bool shouldRepaint(ConfettiPainter old) =>
      old.t != t || !listEquals(old.colors, colors);
}
