import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'analytics.dart';
import 'mr_import.dart';
import 'premium.dart';
import 'premium_sheet.dart';
import 'premium_widgets.dart';
import 'ui_colors.dart';
import 'ui_kit.dart';
import 'waveform.dart';

/// "Add echo to a file" (plan_grow_109 F4): pick an audio file, choose a style,
/// render it offline on the device (native `FileEchoPlugin`), and the result
/// lands in the recordings list as `echo_<name>.wav`.

/// Length of the input that is rendered: first minute free, ten with Premium.
const int kFileEchoFreeSeconds = 60;
const int kFileEchoPremiumSeconds = 600;

int fileEchoMaxSeconds(bool premium) =>
    premium ? kFileEchoPremiumSeconds : kFileEchoFreeSeconds;

/// True when [durationMs] (null = not known) is longer than [maxSeconds].
bool fileEchoTooLong(int? durationMs, int maxSeconds) =>
    durationMs != null && durationMs > maxSeconds * 1000;

/// The length of a picked file: the ONE value every length rule of the flow reads (the cap decision, the lit
/// share of the range bar, its end label, the upsell and the GA bucket), so they cannot disagree with each
/// other or with the render.
///
/// The native render cuts at `maxSeconds * sampleRate` frames of what its decoder gives. The peaks are counted
/// from the same decoder, so a whole decode IS the length the render sees; the picker's metadata ([metaMs], a
/// container estimate that is seconds off for VBR files) only stands in until the peaks arrive, or when there
/// are none. Nothing else in the flow may read the metadata length.
class FileEchoLength {
  const FileEchoLength._(this.ms, this.span, {this.decoded = false});

  factory FileEchoLength(int? metaMs, Peaks? peaks) {
    final decoded = peaks?.durationMs ?? 0;
    if (peaks == null || decoded <= 0) return FileEchoLength._(metaMs, null);
    if (peaks.complete) return FileEchoLength._(decoded, 1, decoded: true);
    // A decode that stopped early is a lower bound of the length, not the length.
    if (metaMs == null) return const FileEchoLength._(null, null);
    final ms = math.max(metaMs, decoded);
    return FileEchoLength._(ms, peaksSpan(ms, decoded));
  }

  /// Null = not known.
  final int? ms;

  /// [ms] was counted by a whole decode: it is the length the render will see, not an estimate of it.
  final bool decoded;

  /// [ms] when a whole decode counted it, else null. The render is told: its progress and the space it asks
  /// for then go by the length, not by the container's estimate.
  int? get decodedMs => decoded ? ms : null;

  /// Share of the range bar the peaks fill: the bar is always the whole file ([ms]), never a crop of the peaks,
  /// so this is 1 unless the decode was partial. Null = no waveform to draw.
  final double? span;

  bool tooLong(int maxSeconds) => fileEchoTooLong(ms, maxSeconds);

  /// Share of the file the result covers, 0..1.
  double covered(int maxSeconds) {
    final d = ms;
    return d == null || d <= 0
        ? 1
        : (maxSeconds * 1000 / d).clamp(0.0, 1.0).toDouble();
  }

  String get bucket => fileEchoLenBucket(ms);
}

/// What [FileEchoSheet] pops: the style, and the file's length as the sheet last showed it.
class FileEchoChoice {
  const FileEchoChoice(this.preset, this.length);

  final FileEchoPreset preset;
  final FileEchoLength length;
}

/// GA bucket of the source length. 'unknown' when the length is not known.
String fileEchoLenBucket(int? durationMs) {
  if (durationMs == null || durationMs < 0) return 'unknown';
  final s = durationMs ~/ 1000;
  if (s < 60) return '<1m';
  if (s < 180) return '1-3m';
  if (s < 360) return '3-6m';
  if (s < 600) return '6-10m';
  return '10m+';
}

/// Display title of a rendered file (`echo_<name>[_N]`, as the native side
/// names it), null for any other recording.
String? fileEchoTitle(String base) {
  if (!base.startsWith(_renderPrefix) || base.length == _renderPrefix.length) {
    return null;
  }
  return '${base.substring(_renderPrefix.length)} (에코)';
}

