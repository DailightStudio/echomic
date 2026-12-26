import 'package:flutter/services.dart';

/// Dart wrapper around the native low-latency audio engine.
///
/// Communicates with the iOS (AVAudioEngine) and Android (Oboe/AAudio)
/// implementations through a single [MethodChannel].
class AudioEngine {
  AudioEngine._();

  static final AudioEngine instance = AudioEngine._();

  static const MethodChannel _channel =
      MethodChannel('com.dailightstudio.echomic/audio');

  static const EventChannel _events =
      EventChannel('com.dailightstudio.echomic/events');

  /// Stream of native audio events. Emits level updates (`{'type': 'level',
  /// 'rms': <linear RMS>, 'hz': <input pitch in Hz; 0 = unvoiced, or monitor
  /// off while auto-tune is idle (auto-tune hold also publishes Hz)>}`)
  /// roughly every 50 ms while running, state
  /// changes (`{'type': 'state', 'running': false, 'reason': 'unplug' |
  /// 'interruption'}`, reason absent when unknown) when the engine stops
  /// unexpectedly, and route changes (`{'type': 'route', ...}` with the same
  /// payload as [routeInfo]) when an output device comes or goes, and
  /// recording changes (`{'type': 'record', 'recording': bool, 'path': ..}`;
  /// on stop also `'durationMs'` and `'reason': 'user' | 'cap' | 'engine'`).
  Stream<Map<String, dynamic>> get audioEvents =>
      _events.receiveBroadcastStream().map(
            (e) => Map<String, dynamic>.from(e as Map),
          );

  bool _running = false;

  bool get isRunning => _running;

  /// Starts capturing from the mic and routing the processed signal to the
  /// speaker. Returns `true` when the native engine started successfully.
  Future<bool> start() async {
    final bool? ok = await _channel.invokeMethod<bool>('start');
    _running = ok ?? false;
    return _running;
  }

  /// Stops the audio engine and releases the input/output streams.
  Future<void> stop() async {
    await _channel.invokeMethod<void>('stop');
    _running = false;
  }

  /// Current output route and, while running, the mic-to-ear latency estimate.
  Future<RouteInfo> routeInfo() async {
    final raw = await _channel.invokeMethod<Map>('routeInfo');
    return RouteInfo.fromMap(raw ?? const {});
  }

  /// Linear input gain multiplier. Typical range 1.0 (unity) .. 4.0.
  Future<void> setGain(double gain) async {
    await _channel.invokeMethod<void>('setGain', {'gain': gain});
  }

  /// Amplification on/off. When off, input gain is pinned to unity and the
  /// compressor's +12 dB makeup is skipped, so the voice is not made louder.
  Future<void> setBoost(bool enabled) async {
    await _channel.invokeMethod<void>('setBoost', {'enabled': enabled});
  }

  /// Echo delay time in milliseconds (0 .. 500).
  Future<void> setEchoDelay(double delayMs) async {
    await _channel.invokeMethod<void>('setEchoDelay', {'delayMs': delayMs});
  }

  /// Echo feedback amount (0.0 .. 0.8). Higher values = more repeats.
  Future<void> setEchoFeedback(double feedback) async {
    await _channel.invokeMethod<void>('setEchoFeedback', {'feedback': feedback});
  }

  /// Echo tone (0.0 = off/bright .. 1.0 = darkest repeats, ~1.8 kHz corner).
  Future<void> setEchoTone(double tone) async {
    await _channel.invokeMethod<void>('setEchoTone', {'tone': tone});
  }

  /// Reverb wet/dry mix (0.0 dry .. 1.0 fully wet).
  Future<void> setReverbMix(double mix) async {
    await _channel.invokeMethod<void>('setReverbMix', {'mix': mix});
  }

  /// Master output volume multiplier (0.0 .. 1.0).
  Future<void> setMasterVolume(double volume) async {
    await _channel.invokeMethod<void>('setMasterVolume', {'volume': volume});
  }

