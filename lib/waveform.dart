import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart';

/// How many peak buckets native returns per song. Enough for a 300 dp wide card at 3 dp bars.
const int kPeakCount = 160;

/// Peaks kept in memory (songs or picked files).
const int _kPeaksMemory = 8;

/// The loudness outline of one audio file: [values] are [kPeakCount] bytes, the loudest bucket is 255.
class Peaks {
  const Peaks(this.values, this.durationMs);
  final Uint8List values;
  final int durationMs;
}

/// Asks native for [Peaks] (`com.dailightstudio.echomic/peaks`). Never throws: a missing plugin, a platform
/// error or an error reply all give null, and the UI keeps its plain slider / bar. Answers are kept in an
/// LRU and a request already running for the same key is shared.
class PeaksClient {
  PeaksClient({MethodChannel? channel})
      : _channel =
            channel ?? const MethodChannel('com.dailightstudio.echomic/peaks');

  static final PeaksClient instance = PeaksClient();

  final MethodChannel _channel;
  final LinkedHashMap<String, Peaks> _memory = LinkedHashMap();
  final Map<String, Future<Peaks?>> _inFlight = {};

  /// An MR file inside the app's MR folder (cached on disk by native).
  Future<Peaks?> forFile(String path) => _get(path, {'path': path});

  /// A file echo pick (`content://` or a temp `file://` copy); never cached on disk.
  Future<Peaks?> forUri(String uri) => _get(uri, {'uri': uri});

  /// Stops the request for [key] (the path or uri it was made with) and drops it from the shared requests.
  Future<void> cancel(String key) async {
    _inFlight.remove(key);
    try {
      await _channel.invokeMethod<void>('cancel', {'key': key});
    } on Object {
      // nothing is running natively, or there is no plugin
    }
  }

  /// Drops the memory copy of [key] (its file is gone or changed).
  void forget(String key) {
    _memory.remove(key);
    _inFlight.remove(key);
  }

  Future<Peaks?> _get(String key, Map<String, Object> args) {
    final hit = _memory.remove(key);
    if (hit != null) {
      _memory[key] = hit;
      return Future.value(hit);
    }
    final running = _inFlight[key];
    if (running != null) return running;
    late final Future<Peaks?> f;
    f = _ask({...args, 'count': kPeakCount}).then((p) {
      // forget / cancel while this ran: the answer is stale
      if (identical(_inFlight[key], f)) {
        _inFlight.remove(key);
        if (p != null) {
          _memory[key] = p;
          while (_memory.length > _kPeaksMemory) {
            _memory.remove(_memory.keys.first);
          }
        }
      }
      return p;
    });
    _inFlight[key] = f;
    return f;
  }

  Future<Peaks?> _ask(Map<String, Object> args) async {
    try {
      final r =
          await _channel.invokeMethod<Map<Object?, Object?>>('peaks', args);
      if (r == null || r['error'] != null) return null;
      final values = r['peaks'];
      final ms = r['durationMs'];
      if (values is! Uint8List || values.isEmpty || ms is! int) return null;
      return Peaks(values, ms);
    } on Object {
      return null;
    }
  }
}

/// Smallest bar height (of 1.0): a silent stretch still shows a dot.
const double kBarFloor = 0.08;

/// [peaks] resampled to [bars] heights in 0..1: the max of each range (or the nearest bucket when there are
/// fewer buckets than bars), scaled so the loudest bar is 1.0, never below [kBarFloor].
List<double> barsFor(Uint8List peaks, int bars) {
  if (bars <= 0 || peaks.isEmpty) return const [];
  final n = peaks.length;
  final raw = List<int>.filled(bars, 0);
  var top = 0;
  for (var i = 0; i < bars; i++) {
    final start = i * n ~/ bars;
    final end = (i + 1) * n ~/ bars;
    var m = peaks[start];
    for (var j = start + 1; j < end; j++) {
      if (peaks[j] > m) m = peaks[j];
    }
    raw[i] = m;
    if (m > top) top = m;
  }
  return [
    for (final v in raw) top == 0 ? kBarFloor : (v / top).clamp(kBarFloor, 1.0),
  ];
}