const String _renderPrefix = 'echo_';

/// True for a user-typed name that would pass for a render. The list tells
/// renders apart by this prefix alone, so renaming a recording to it is refused.
bool fileEchoNameReserved(String name) => name.startsWith(_renderPrefix);

/// "m:ss" of a duration in milliseconds.
String fileEchoClock(int ms) {
  final s = (ms / 1000).round();
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

/// One style choice in the sheet (the home screen's presets, or the current
/// custom settings).
class FileEchoPreset {
  const FileEchoPreset(this.name, this.delayMs, this.feedback, this.reverb,
      {this.tone = 0.0, this.premium = false});

  final String name;
  final double delayMs;
  final double feedback;
  final double reverb;
  final double tone;
  final bool premium;
}

/// Native render event: `progress` (p 0..0.99), `done` (path) or `error` (code
/// `unreadable | write_failed | no_space | cancelled`).
class FileEchoEvent {
  const FileEchoEvent(this.type, {this.p = 0, this.path, this.code});

  final String type;
  final double p;
  final String? path;
  final String? code;

  bool get terminal => type == 'done' || type == 'error';

  factory FileEchoEvent.fromMap(Map<dynamic, dynamic> m) => FileEchoEvent(
        (m['type'] as String?) ?? '',
        p: (m['p'] as num?)?.toDouble() ?? 0,
        path: m['path'] as String?,
        code: m['code'] as String?,
      );
}

/// Client of the native file-echo plugin. No call throws: a platform without
/// the plugin (iOS until F3) answers `supported == false`.
class FileEcho {
  FileEcho._();

  static final FileEcho instance = FileEcho._();

  static const MethodChannel _channel =
      MethodChannel('com.dailightstudio.echomic/file_echo');
  static const EventChannel _events =
      EventChannel('com.dailightstudio.echomic/file_echo_events');

  /// Asked of the native side (not `Platform.isIOS`), so the entry shows up on
  /// each platform exactly when its plugin does.
  Future<bool> get supported async {
    try {
      return await _channel.invokeMethod<bool>('supported') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Stream<FileEchoEvent> get events => _events
      .receiveBroadcastStream()
      .map((e) => FileEchoEvent.fromMap(e as Map));

  /// Starts a render; null when it started, else the refusal code
  /// (`bad_args | busy | recording | no_space | io_error | unsupported`). Progress and the
  /// result arrive on [events]. [decodedMs]: the file's length when a whole decode counted it
  /// ([FileEchoLength.decodedMs]).
  Future<String?> render({
    required String uri,
    required int maxSeconds,
    required FileEchoPreset preset,
    int? decodedMs,
  }) async {
    try {
      await _channel.invokeMethod<bool>('render', {
        'uri': uri,
        'maxSeconds': maxSeconds,
        if (decodedMs != null) 'decodedMs': decodedMs,
        'delayMs': preset.delayMs,
        'feedback': preset.feedback,
        'tone': preset.tone,
        'reverbMix': preset.reverb,
      });
      return null;
    } on MissingPluginException {
      return 'unsupported';
    } on PlatformException catch (e) {
      return e.code;
    }
  }

  /// The flow ended before a render started: the native side deletes the
  /// picker's temp copy of [uri] (iOS; a no-op on Android). Never throws.
  Future<void> discardPicked(String uri) async {
    try {
      await _channel.invokeMethod<bool>('discardPicked', {'uri': uri});
    } on MissingPluginException {
      // no plugin, no copy
    } on PlatformException {
      // the system purges the tmp directory eventually
    }
  }

  Future<void> cancel() async {
    try {
      await _channel.invokeMethod<void>('cancel');
    } on MissingPluginException {
      // nothing to cancel
    } on PlatformException {
      // the render ends on its own
    }
  }
}

String _startError(String code) => switch (code) {
      'recording' => '녹음 중에는 만들 수 없어요',
      'busy' => '이미 만드는 중이에요',
      'no_space' => '저장 공간이 부족해요',
      _ => '지금은 만들 수 없어요',
    };

String _eventError(String? code) => switch (code) {
      'unreadable' => '이 파일은 읽을 수 없어요. 보호된 파일이거나 지원하지 않는 형식이에요',
      'no_space' => '저장 공간이 부족해요',
      'write_failed' => '파일을 저장하지 못했어요',
      _ => '만들지 못했어요',
    };

/// Whole flow: pick, choose a style, render with a progress dialog. Returns
/// the path of the new file, or null (cancelled or failed; the failure was
/// shown and logged). [presets] / [selected] seed the style chips.
Future<String?> addEchoToFile(
  BuildContext context, {
  required List<FileEchoPreset> presets,
  required int selected,
  FileEcho? echo,
  MrImport? picker,
}) async {
  final client = echo ?? FileEcho.instance;
  final messenger = ScaffoldMessenger.of(context);
  void say(String m) => messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(m)));

  final picked = await (picker ?? MrImport.instance).pickUri();
  if (picked == null) return null;
  if (!context.mounted) {
    unawaited(client.discardPicked(picked.uri));
    return null;
  }
  final choice = await showModalBottomSheet<FileEchoChoice>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => FileEchoSheet(
      name: picked.name,
      durationMs: picked.durationMs,
      presets: presets,
      selected: selected,
      uri: picked.uri,
    ),
  );
  if (choice == null || !context.mounted) {
    unawaited(client.discardPicked(picked.uri));
    return null;
  }
  final preset = choice.preset;
  // The length the sheet showed and decided on, not the picker's metadata.
  final bucket = choice.length.bucket;

  // Checked now, not when the sheet opened: a trial may have ended meanwhile.
  Premium.refresh();
  if (preset.premium &&
      !Premium.entitled &&
      !await requirePremium(context, 'style', label: preset.name)) {
    unawaited(client.discardPicked(picked.uri));
    return null;
  }
  if (!context.mounted) {
    unawaited(client.discardPicked(picked.uri));
    return null;
  }
  final premium = Premium.entitled;

  final progress = ValueNotifier<double>(0);
  final terminal = Completer<FileEchoEvent>();
  // A route handle, not a dialog context: a render that fails at once is
  // removed even before the dialog's first frame. Taken before any await past
  // here, while [context] is known to be mounted.
  final nav = Navigator.of(context);
  final host = ModalRoute.of(context);
  // Listen first: the native sink only exists once a listener is attached.
  final sub = client.events.listen((e) {
    if (e.terminal) {
      if (!terminal.isCompleted) terminal.complete(e);
    } else if (e.type == 'progress') {
      progress.value = e.p;
    }
  });
  // Native cuts at this many seconds of decoded audio, the time base of [FileEchoLength].
  final refused = await client.render(
    uri: picked.uri,
    maxSeconds: fileEchoMaxSeconds(premium),
    preset: preset,
    decodedMs: choice.length.decodedMs,
  );
  if (refused != null) {
    await sub.cancel();
    progress.dispose();
    Analytics.fileEcho('error', bucket, premium);
    if (refused == 'no_space') Analytics.saveFail('file_echo', 'no_space');
    say(_startError(refused));
    return null;
  }
  // The screen was left while the render started (popped, or still animating
  // out: mounted but no longer the current route). No dialog may open over
  // whatever is showing now, so the render is stopped instead.
  if (!context.mounted || !(host?.isCurrent ?? true)) {
    unawaited(client.cancel());
    await sub.cancel();
    progress.dispose();
    Analytics.fileEcho('cancel', bucket, premium);
    return null;
  }

  final route = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        _ProgressDialog(progress: progress, onCancel: () => client.cancel()),
  );
  unawaited(nav.push(route));
  final result = await terminal.future;
  await sub.cancel();
  if (route.isActive) nav.removeRoute(route);
  progress.dispose();

  if (result.type == 'done' && result.path != null) {
    Analytics.fileEcho('done', bucket, premium);
    return result.path;
  }
  switch (result.code) {
    case 'cancelled':
      Analytics.fileEcho('cancel', bucket, premium);
    case 'unreadable':
      Analytics.fileEcho('unreadable', bucket, premium);
      say(_eventError(result.code));
    default:
      Analytics.fileEcho('error', bucket, premium);
      if (result.code == 'no_space' || result.code == 'write_failed') {
        Analytics.saveFail('file_echo', Analytics.saveFailReason(result.code));
      }
      say(_eventError(result.code));
  }
  return null;
}