  /// Noise gate threshold in dBFS (-80.0 .. 0.0). Default -34 dBFS.
  Future<void> setGateThreshold(double db) async {
    await _channel.invokeMethod<void>('setGateThreshold', {'db': db});
  }

  /// Set EQ band gain. band: 0-4 (100Hz/400Hz/1kHz/3kHz/8kHz), gainDb: -12..12.
  Future<void> setEQBand(int band, double gainDb) async {
    await _channel.invokeMethod<void>('setEQBand', {'band': band, 'gainDb': gainDb});
  }

  /// Enable or disable the SSB frequency shifter (anti-feedback).
  Future<void> setFrequencyShift(bool enabled) async {
    await _channel.invokeMethod<void>('setFrequencyShift', {'enabled': enabled});
  }

  /// Policy for speaker mode (platform echo cancellation on the built-in
  /// speaker): true = on automatically when the speaker is the output, false = never.
  Future<void> setSpeakerAec(bool enabled) async {
    await _channel.invokeMethod<void>('setSpeakerAec', {'enabled': enabled});
  }

  /// Momentary auto-tune: true while the pad is held (20 ms crossfade in native).
  Future<void> setAutotuneHold(bool on) async {
    await _channel.invokeMethod<void>('setAutotuneHold', {'on': on});
  }

  /// Bluetooth "echo and reverb only" monitor: the dry voice is left out of
  /// what is heard, not of the recording. A no-op where the method is missing
  /// (Android): a throw here would break Start.
  Future<void> setBtMonitor(bool on) async {
    try {
      await _channel.invokeMethod<void>('setBtMonitor', {'on': on});
    } on MissingPluginException {
      // Nothing to switch.
    }
  }

  /// Measures the Bluetooth round trip with a few chirps: answers after about
  /// 4.5 s, or at once when refused. The platform cancels it on a stop, a route
  /// change, a recording, MR play or [setBtMonitor] off.
  Future<BtDelayResult> measureBtDelay() async {
    try {
      final raw = await _channel.invokeMethod<Map>('measureBtDelay');
      return BtDelayResult.fromMap(raw ?? const {});
    } on MissingPluginException {
      return const BtDelayResult(reason: 'failed');
    } on PlatformException {
      return const BtDelayResult(reason: 'failed');
    }
  }

  /// Pitch estimation for the on-screen tuner. While on, `level` events carry
  /// `'hz'` (0 = unvoiced/silent). Costs a little CPU; turn off when hidden.
  Future<void> setPitchMonitor(bool on) =>
      _channel.invokeMethod<void>('setPitchMonitor', {'on': on});

  /// Folder (app-private) where the native engine writes recordings.
  Future<String> recordingsDir() async {
    return (await _channel.invokeMethod<String>('recordingsDir'))!;
  }

  /// Starts recording the processed voice while the engine runs. diskFull:
  /// native refused for low free space; failed: native returned false
  /// (engine not running, file could not be created).
  Future<RecordStart> startRecording() async {
    try {
      final ok = await _channel.invokeMethod<bool>('startRecording') ?? false;
      return ok ? RecordStart.ok : RecordStart.failed;
    } on PlatformException catch (e) {
      if (e.code == 'disk_full') return RecordStart.diskFull;
      rethrow;
    }
  }

  Future<void> stopRecording() async {
    await _channel.invokeMethod<void>('stopRecording');
  }
}

enum RecordStart { ok, diskFull, failed }

/// How a Bluetooth delay measurement ended.
class BtDelayResult {
  const BtDelayResult(
      {required this.reason,
      this.otherAudio = false,
      this.measuredMs,
      this.extraMs});

  /// ok | notRunning | notBluetooth | recording | mrPlaying | busy |
  /// cancelled | notHeard | interrupted (chirp blocks were lost) from the
  /// platform; failed when it could not answer.
  final String reason;

  /// Another app was playing sound.
  final bool otherAudio;

  /// The measured round trip, and how much of it the platform had not
  /// reported; only when [reason] is ok.
  final double? measuredMs;
  final double? extraMs;

