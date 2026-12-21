import 'package:shared_preferences/shared_preferences.dart';

import 'audio_engine.dart';

/// Mic -> ear delay per output and mode, as the engine reports it
/// (RouteInfo.latencyMs: Android and iOS both derive it from the same stream
/// latencies the MR recording delay uses). The last good value is kept so the
/// chip has a number straight after Start, before the first reading settles.
///
/// Keyed by output plus mode: the phone speaker with speaker mode (platform
/// AEC input, `latencyMs.speaker.aec`) has another path than raw
/// (`latencyMs.speaker`).
class LatencyMemory {
  static const _prefix = 'latencyMs.';

  final Map<String, int> _ms = {};

  static String _key(AudioOutput output, bool aec) =>
      '$_prefix${output.name}${aec ? '.aec' : ''}';

  /// A reading worth showing: finite, at least 1 ms (a real round trip is never
  /// below that; 0 is a missing measurement) and below the 2 s the analytics
  /// bucket treats as valid.
  static bool usable(double? ms) =>
      ms != null && ms.isFinite && ms >= 1 && ms <= 2000;

  int? of(AudioOutput output, {bool aec = false}) => _ms[_key(output, aec)];

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    for (final o in AudioOutput.values) {
      for (final aec in const [false, true]) {
        final k = _key(o, aec);
        final v = p.getInt(k);
        if (usable(v?.toDouble())) _ms[k] = v!;
      }
    }
  }

  /// Remembers [ms] for [output] in the given mode. Returns false when it is
  /// unusable or already the stored value, so nothing is written for a
  /// repeated reading.
  Future<bool> record(AudioOutput output, double? ms,
      {bool aec = false}) async {
    if (!usable(ms)) return false;
    final v = ms!.round();
    final k = _key(output, aec);
    if (_ms[k] == v) return false;
    _ms[k] = v;
    final p = await SharedPreferences.getInstance();
    await p.setInt(k, v);
    return true;
  }

  /// How the delay feels while singing: under 60 ms is not noticed, over 120 ms is (Bluetooth is usually there).
  static String grade(int ms) => ms < 60 ? '빠름' : (ms < 120 ? '보통' : '느림');

  /// "지연 약 N ms · 빠름" from the live reading, else the remembered one for this
  /// output and mode; null when there is neither.
  String? label(AudioOutput output, double? live, {bool aec = false}) {
    final v = ms(output, live, aec: aec);
    return v == null ? null : '지연 약 ${v}ms · ${grade(v)}';
  }

  /// The milliseconds [label] shows: the live reading, else the remembered one.
  int? ms(AudioOutput output, double? live, {bool aec = false}) =>
      usable(live) ? live!.round() : of(output, aec: aec);
}