class _ProgressDialog extends StatelessWidget {
  const _ProgressDialog({required this.progress, required this.onCancel});

  final ValueNotifier<double> progress;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: const Text('에코 넣는 중'),
        content: ValueListenableBuilder<double>(
          valueListenable: progress,
          builder: (_, p, __) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LinearProgressIndicator(value: p > 0 ? p : null),
              const SizedBox(height: 10),
              Text('${(p * 100).round()}%'),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: onCancel, child: const Text('취소')),
        ],
      ),
    );
  }
}

/// Style chips plus the length rule. Pops a [FileEchoChoice].
class FileEchoSheet extends StatefulWidget {
  const FileEchoSheet({
    super.key,
    required this.name,
    required this.durationMs,
    required this.presets,
    required this.selected,
    this.uri,
    this.peaks,
  });

  final String? name;

  /// The picker's metadata length. Read only through [FileEchoLength].
  final int? durationMs;
  final List<FileEchoPreset> presets;
  final int selected;

  /// The picked file; its peaks draw the range bar. Null keeps the plain bar.
  final String? uri;
  final PeaksClient? peaks;

  @override
  State<FileEchoSheet> createState() => _FileEchoSheetState();
}

class _FileEchoSheetState extends State<FileEchoSheet> {
  late int _selected = widget.selected.clamp(0, widget.presets.length - 1);
  Peaks? _peaks;

