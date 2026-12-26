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
import 'notice.dart';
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
// Bluetooth: hear the echo and reverb without the late dry voice. Off until
// asked for, and not part of the advanced reset.
const String _kBtMonitorKey = 'btMonitor';
// The longest delay the echo-only monitor works with (echo_monitor.h clamps to
// it); a measurement can come out longer, up to 600 ms.
const double _kBtMonitorMaxDelayMs = 500;
const String _kBtDelayNotHeard =
    '소리를 잘 못 들었어요. 볼륨을 조금 올리고 폰을 스피커 가까이 두세요. 이어폰은 한쪽을 폰 마이크에 대 주세요';
const String _kBtDelayOtherAudio = '다른 앱의 음악을 잠깐 멈추고 다시 해 주세요';
const String _kBtDelayInterrupted = '소리가 잠깐 끊겼어요. 다시 맞춰 주세요';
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
  // Where that notice is drawn ([_CutRow]).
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
  bool _btMonitor = false; // the user's switch, see [_btEngaged]
  bool _btMonitorSupported = false; // what the platform says it can do
  BtMonitorState _btState = BtMonitorState.off; // what it says it is doing
  bool _capAtStart = false; // Start's cap until the running state is read
  bool? _btDelayMeasured; // RouteInfo.btDelayMeasured of the current output
  bool _btDelayBusy = false; // a measurement has not answered yet
  String? _btDelayFail; // why the last one heard nothing
  int _btDelayEpoch = 0; // see [_dropBtDelayFail]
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
    RewardedUnlock.available.addListener(_onAdOffer);
    _loadPrefs();
    FileEcho.instance.supported.then((v) {
      if (mounted && v) setState(() => _fileEchoSupported = true);
    });
    _latency.load().then((_) {
      if (mounted) setState(() {});
    });
    _mr.onMessage = (m) {
      if (!mounted) return;
      showNotice(
          ScaffoldMessenger.of(context),
          Notice.message,
          // Read when the bar is built: what it says to wait for may be over.
          Builder(builder: (_) => Text(_mr.stillTrue(m) ? m : kMrListed)));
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
              if (saved != null) _saved = saved;
            });
            _announceCut(saved);
          } else if (type == 'route') {
            final info = RouteInfo.fromMap(event);
            // The platform also sends this when only btMonitorState changes,
            // or nothing Dart holds. Same route and streams then: a failed
            // measurement keeps its line and the latency is not read again.
            // (The latency may move along with a change of state.)
            final sameRoute = info.output == _output &&
                info.speakerAec == _speakerAec &&
                info.btDelayMeasured == _btDelayMeasured &&
                (info.latencyMs == _latencyMs ||
                    (info.btMonitorState ?? BtMonitorState.off) != _btState);
            if (sameRoute) {
              _applyRoute(info);
            } else {
              _routeEvents++;
              _dropBtDelayFail();
              _applyRoute(info);
              _refreshRouteAfterSwitch();
              // The streams reopen after the event: only a read taken once they
              // have settled is worth remembering (see _refreshRoute).
              if (_running) _scheduleLatencySample();
            }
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
              _dropReoffer();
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
                btMonitor: _btMonitorParam(session?.output ?? _output),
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
    if (Premium.entitled) _dropReoffer();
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
    _whenSeen(_sayLapsed);
  }

  void _sayLapsed() {
    if (!mounted) return;
    showNotice(
      ScaffoldMessenger.of(context),
      Notice.lapse,
      const Text('체험이 끝나 기본 스타일로 돌아왔어요'),
      action: SnackBarAction(
        label: '프리미엄',
        onPressed: () => _openPremium('trial_end'),
      ),
      valid: () => !Premium.entitled,
    );
  }

  /// A notice's action, on whatever page is in front by then: from Home's own
  /// context the sheet opens only while Home is the current route.
  void _openPremium(String feature) {
    if (mounted) {
      showPremiumSheet(Navigator.of(context).context, feature: feature);
    }
  }

  /// Completes once what a user stop put up (interstitial, score sheet) is
  /// gone; null when nothing of it is pending.
  Future<void>? _afterStop;

  /// Runs [say] now, or after [_afterStop]: a notice put up under the
  /// interstitial spends its time where it cannot be seen. (The ad is not a
  /// route: [showNotice] cannot hold the notice for it, as it does for a sheet.)
  void _whenSeen(VoidCallback say) {
    final after = _afterStop;
    if (after == null) return say();
    after.then((_) {
      if (mounted) say();
    });
  }

  void _onAdOffer() {
    if (!RewardedUnlock.available.value) _dropReoffer();
  }

  // The ad offer of [_sessionEnded].
  VoidCallback? _takeBackReoffer;

  // Takes the offer back, on screen or waiting: a session starts, the user has
  // the features, or there is no ad to watch.
  void _dropReoffer() {
    _takeBackReoffer?.call();
    _takeBackReoffer = null;
  }

  // The Premium sheet was closed mid-song without a trial: the session is over, offer the ad once more.
  void _sessionEnded({bool lapsed = false}) {
    if (_running)
      return; // another session started: the offer waits for its end
    final again = takeTrialReoffer();
    if (!again || lapsed || !mounted) return;
    _takeBackReoffer = showNotice(
      ScaffoldMessenger.of(context),
      Notice.choice,
      const Text('프리미엄을 15분 써 볼 수 있어요'),
      action: SnackBarAction(
        label: '광고 보기',
        onPressed: () => _openPremium('trial_reoffer'),
      ),
      // [_busy]: a Start still under way has pressed past the take-back.
      valid: () =>
          !_running &&
          !_busy &&
          Ads.enabled &&
          !Premium.entitled &&
          RewardedUnlock.available.value,
      // Never shown: the next session end offers it, unless the user got the
      // features meanwhile.
      unshown: () {
        if (!Premium.entitled) giveBackTrialReoffer();
      },
    );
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
    RewardedUnlock.available.removeListener(_onAdOffer);
    _cancelLatencySample();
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
    final wasCapped = _capFeedback;
    final wasSpeakerAec = _speakerAec;
    _mr.onRoute(info.output);
    setState(() {
      _output = info.output;
      _latencyMs = info.latencyMs;
      _speakerAec = info.speakerAec;
      _btMonitorSupported = info.btMonitorSupported;
      _btDelayMeasured = info.btDelayMeasured;
      _btState = info.btMonitorState ?? BtMonitorState.off;
      // A session: this was read from the running engine.
      if (_session != null) _capAtStart = false;
      if (_running) _status = _runningStatus();
    });
    if (info.speakerAec != wasSpeakerAec || _capFeedback != wasCapped) {
      _sendFeedback();
    }
  }

  // The one place route advice is given while singing (no snackbars).
  String? get _routeTip => switch (_output) {
        AudioOutput.speaker => '이어폰을 연결하면 하울링 없이 더 크게 들을 수 있어요',
        AudioOutput.bluetooth => '블루투스 때문에 소리가 늦게 들려요. 유선 이어폰은 지연이 더 짧아요',
        _ => null,
      };

  // Capped whenever the sound comes out of the phone speaker, whether or not
  // speaker mode (AEC) is on: the loop gain is what howls.
  bool get _onSpeaker => _output == AudioOutput.speaker;

  // Echo only is engaged, as the platform says: the switch and the route alone
  // do not tell. The Bluetooth output may be a loudspeaker, and nothing tells:
  // it is capped like the phone's own, also while the correction is missing and
  // may come back any moment. Only what is sent is capped, the stored value is
  // left alone.
  bool get _btEngaged =>
      _btState == BtMonitorState.on ||
      _btState == BtMonitorState.tuned ||
      _btState == BtMonitorState.missing;
  bool get _capFeedback => _onSpeaker || _btEngaged || _capAtStart;

  // The switch's analytics value: null where it was not on offer.
  bool? _btMonitorParam(AudioOutput output) =>
      output == AudioOutput.bluetooth && _btMonitorSupported ? _btMonitor : null;

  Future<void> _sendFeedback() =>
      _engine.setEchoFeedback(effectiveFeedback(_echoFeedback, _capFeedback));

  // A failed measurement is about the route and session it ran in. Called where
  // either ends; a result still on its way says nothing afterwards.
  void _dropBtDelayFail() {
    _btDelayFail = null;
    _btDelayEpoch++;
  }

  // The button only: the chirps are audible, so never on its own. The platform
  // refuses or cancels by itself; only "heard nothing" and "chirps lost" are
  // worth a line.
  Future<void> _measureBtDelay() async {
    if (_btDelayBusy) return;
    final epoch = _btDelayEpoch;
    setState(() {
      _btDelayBusy = true;
      _btDelayFail = null;
    });
    final r = await _engine.measureBtDelay();
    Analytics.btDelayMeasure(r.reason,
        measuredMs: r.measuredMs, extraMs: r.extraMs);
    if (!mounted) return;
    setState(() {
      _btDelayBusy = false;
      if (epoch != _btDelayEpoch) return;
      if (r.reason == 'notHeard') {
        _btDelayFail = r.otherAudio ? _kBtDelayOtherAudio : _kBtDelayNotHeard;
      } else if (r.reason == 'interrupted') {
        _btDelayFail = _kBtDelayInterrupted;
      }
    });
  }

  // Under the switch: where the measurement of this Bluetooth output stands.
  Widget _btDelayStatus(BuildContext context) {
    final theme = Theme.of(context);
    final measured = _btDelayMeasured ?? false;
    final blocked = _recording || _mr.state == MrPlayState.playing;
    final String text;
    if (blocked) {
      text = '녹음이나 반주를 멈춘 뒤 맞출 수 있어요';
    } else if (_btDelayBusy) {
      text = '삐 소리로 맞추는 중이에요. 잠깐 조용히 해 주세요';
    } else if (_btDelayFail != null) {
      text = _btDelayFail!;
    } else if (!measured) {
      text = '이 기기에 맞추면 에코 박자가 더 정확해져요';
    } else if ((_latencyMs ?? 0) > _kBtMonitorMaxDelayMs) {
      text = '이 기기의 소리 지연을 쟀어요. 지연이 0.5초를 넘어서 에코 박자는 0.5초까지만 맞춰요';
    } else {
      text = '이 기기에 맞췄어요';
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          liveRegion: true,
          child: Text(text,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        ),
        TextButton(
          key: const Key('btDelayButton'),
          onPressed: blocked || _btDelayBusy ? null : _measureBtDelay,
          child: Text(
              measured || _btDelayFail != null ? '다시 맞추기' : '소리 박자 맞추기'),
        ),
      ],
    );
  }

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
      // A measured Bluetooth delay belongs to that one device, the memory to
      // every Bluetooth output: not kept for the next start.
      if (sample != null &&
          _routeEvents == asked &&
          info.btDelayMeasured != true) {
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
          estimated: info?.latencyEstimated ?? false,
          outMs: info?.outLatencyMs,
          btMonitor: _btMonitorParam(_output),
          btDelayMeasured: info?.btDelayMeasured ?? false,
          btState: info?.btMonitorState,
          btMisses: info?.btMonitorMisses,
          btProbe: info?.btMonitorProbe);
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
      _btMonitor = p.getBool(_kBtMonitorKey) ?? false;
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
    await p.setBool(_kBtMonitorKey, _btMonitor);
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
      _capFeedback &&
      (_echoFeedback * 100).round() > (kSpeakerMaxFeedback * 100).round();

  bool _isPresetActive(_Preset p) =>
      _echoDelayMs == p.delayMs &&
      _echoFeedback == p.feedback &&
      _reverbMix == p.reverb &&
      _echoTone == p.tone;

  // The undo bar of the last reset. Any advanced control touched after the reset makes it stale: the undo
  // would overwrite the new value with the one from before the reset.
  VoidCallback? _takeBackResetUndo;

  void _dropResetUndo() {
    _takeBackResetUndo?.call();
    _takeBackResetUndo = null;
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
    _takeBackResetUndo = showNotice(
      ScaffoldMessenger.of(context),
      Notice.undo,
      const Text('고급 설정을 기본값으로 되돌렸어요'),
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
    );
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
        showNotice(ScaffoldMessenger.of(context), Notice.message,
            const Text('공유할 수 없습니다.'));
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
  /// for it, so its end is told in a snackbar.
  void _recordingLost(String reason, String? path) {
    if (path != null) {
      File(path).delete().catchError((Object e) {
        debugPrint('partial take not deleted: $e');
        return File(path);
      });
    }
    _whenSeen(() => showNotice(
          ScaffoldMessenger.of(context),
          Notice.lostTake,
          Text(recordingLostMessage(reason)),
        ));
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
    try {
      if (_recording) {
        _haptic();
        if (!_mrCapStop) _userStopPending = true;
        try {
          await _engine.stopRecording();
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
        showNotice(
          ScaffoldMessenger.of(context),
          Notice.recordFailed,
          Text(result == RecordStart.diskFull
              ? '저장 공간이 부족하여 녹음을 시작할 수 없습니다.'
              : '녹음을 시작하지 못했습니다. 다시 시도해 주세요.'),
        );
      }
    } catch (e) {
      debugPrint('recording toggle failed: $e');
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
    _dropBtDelayFail();
    _btState = BtMonitorState.off; // the next session reports its own
    _capAtStart = false;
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
    setState(() => _busy = true);
    // Start reached the engine: a later throw is not a start failure.
    bool engineStarted = false;
    final stopping = _running;
    try {
      if (stopping) {
        // Before the engine stops: the take it cuts can be reported meanwhile.
        final stopped = Completer<void>();
        _afterStop = stopped.future;
        void release() {
          if (identical(_afterStop, stopped.future)) _afterStop = null;
          stopped.complete();
        }

        try {
          await _engine.stop();
        } catch (_) {
          release();
          rethrow;
        }
        var lapsed = false;
        void over() {
          release();
          // Queued here, after what came in during the stop and the sheet: a
          // take lost by then is up already, and these wait for it.
          stopped.future.then((_) {
            if (lapsed) _sayLapsed();
            _sessionEnded(lapsed: lapsed);
          });
        }

        // [over] owes a call whatever throws from here: [_afterStop] would stay
        // pending for ever.
        var handedOn = false;
        try {
          _cancelLatencySample();
          WakelockPlus.disable();
          // The MR's bleed into the mic can steer the detector: no score then.
          final pitchScore = _mr.speakerTainted ? null : _pitchScorer.result();
          _resetLiveState();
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
          if (lapsed) _savePrefs();
          final session = _session;
          _session = null;
          final played = session?.elapsed(sessionClock());
          Analytics.echoStop(
            'user',
            played,
            session?.output ?? _output,
            session?.speakerAec ?? false,
            freqShift: _freqShiftEnabled,
            btMonitor: _btMonitorParam(session?.output ?? _output),
          );
          if (played != null) {
            _afterUserStop(played, pitchScore).whenComplete(over);
            handedOn = true;
          }
        } finally {
          if (!handedOn) over();
        }
      } else {
        _dropReoffer();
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
            showNotice(
              ScaffoldMessenger.of(context),
              Notice.choice,
              const Text('설정에서 마이크 권한을 허용해 주세요'),
              action: const SnackBarAction(
                  label: '설정 열기', onPressed: openAppSettings),
              valid: () => !_running,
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
        // The mode is live from the first block and its state is read only
        // after the start: capped until that read says otherwise.
        _capAtStart = _btMonitor &&
            _btMonitorSupported &&
            _output == AudioOutput.bluetooth;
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
        await _engine.setBtMonitor(_btMonitor);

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
      if (_running) takeTrialReoffer();
      // The stop went through, so no start failed: the page says 정지됨 already.
      if (stopping && !_running) return;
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
        // A start that did not happen: what [_onPremiumChanged] left alone
        // while busy is settled here.
        var lapsed = false;
        setState(() {
          _busy = false;
          if (!_running) _capAtStart = false; // no session to cap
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
                  child: _MicLivePill(
                      recording: _recording, cut: _saved?.shortWhy),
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
                        if (_running &&
                            _output == AudioOutput.bluetooth &&
                            _btMonitorSupported)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                            child: SwitchListTile(
                              key: const Key('btMonitorSwitch'),
                              title: const Text('목소리 울림만 듣기'),
                              // Echo and reverb only is promised in `on` alone.
                              subtitle: Text(!_btMonitor
                                  ? '늦게 들리는 내 목소리를 빼고 에코와 리버브만 들려줘요'
                                  : switch (_btState) {
                                      BtMonitorState.on =>
                                        '에코와 리버브만 들려요. 녹음에는 목소리도 들어가요. 원음에서는 목소리가 그대로 들려요',
                                      BtMonitorState.held => '녹음이 끝나면 적용돼요',
                                      BtMonitorState.tuned =>
                                        '오토튠 중에는 내 목소리도 같이 들려요',
                                      BtMonitorState.missing ||
                                      BtMonitorState.off =>
                                        '지금은 원래 목소리도 같이 들려요',
                                    }),
                              value: _btMonitor,
                              // A take begun without it is recorded from what
                              // is played: not on until that take ends.
                              onChanged: _recording && !_btMonitor
                                  ? null
                                  : (v) {
                                      setState(() => _btMonitor = v);
                                      // The cap follows the state the
                                      // platform then reports.
                                      _engine.setBtMonitor(v);
                                      _savePrefs();
                                    },
                              contentPadding: EdgeInsets.zero,
                              dense: true,
                            ),
                          ),
                        // Not in `missing`: the chirps would be missed too.
                        if (_running &&
                            _btEngaged &&
                            _btState != BtMonitorState.missing &&
                            _btDelayMeasured != null)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                            // MR play and pause rebuild only the controller's
                            // listeners.
                            child: ListenableBuilder(
                              listenable: _mr,
                              builder: (context, _) => _btDelayStatus(context),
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
                    why: why,
                    pageScroll: _pageScroll,
                    row: _cutRow,
                    // Only where Stop stays whole under the row, with the
                    // captions gone: smaller windows do without the row.
                    room: liveViewport - _CutNotice.rowHeight(context) >=
                        _ControlDeck.stopFloor,
                    notice: why == null
                        ? const SizedBox.shrink()
                        : _CutNotice(
                            row: _cutRow,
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
                                    onDismiss: () =>
                                        setState(() => _saved = null),
                                    onPremium: () =>
                                        requirePremium(context, 'mr_rec'),
                                  )),
                            // The plan draws what is above the buttons. The
                            // buttons themselves are drawn one way whatever the
                            // state ([_ControlDeck]), and the captions under
                            // them are chosen by the window, the inset and the
                            // text scale alone, so the buttons move only when
                            // one of those changes: not as a cut card comes or
                            // goes, a take begins or ends, a notice comes, or
                            // the session starts or stops.
                            deck: KeyedSubtree(
                              key: const Key('controlDeck'),
                              child: _ControlDeck(
                                header: _running
                                    ? plan.scaled(_PinnedMix(
                                        volume: _masterVolume,
                                        echo: _echoFeedback,
                                        capNote: _capActive
                                            ? '${_onSpeaker ? '스피커에서는' : '울림만 듣기에서는'} 에코 반복이 최대 ${(kSpeakerMaxFeedback * 100).round()}%예요'
                                            : null,
                                        stacked: plan.stacked,
                                        onVolume: _onVolume,
                                        onEcho: _onEchoFeedback,
                                        onChangeEnd: () => _savePrefs(),
                                      ))
                                    : null,
                                viewport: liveViewport,
                                row: _cutRow,
                                cutNotice: why == null
                                    ? null
                                    : _CutNotice(
                                        row: _cutRow,
                                        why: why,
                                        short: _saved!.shortWhy,
                                        premium: _saved!.premiumLink,
                                        onTap: _onCutNotice),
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
                                onTunePressed: (down) =>
                                    _setTune(pressed: down),
                                onTuneLatchChanged: (on) =>
                                    _setTune(latched: on),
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
/// comes or goes. Whether the line is cut is read where it really is once a
/// frame is done (layout may not read what is below it), and the notice comes
/// in the frame after: as a card comes, as the window or the text changes, as
/// the page scrolls ([pageScroll]: a scroll lays nothing out by itself). Row or
/// captions ([_CutRow]) is decided in layout, from what the captions of that
/// same layout leave: a resized window never draws a row where the last one
/// had room for it. Chrome that is pinned has the card whole on screen, so only
/// a page that scrolls ever gives up the row.
///
/// There is no row ([room] false) where Stop would not be whole under it even
/// with the captions gone, and none where the captions as drawn leave it no
/// height ([_CutRow.rowFits]): the notice is then drawn over the captions, in
/// the deck. A window too small to have captions says why on the card, if it
/// can, and aloud.
class _CutNoticeSlot extends MultiChildRenderObjectWidget {
  _CutNoticeSlot({
    super.key,
    required this.line,
    required this.why,
    required this.pageScroll,
    required this.row,
    required this.room,
    required Widget notice,
    required Widget page,
  }) : super(children: [notice, page]);

  final GlobalKey? line;

  /// What the notice says.
  final String? why;
  final ScrollController pageScroll;
  final _CutRow row;
  final bool room;

  @override
  MultiChildRenderObjectElement createElement() => _CutNoticeSlotElement(this);

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderCutNoticeSlot(line, pageScroll, row, room)..why = why;

  @override
  void updateRenderObject(
          BuildContext context, _RenderCutNoticeSlot renderObject) =>
      renderObject
        ..line = line
        ..why = why
        ..pageScroll = pageScroll
        ..room = room;
}

/// Where the notice of a cut take is drawn ([_RenderCutNoticeSlot] decides,
/// [_ControlDeck] listens): on a row of its own above the page, in the box of
/// the deck's captions, or nowhere.
enum _CutPlace { none, row, deck }

/// How long after it comes, or changes its words or its place, the notice of a
/// cut take swallows presses: it comes by itself next to Stop, and a press
/// aimed at a button must not land on it.
const Duration _kNoticeHold = Duration(milliseconds: 600);

/// The place of the notice of a cut take, and what the deck's captions
/// ([_RenderCaptionFit]) publish in layout for that choice. It is a function
/// of the cut line and of the captions as drawn, which are a function of the
/// window, the inset and the text scale: no take, tap or notice moves a
/// button. Listeners hear of a new place during layout: they may repaint, not
/// rebuild.
class _CutRow extends ChangeNotifier {
  /// The captions as drawn leave the row its height with Stop whole.
  bool rowFits = false;

  /// The height of the captions as drawn.
  double captionBox = 0;

  /// The notice is drawn twice, in the row and over the captions: only the one
  /// in [place] may take the keyboard's focus.
  final rowFocus = _noticeFocus(), deckFocus = _noticeFocus();

  static FocusNode _noticeFocus() => FocusNode(
      canRequestFocus: false,
      skipTraversal: true,
      descendantsAreFocusable: false);

  _CutPlace get place => _place;
  _CutPlace _place = _CutPlace.none;
  set place(_CutPlace value) {
    if (value == _place) return;
    _place = value;
    rowFocus.descendantsAreFocusable = value == _CutPlace.row;
    deckFocus.descendantsAreFocusable = value == _CutPlace.deck;
    if (value != _CutPlace.none) holdPresses();
    notifyListeners();
  }

  Timer? _hold;
  bool get holdsPresses => _hold?.isActive ?? false;
  void holdPresses() {
    _hold?.cancel();
    _hold = Timer(_kNoticeHold, () {});
  }

  @override
  void dispose() {
    _hold?.cancel();
    rowFocus.dispose();
    deckFocus.dispose();
    super.dispose();
  }
}

/// Repaints as the notice changes place.
mixin _CutPlaced on RenderBox {
  _CutRow get cutRow;

  bool get noticeInDeck => cutRow.place == _CutPlace.deck;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    cutRow.addListener(_placed);
  }

  @override
  void detach() {
    cutRow.removeListener(_placed);
    super.detach();
  }

  void _placed() {
    markNeedsPaint();
    markNeedsSemanticsUpdate();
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
    // No line, no notice, in this very frame: and a later card's line is read
    // anew, so its notice is never drawn where the last one was.
    if (value == null) _cut = false;
    markNeedsLayout();
  }

  String? _why;
  set why(String? value) {
    if (value == _why) return;
    _why = value;
    if (value != null) _row.holdPresses();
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

  /// Whether the line of the card was not whole when last read.
  bool _cut = false;

  _CutPlace get _place => !_cut
      ? _CutPlace.none
      : _room && _row.rowFits
          ? _CutPlace.row
          : _row.captionBox > 0
              ? _CutPlace.deck
              : _CutPlace.none;

  /// Whether the last layout gave the notice its row.
  bool get shown => _row.place == _CutPlace.row;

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
    if (_line == null || _checking) return;
    _checking = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _checking = false;
      if (attached) _check();
    });
  }

  void _check() {
    final line = _lineIn(lastChild!);
    var cut = false;
    if (line != null) {
      // In this box, where the page's bottom is this box's whether the row is
      // there or not: the row is taken from the top and moves nothing under
      // it, and the captions are the same either way.
      final top = line.localToGlobal(Offset.zero, ancestor: this).dy;
      cut = top < -precisionErrorTolerance ||
          top + line.size.height > size.height + precisionErrorTolerance;
    }
    if (cut == _cut && _place == _row.place) return;
    _cut = cut;
    markNeedsLayout();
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
    // The captions are laid out with the page, and say whether the row fits:
    // where that changes the place, the page is laid out again under it.
    var place = _place;
    page.layout(under(place == _CutPlace.row), parentUsesSize: true);
    if (_place != place) {
      place = _place;
      page.layout(under(place == _CutPlace.row), parentUsesSize: true);
    }
    _row.place = place;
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
    this.cutNotice,
    required this.running,
    required this.busy,
    required this.recording,
    required this.recSeconds,
    required this.freeCapped,
    required this.tuneOn,
    required this.tuneLatched,
    required this.onToggle,
    required this.onRecord,
    required this.onTunePressed,
    required this.onTuneLatchChanged,
  });

  /// Pinned 볼륨/에코 above the buttons while singing.
  final Widget? header;

  /// The height (dp) the page has during a session: the same number while
  /// idle, or the captions picked by it would change on Start.
  final double viewport;

  /// Where the notice of a cut take is drawn ([_CutRow]).
  final _CutRow row;

  /// The notice of a cut take, drawn in the captions' box where [row] says so.
  final _CutNotice? cutNotice;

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
                      _RecordButton(
                        enabled: running,
                        recording: recording,
                        seconds: recSeconds,
                        freeCapped: freeCapped,
                        onPressed: onRecord,
                      ),
                      _StartButton(
                          running: running, busy: busy, onPressed: onToggle),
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
                // is the deck's whole bottom inset, border included. Which
                // captions are drawn is decided by the window, the inset and
                // the text scale alone: no take, tap or notice moves the
                // buttons. The notice of a cut take ([_CutNotice]) comes
                // above the page where the captions as drawn leave it a row
                // there, else it is drawn here, over the captions, in their
                // own box ([_CutRow]).
                Stack(
                  fit: StackFit.passthrough,
                  children: [
                    _CaptionFit(
                      maxHeight: viewport - _slot - inset.bottom,
                      rowHeight: _CutNotice.rowHeight(context),
                      row: row,
                      children: [
                        captionRow(
                            maxScale: kPinnedTextScaleMax,
                            lines: 2,
                            subs: true),
                        captionRow(maxScale: 1, lines: 1, subs: true),
                        captionRow(maxScale: 1, lines: 1, subs: false),
                        const SizedBox.shrink(),
                      ],
                    ),
                    if (cutNotice case final notice?)
                      Positioned.fill(
                        child: _DeckNotice(
                          row: row,
                          child: LayoutBuilder(
                            builder: (context, box) => FittedBox(
                              fit: BoxFit.scaleDown,
                              child: SizedBox(
                                  width: box.maxWidth,
                                  child: notice.over(context, box.biggest)),
                            ),
                          ),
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
  }
}

/// Shows the first of [children] that is at most [maxHeight] tall, else the
/// last, and takes its size. Which one is decided in layout, from the height
/// each really takes (text size, wrapping), like the plans of [_FirstFit].
/// Nothing in it depends on the state of the session, so neither does the
/// choice: no take, tap or notice moves the buttons above it.
///
/// The cut notice of a take ([_CutRow]) does not take part in the choice. What
/// the choice leaves in [row] is the height of what is shown and whether the
/// notice's row ([rowHeight]) would fit with it; where it would not, the
/// notice is drawn over the captions, in their own box: they are then not
/// painted, hit, or read by a screen reader, and keep their size.
class _CaptionFit extends MultiChildRenderObjectWidget {
  const _CaptionFit({
    required this.maxHeight,
    required this.rowHeight,
    required this.row,
    required super.children,
  });

  final double maxHeight;
  final double rowHeight;
  final _CutRow row;

  @override
  MultiChildRenderObjectElement createElement() => _CaptionFitElement(this);

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderCaptionFit(maxHeight, rowHeight, row);

  @override
  void updateRenderObject(
          BuildContext context, _RenderCaptionFit renderObject) =>
      renderObject
        ..maxHeight = maxHeight
        ..rowHeight = rowHeight;
}

// The children that are not shown are off stage, as in an IndexedStack.
class _CaptionFitElement extends MultiChildRenderObjectElement {
  _CaptionFitElement(_CaptionFit super.widget);

  @override
  void debugVisitOnstageChildren(ElementVisitor visitor) {
    final render = renderObject as _RenderCaptionFit;
    if (render.noticeInDeck) return;
    for (final child in children) {
      if (child.renderObject == render.shown) visitor(child);
    }
  }
}

class _CaptionFitParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderCaptionFit extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CaptionFitParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CaptionFitParentData>,
        _CutPlaced {
  _RenderCaptionFit(this._maxHeight, this._rowHeight, this.cutRow);

  @override
  final _CutRow cutRow;

  double _rowHeight;
  set rowHeight(double value) {
    if (value == _rowHeight) return;
    _rowHeight = value;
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
    for (var child = firstChild; child != null; child = childAfter(child)) {
      child.layout(constraints, parentUsesSize: true);
      shown = child;
      if (child.size.height <= _maxHeight + precisionErrorTolerance) break;
    }
    final height = shown?.size.height ?? 0;
    cutRow.captionBox = height;
    cutRow.rowFits =
        height <= _maxHeight - _rowHeight + precisionErrorTolerance;
    size = constraints.constrain(shown?.size ?? Size.zero);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      !noticeInDeck && (shown?.hitTest(result, position: position) ?? false);

  @override
  void paint(PaintingContext context, Offset offset) {
    if (shown != null && !noticeInDeck) context.paintChild(shown!, offset);
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    if (shown != null && !noticeInDeck) visitor(shown!);
  }
}

/// The notice over the captions, there only while [_CutRow.place] says so:
/// that is set in layout, so it is built ahead of the frame that needs it.
class _DeckNotice extends SingleChildRenderObjectWidget {
  const _DeckNotice({required this.row, required super.child});

  final _CutRow row;

  @override
  SingleChildRenderObjectElement createElement() => _DeckNoticeElement(this);

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderDeckNotice(row);
}

class _DeckNoticeElement extends SingleChildRenderObjectElement {
  _DeckNoticeElement(_DeckNotice super.widget);

  @override
  void debugVisitOnstageChildren(ElementVisitor visitor) {
    if ((renderObject as _RenderDeckNotice).noticeInDeck) {
      super.debugVisitOnstageChildren(visitor);
    }
  }
}

class _RenderDeckNotice extends RenderProxyBox with _CutPlaced {
  _RenderDeckNotice(this.cutRow);

  @override
  final _CutRow cutRow;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      noticeInDeck && super.hitTest(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) {
    if (noticeInDeck) super.paint(context, offset);
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    if (noticeInDeck) super.visitChildrenForSemantics(visitor);
  }
}

/// Swallows a pointer that goes down while [_CutRow.holdsPresses]. A screen
/// reader's activation is no pointer and goes through.
class _PressHold extends SingleChildRenderObjectWidget {
  const _PressHold({required this.row, required super.child});

  final _CutRow row;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderPressHold(row);
}

class _RenderPressHold extends RenderProxyBox {
  _RenderPressHold(this._row);

  final _CutRow _row;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      _row.holdsPresses
          ? size.contains(position)
          : super.hitTest(result, position: position);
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
  const _MicLivePill({required this.recording, this.cut});

  final bool recording;

  /// Why the take on the card was cut. Said here, on the one row that is on
  /// screen for the whole session, for a page scrolled away from both the card
  /// and its notice ([_CutNotice]). Not in the semantics label: the reason is
  /// announced once ([_HomeScreenState._announceCut]).
  final String? cut;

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
                rec ? '이 기기에만 저장됩니다' : widget.cut ?? '녹음 버튼을 누를 때만 저장됩니다',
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

  /// Why the take ended, when it was not the singer who ended it: in full, and
  /// in the words for where the full ones would be drawn small ([_CutNotice]).
  (String, String)? get _why => failure == 'no_space'
      ? ('저장 공간이 부족해 중단됐어요', '저장 공간 부족으로 중단')
      : failure != null
          ? ('오류로 중단됐어요', '오류로 중단됐어요')
          : switch (reason) {
              'cap' => ('최대 시간에 도달해 저장했어요', '최대 시간까지 저장'),
              kMrFreeCapReason => (kMrFreeCapMessage, kMrFreeCapShort),
              _kLowSpaceReason => (kLowSpaceMessage, '공간 부족, 여기까지 저장'),
              _ => null,
            };

  String? get why => _why?.$1;
  String? get shortWhy => _why?.$2;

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
/// Where the captions as drawn leave no room for the row it is drawn in their
/// own box instead, over them, at that box's size ([_ControlDeck]): nothing
/// is taken from the captions, so no button moves for it. There it says [short]
/// where [why] would be drawn under [_legible] of its size; a screen reader
/// hears [why].
///
/// It comes next to Stop by itself, so it swallows presses for a moment
/// ([_kNoticeHold]).
///
/// One line that stays whole, drawn like the pill up to [kPinnedTextScaleMax]:
/// it takes its height from the page under it, so where the line is too long
/// for the window it shrinks instead of wrapping. A tap goes where the line
/// of the card would: [premium], to Premium, else to the card.
class _CutNotice extends StatelessWidget {
  const _CutNotice(
      {required this.row,
      required this.why,
      this.short,
      required this.premium,
      required this.onTap,
      this.overCaptions = false});

  final _CutRow row;
  final String why;
  final String? short;
  final bool premium;
  final VoidCallback onTap;
  final bool overCaptions;

  static const _legible = 0.85;

  /// What the row has beside the line: the icons and the gaps.
  static const double _icon = 14, _gap = 6, _end = 4, _chevron = 18;

  TextStyle? _style(BuildContext context) => Theme.of(context)
      .textTheme
      .bodySmall
      ?.copyWith(color: Theme.of(context).colorScheme.onSurface);

  /// This notice as drawn over captions of size [box].
  _CutNotice over(BuildContext context, Size box) {
    var style = DefaultTextStyle.of(context).style.merge(_style(context));
    if (MediaQuery.boldTextOf(context)) {
      style = style.copyWith(fontWeight: FontWeight.bold);
    }
    final line = TextPainter(
      text: TextSpan(text: why, style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context)
          .clamp(maxScaleFactor: kPinnedTextScaleMax),
      maxLines: 1,
    )..layout();
    final width =
        box.width - rowPadding.horizontal - _icon - _gap - _end - _chevron;
    final drawn = min(1.0, width / line.width) *
        min(1.0, box.height / rowHeight(context));
    line.dispose();
    return _CutNotice(
        row: row,
        why: why,
        short: drawn < _legible ? short : null,
        premium: premium,
        onTap: onTap,
        overCaptions: true);
  }

  /// Around the line in its row.
  static const rowPadding = EdgeInsets.fromLTRB(20, 3, 12, 3);

  /// The height the row takes from the page while it is there, at the text
  /// size of [context]: the captions as drawn are tested against it
  /// ([_CaptionFit]).
  static double rowHeight(BuildContext context) =>
      rowPadding.vertical +
      _MicLivePill.heightAt(MediaQuery.textScalerOf(context)
          .clamp(maxScaleFactor: kPinnedTextScaleMax));

  @override
  Widget build(BuildContext context) {
    final words = overCaptions ? short : null;
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: kPinnedTextScaleMax,
      child: Builder(
        builder: (context) => Semantics(
          container: true,
          button: true,
          child: Focus.withExternalFocusNode(
            focusNode: overCaptions ? row.deckFocus : row.rowFocus,
            includeSemantics: false,
            child: _PressHold(
              row: row,
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  key: const Key('savedCutNotice'),
                  onTap: onTap,
                  child: Padding(
                    padding: rowPadding,
                    child: SizedBox(
                      height: _MicLivePill.heightAt(
                          MediaQuery.textScalerOf(context)),
                      child: Row(
                        children: [
                          const ExcludeSemantics(
                            child: Icon(Icons.info_outline_rounded,
                                color: kPremium, size: _icon),
                          ),
                          const SizedBox(width: _gap),
                          Expanded(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: AlignmentDirectional.centerStart,
                              child: Text(words ?? why,
                                  semanticsLabel: words == null ? null : why,
                                  maxLines: 1,
                                  style: _style(context)),
                            ),
                          ),
                          const SizedBox(width: _end),
                          ExcludeSemantics(
                            child: Icon(
                                premium
                                    ? Icons.workspace_premium_outlined
                                    : Icons.chevron_right_rounded,
                                color: kPremium,
                                size: _chevron),
                          ),
                        ],
                      ),
                    ),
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
