import 'package:share_plus/share_plus.dart';

import 'analytics.dart';

const kShareLanding = 'https://dailightstudio.github.io/echomic/';
const _kShareSubject = '에코마이크 녹음';
const _kUnavailableRaw = 'dev.fluttercommunity.plus/share/unavailable';

String shareText() => '에코마이크로 녹음한 노래예요\n$kShareLanding';

/// GA-safe name of the app the user picked: '' -> 'none', the share_plus
/// sentinel -> 'unavailable', Android component 'pkg/Activity' -> 'pkg',
/// iOS activityType kept as is. Capped at 100 chars (GA parameter limit).
String shareTarget(String raw) {
  if (raw.isEmpty) return 'none';
  if (raw == _kUnavailableRaw) return 'unavailable';
  final slash = raw.indexOf('/');
  final t = slash > 0 ? raw.substring(0, slash) : raw;
  return t.length > 100 ? t.substring(0, 100) : t;
}

/// [from]: 'list' | 'post_record'. Rethrows so callers show their own error.
Future<void> shareRecording(String path, String from) async {
  final result = await SharePlus.instance.share(ShareParams(
    files: [XFile(path)],
    text: shareText(),
    subject: _kShareSubject,
  ));
  Analytics.recordingShare(from, result.status.name, shareTarget(result.raw));
}