  PeaksClient get _client => widget.peaks ?? PeaksClient.instance;

  /// The file's length for every rule below; the decoded one as soon as the peaks are in.
  FileEchoLength get _length => FileEchoLength(widget.durationMs, _peaks);

  @override
  void initState() {
    super.initState();
    final uri = widget.uri;
    if (uri != null) {
      _client.forUri(uri).then((p) {
        if (mounted && p != null) setState(() => _peaks = p);
      });
    }
  }

  @override
  void dispose() {
    final uri = widget.uri;
    if (uri != null) unawaited(_client.cancel(uri));
    super.dispose();
  }

  FileEchoPreset get _preset => widget.presets[_selected];

  Future<void> _pickStyle(int i) async {
    final p = widget.presets[i];
    if (p.premium && !await requirePremium(context, 'style', label: p.name)) {
      return;
    }
    if (mounted) setState(() => _selected = i);
  }

  void _done() => Navigator.pop(context, FileEchoChoice(_preset, _length));

  Future<void> _fullLength() async {
    if (await requirePremium(context, 'file_echo') && mounted) _done();
  }

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final length = _length;
    final dur = length.ms;
    final span = length.span;
    return ValueListenableBuilder<bool>(
      valueListenable: Premium.active,
      builder: (context, _, __) {
        final entitled = Premium.entitled;
        final max = fileEchoMaxSeconds(entitled);
        final capped = length.tooLong(max);
        final offerFull = !entitled && capped;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text('파일에 에코 넣기',
                          style: tt.headlineSmall
                              ?.copyWith(fontWeight: FontWeight.w800)),
                    ),
                  ),
                  const SheetCloseButton(),
                ],
              ),
              const SizedBox(height: 12),
              Panel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.audio_file_outlined, color: _lavender),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            widget.name != null && widget.name!.isNotEmpty
                                ? widget.name!
                                : '오디오 파일',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: tt.bodyLarge
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ],
                    ),
                    if (dur != null) ...[
                      const SizedBox(height: 14),
                      _RangeBar(
                        fraction: length.covered(max),
                        peaks: span == null ? null : _peaks?.values,
                        span: span ?? 1,
                      ),
                      const SizedBox(height: 8),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text('0:00',
                              style: tt.bodySmall?.copyWith(color: muted)),
                          if (capped)
                            Text(fileEchoClock(max * 1000),
                                style: tt.bodySmall?.copyWith(
                                    color: _lavender,
                                    fontWeight: FontWeight.w700)),
                          Text(fileEchoClock(dur),
                              style: tt.bodySmall?.copyWith(color: muted)),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 20),
              Text('에코 스타일',
                  style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (var i = 0; i < widget.presets.length; i++)
                    PremiumChip(
                      label: widget.presets[i].name,
                      selected: i == _selected,
                      premium: widget.presets[i].premium,
                      locked: widget.presets[i].premium && !entitled,
                      onSelected: () => _pickStyle(i),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              if (capped && entitled)
                Text('처음 ${max ~/ 60}분까지 만들어요.',
                    style: tt.bodyMedium?.copyWith(color: muted))
              else if (!entitled && (capped || dur == null)) ...[
                Text(
                    '무료로 처음 ${fileEchoMaxSeconds(false) ~/ 60}분에 에코를 넣을 수 있어요.',
                    style:
                        tt.bodyMedium?.copyWith(fontWeight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text('프리미엄은 최대 ${fileEchoMaxSeconds(true) ~/ 60}분까지 지원합니다.',
                    style: tt.bodyMedium?.copyWith(color: muted)),
              ],
              const SizedBox(height: 12),
              if (offerFull) ...[
                GradientButton(
                  label: '처음 1분만 만들기',
                  onPressed: _done,
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                      foregroundColor: kPremium,
                      backgroundColor: kPremiumTint,
                      side:
                          BorderSide(color: kPremium.withValues(alpha: 0.45))),
                  onPressed: _fullLength,
                  icon: const Icon(Icons.workspace_premium_outlined, size: 18),
                  label: const Text('프리미엄으로 전체 만들기'),
                ),
              ] else
                GradientButton(
                  label: '만들기',
                  onPressed: _done,
                ),
            ],
          ),
        );
      },
    );
  }
}

