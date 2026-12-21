import 'package:flutter/services.dart';

/// Native MR player state (`MrPlayer::state()`): none, paused, playing, ended, error.
enum MrPlayState { none, paused, playing, ended, error }

/// Result of [MrPlayer.load]: [durationMs] on success, else [error], one of
/// `unreadable | unsupportedRate | recording | closed | unsupported`.
class MrLoadResult {
  const MrLoadResult.ok(int this.durationMs) : error = null;
  const MrLoadResult.fail(String this.error) : durationMs = null;

  final int? durationMs;
  final String? error;

  bool get ok => error == null;
}

class MrPlayerState {
  const MrPlayerState({
    this.state = MrPlayState.none,
    this.positionMs = 0,
    this.durationMs = 0,
  });

  final MrPlayState state;
  final int positionMs;
  final int durationMs;
}

/// Thin client for the in-engine MR transport (Android `MrController`; iOS arrives with M6).
/// Load only files imported through [MrImport] and only while not recording. Play needs a running
/// engine session. Live position / state arrive as `mrPos` / `mrState` in the engine `level`
/// events and as `{type: mr, ...}` events (focus loss, decoder error, unsupported rate, and
/// `durationMs`: the decoded length, once the player got to the end of the file).
///
/// No call throws: a missing plugin maps to the "unsupported" value, any other native failure to
/// the "failed" value (`unreadable`, false, empty state).
class MrPlayer {
  MrPlayer._();

  static final MrPlayer instance = MrPlayer._();

  static const MethodChannel _channel =
      MethodChannel('com.dailightstudio.echomic/audio');

  Future<T> _guard<T>(Future<T> Function() body,
      {required T unsupported, required T failed}) async {
    try {
      return await body();
    } on MissingPluginException {
      return unsupported;
    } on PlatformException {
      return failed;
    }
  }

  Future<bool> get supported => _guard(
      () async => (await _channel.invokeMethod<bool>('mrSupported')) ?? false,
      unsupported: false,
      failed: false);

  /// Decodes [path] (a file under the app's `mr/` directory) and loads it paused at 0.
  /// [durationMs] is the length stored with the song. With [decoded] a whole decode counted it: it is the
  /// length, for the seek limit and in the answer. Without, it is only a fallback for containers that carry
  /// no duration, and the answer's length is the container's, an estimate: the decoded one follows
  /// ([setDuration], or the `durationMs` event).
  Future<MrLoadResult> load(String path,
          {int? durationMs, bool decoded = false}) =>
      _guard(() async {
        final raw = await _channel.invokeMethod<Map>('mrLoad', {
          'path': path,
          if (durationMs != null) 'durationMs': durationMs,
          if (decoded) 'decoded': true,
        });
        if (raw == null) return const MrLoadResult.fail('unreadable');
        final err = raw['error'] as String?;
        if (err != null) return MrLoadResult.fail(err);
        return MrLoadResult.ok((raw['durationMs'] as num?)?.toInt() ?? 0);
      },
          unsupported: const MrLoadResult.fail('unsupported'),
          failed: const MrLoadResult.fail('unreadable'));

  /// False while recording (unload is refused then) or on failure.
  Future<bool> unload() => _guard(
      () async => (await _channel.invokeMethod<bool>('mrUnload')) ?? false,
      unsupported: false,
      failed: false);

  /// False when the engine is not running, nothing is loaded or the file is unplayable.
  Future<bool> play() =>
      _guard(() async => (await _channel.invokeMethod<bool>('mrPlay')) ?? false,
          unsupported: false, failed: false);

  Future<void> pause() =>
      _guard<void>(() => _channel.invokeMethod<void>('mrPause'),
          unsupported: null, failed: null);

  Future<void> seek(int ms) => _guard<void>(
      () => _channel.invokeMethod<void>('mrSeek', {'ms': ms < 0 ? 0 : ms}),
      unsupported: null,
      failed: null);

  /// Tells the player the decoded length of [path] (counted by the peaks pass): its seek limit and its
  /// state use it from then on. Ignored unless [path] is the loaded file.
  Future<void> setDuration(String path, int ms) => _guard<void>(
      () => _channel.invokeMethod<void>('mrDuration', {'path': path, 'ms': ms}),
      unsupported: null,
      failed: null);

  /// 0..1.
  Future<void> setVolume(double v) => _guard<void>(
      () => _channel.invokeMethod<void>(
          'mrVolume', {'v': v.isNaN ? 1.0 : v.clamp(0.0, 1.0)}),
      unsupported: null,
      failed: null);

  Future<MrPlayerState> state() => _guard(() async {
        final raw = await _channel.invokeMethod<Map>('mrState');
        if (raw == null) return const MrPlayerState();
        return MrPlayerState(
          state: parseState((raw['state'] as num?)?.toInt() ?? 0),
          positionMs: (raw['positionMs'] as num?)?.toInt() ?? 0,
          durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
        );
      }, unsupported: const MrPlayerState(), failed: const MrPlayerState());

  /// Maps the native state code (also the `mrState` field of level events).
  static MrPlayState parseState(int code) =>
      (code >= 0 && code < MrPlayState.values.length)
          ? MrPlayState.values[code]
          : MrPlayState.error;
}
