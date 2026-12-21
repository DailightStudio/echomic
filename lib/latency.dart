import 'package:shared_preferences/shared_preferences.dart';

import 'audio_engine.dart';

/// Mic -> ear delay per output, as the engine reports it (RouteInfo.latencyMs:
/// Android and iOS both derive it from the same stream latencies the MR
/// recording delay uses). The last good value per output is kept so the chip
/// has a number straight after Start, before the first reading settles.
class LatencyMemory {
  static const _prefix = 'latencyMs.';

  final Map<AudioOutput, int> _ms = {};

  /// A reading worth showing: finite and below the 2 s the analytics bucket
  /// treats as valid.
  static bool usable(double? ms) =>
      ms != null && ms.isFinite && ms > 0 && ms <= 2000;

  int? of(AudioOutput output) => _ms[output];

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    for (final o in AudioOutput.values) {
      final v = p.getInt('$_prefix${o.name}');
      if (usable(v?.toDouble())) _ms[o] = v!;
    }
  }

  /// Remembers [ms] for [output]. Returns false when it is unusable or already
  /// the stored value, so nothing is written for a repeated reading.
  Future<bool> record(AudioOutput output, double? ms) async {
    if (!usable(ms)) return false;
    final v = ms!.round();
    if (_ms[output] == v) return false;
    _ms[output] = v;
    final p = await SharedPreferences.getInstance();
    await p.setInt('$_prefix${output.name}', v);
    return true;
  }

  /// "지연 약 N ms" from the live reading, else the remembered one; null when
  /// there is neither.
  String? label(AudioOutput output, double? live) {
    final ms = usable(live) ? live!.round() : _ms[output];
    return ms == null ? null : '지연 약 ${ms}ms';
  }
}