  static BtDelayResult fromMap(Map raw) => BtDelayResult(
        reason: raw['reason'] as String? ?? 'failed',
        otherAudio: raw['otherAudio'] == true,
        measuredMs: (raw['measuredMs'] as num?)?.toDouble(),
        extraMs: (raw['extraMs'] as num?)?.toDouble(),
      );
}

enum AudioOutput { speaker, wired, bluetooth, other }

/// What the echo-only monitor is doing, as the platform reports it.
enum BtMonitorState {
  /// Switch off, not Bluetooth, mode unavailable, or AEC on.
  off,

  /// Switch on, but the take being recorded keeps the full voice until it ends.
  held,

  /// Enabled, but the correction does not reach the mixer: the full voice is
  /// heard.
  missing,

  /// Enabled, but the auto-tune hold keeps the voice in.
  tuned,

  /// The dry voice is being taken out of what is played.
  on,
}

/// Where the sound is going and how late it gets there.
class RouteInfo {
  const RouteInfo({
    required this.output,
    this.latencyMs,
    this.speakerAec = false,
    this.latencyEstimated = false,
    this.btMonitorSupported = false,
    this.outLatencyMs,
    this.btDelayMeasured,
    this.btDelayExtraMs,
    this.btMonitorState,
    this.btMonitorMisses,
    this.btMonitorProbe,
  });

  final AudioOutput output;

  /// Mic -> speaker round trip in ms; null while the engine is not running
  /// or when the platform cannot say.
  final double? latencyMs;

  /// True while the engine runs in speaker mode (platform AEC input).
  final bool speakerAec;

  /// True when [latencyMs] includes a typical-input-latency guess because the
  /// platform gave no input timestamp (Android Oboe). iOS reads both sides.
  final bool latencyEstimated;

  /// The platform can play the echo and reverb without the dry voice.
  final bool btMonitorSupported;

  /// The platform's output latency alone; null when it does not send one.
  final double? outLatencyMs;

  /// Whether this Bluetooth output has a measured delay, which [latencyMs] then
  /// includes. Null when the platform does not say: not Bluetooth, or it cannot
  /// measure.
  final bool? btDelayMeasured;

  /// What the measurement added to the reported latency; null if unmeasured.
  final double? btDelayExtraMs;

  /// Null when the platform does not send it, which counts as
  /// [BtMonitorState.off]; so does a value this version does not know.
  final BtMonitorState? btMonitorState;

  /// Blocks the correction missed; null when not sent.
  final int? btMonitorMisses;

  /// none | ok | failed (every retry used up); null when not sent.
  final String? btMonitorProbe;

  static RouteInfo fromMap(Map raw) {
    final output = switch (raw['output']) {
      'speaker' => AudioOutput.speaker,
      'wired' => AudioOutput.wired,
      'bluetooth' => AudioOutput.bluetooth,
      _ => AudioOutput.other,
    };
    return RouteInfo(
      output: output,
      latencyMs: (raw['latencyMs'] as num?)?.toDouble(),
      speakerAec: raw['mode'] == 'speaker_aec',
      latencyEstimated: raw['latencyEstimated'] == true,
      btMonitorSupported: raw['btMonitorSupported'] == true,
      outLatencyMs: (raw['outLatencyMs'] as num?)?.toDouble(),
      btDelayMeasured: raw['btDelayMeasured'] as bool?,
      btDelayExtraMs: (raw['btDelayExtraMs'] as num?)?.toDouble(),
      btMonitorState: switch (raw['btMonitorState']) {
        null => null,
        'held' => BtMonitorState.held,
        'missing' => BtMonitorState.missing,
        'tuned' => BtMonitorState.tuned,
        'on' => BtMonitorState.on,
        _ => BtMonitorState.off,
      },
      btMonitorMisses: (raw['btMonitorMisses'] as num?)?.toInt(),
      btMonitorProbe: raw['btMonitorProbe'] as String?,
    );
  }
}