const _lavender = Color(0xFFC9A8FF);

/// Side padding of the range bar's waveform; the lit tint is measured from the same inset.
const double _waveInset = 8;

/// Width of the lit tint in a bar [maxWidth] wide: from the left edge to the waveform's playhead at [fraction]
/// (0..1) of the width inside [_waveInset] on both sides. Never negative, whatever the width.
@visibleForTesting
double rangeTintWidth(double fraction, double maxWidth) => fraction <= 0
    ? 0
    : math.max(0.0,
        _waveInset + fraction.clamp(0.0, 1.0) * (maxWidth - 2 * _waveInset));

/// The file as a bar with the part that gets echo lit. With [peaks] the bar is the waveform and the lit part
/// is a tint with the playhead at its end; without, a plain gradient.
class _RangeBar extends StatelessWidget {
  const _RangeBar({required this.fraction, this.peaks, this.span = 1});

  final double fraction;
  final Uint8List? peaks;

  /// [FileEchoLength.span]: the share of the bar the peaks fill (1 unless the decode was partial).
  final double span;

  @override
  Widget build(BuildContext context) {
    final peaks = this.peaks;
    return ExcludeSemantics(
      child: OutlinedTrack(
        radius: 13,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: SizedBox(
            height: 56,
            child: peaks != null
                ? Stack(
                    fit: StackFit.expand,
                    children: [
                      const ColoredBox(color: kTrackOff),
                      // The waveform sits inside _waveInset on both sides and its playhead is at
                      // `inset + fraction * (width - 2 * inset)`; the tint ends at that same x.
                      LayoutBuilder(
                        builder: (context, box) => Align(
                          alignment: Alignment.centerLeft,
                          child: SizedBox(
                            key: const Key('rangeTint'),
                            width: rangeTintWidth(fraction, box.maxWidth),
                            height: double.infinity,
                            child: ColoredBox(
                                color: kNeonA.withValues(alpha: 0.18)),
                          ),
                        ),
                      ),
                      Padding(
                        padding:
                            const EdgeInsets.symmetric(horizontal: _waveInset),
                        child: CustomPaint(
                          painter: WaveformPainter(
                            peaks: peaks,
                            progress: fraction,
                            span: span,
                            unplayed: kTrackOff,
                            unplayedEdge: kTrackEdge,
                            playhead: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  )
                : ColoredBox(
                    color: kTrackOff,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FractionallySizedBox(
                        widthFactor: fraction,
                        heightFactor: 1,
                        child: const DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(colors: kNeonGradient),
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
