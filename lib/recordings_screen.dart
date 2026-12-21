import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';

import 'analytics.dart';
import 'file_echo.dart';
import 'recording_share.dart';
import 'audio_engine.dart';
import 'ui_colors.dart';

/// Length of a PCM WAV from its first bytes ([head], at least up to the end of
/// the 'data' chunk header) and the file's size. The recorder patches the sizes
/// in on stop; a zero or oversized 'data' length (an interrupted file) is
/// clamped to what is actually on disk. Null when it is not a WAV.
@visibleForTesting
Duration? wavDuration(Uint8List head, int fileLength) {
  if (head.length < 12) return null;
  final d = ByteData.sublistView(head);
  String tag(int o) => String.fromCharCodes(head.sublist(o, o + 4));
  if (tag(0) != 'RIFF' || tag(8) != 'WAVE') return null;
  int? byteRate;
  var o = 12;
  while (o + 8 <= head.length) {
    final id = tag(o);
    final size = d.getUint32(o + 4, Endian.little);
    if (id == 'fmt ' && o + 20 <= head.length) {
      byteRate = d.getUint32(o + 16, Endian.little);
    } else if (id == 'data') {
      if (byteRate == null || byteRate == 0) return null;
      final onDisk = fileLength - (o + 8);
      final bytes = size == 0 || size > onDisk ? onDisk : size;
      if (bytes < 0) return null;
      return Duration(milliseconds: bytes * 1000 ~/ byteRate);
    }
    o += 8 + size + (size & 1);
  }
  return null;
}

/// Lists saved recordings (Android .wav / iOS .m4a) with play, share, rename
/// and delete. Reachable only while the engine is stopped, so playback never
/// competes with the live mic session.
class RecordingsScreen extends StatefulWidget {
  const RecordingsScreen({
    super.key,
    this.echoPresets = const [],
    this.echoSelected = 0,
    this.echoRunning = false,
    this.autoAddEcho = false,
  });

  /// Styles offered by "파일에 에코 넣기" (the home screen's presets) and the
  /// one that is active there. Empty: the entry is hidden.
  final List<FileEchoPreset> echoPresets;
  final int echoSelected;

  /// Live echo is running: rendering a file waits (same rule as the MR library).
  final bool echoRunning;

  /// Open the "파일에 에코 넣기" picker as soon as the screen knows it can.
  final bool autoAddEcho;

  @override
  State<RecordingsScreen> createState() => _RecordingsScreenState();
}

class _RecordingsScreenState extends State<RecordingsScreen> {
  final AudioPlayer _player = AudioPlayer();
  StreamSubscription<void>? _completeSub;
  List<File> _files = const [];
  // Path -> length, filled in after the list shows (a file read each).
  final Map<String, Duration> _durations = {};
  bool _loading = true;
  String? _playing;
  // The native plugin answers (Android; iOS once F3 lands).
  bool _echoSupported = false;
  bool _echoBusy = false;
  // The file just rendered: scrolled into view once the list has it.
  String? _newPath;
  final GlobalKey _newKey = GlobalKey();
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _completeSub = _player.onPlayerComplete.listen((_) {
      if (mounted) setState(() => _playing = null);
    });
    _load();
    FileEcho.instance.supported.then((v) {
      if (mounted && v && widget.echoPresets.isNotEmpty) {
        setState(() => _echoSupported = true);
        if (widget.autoAddEcho && !widget.echoRunning) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _addEcho();
          });
        }
      }
    });
  }

  @override
  void dispose() {
    _completeSub?.cancel();
    _player.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    List<File> files = [];
    try {
      final dir = Directory(await AudioEngine.instance.recordingsDir());
      if (await dir.exists()) {
        files = await dir
            .list()
            .where((e) =>
                e is File &&
                (e.path.endsWith('.wav') || e.path.endsWith('.m4a')))
            .cast<File>()
            .toList();
        files.sort((a, b) => _name(b).compareTo(_name(a)));
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _files = files;
      _loading = false;
    });
    _loadDurations(files);
  }

  Future<void> _loadDurations(List<File> files) async {
    AudioPlayer? probe; // m4a only: no header to read by hand
    try {
      for (final f in files) {
        if (_durations.containsKey(f.path)) continue;
        Duration? d;
        try {
          if (f.path.endsWith('.wav')) {
            final raf = await f.open();
            try {
              d = wavDuration(await raf.read(4096), await raf.length());
            } finally {
              await raf.close();
            }
          } else {
            probe ??= AudioPlayer();
            await probe.setSource(DeviceFileSource(f.path));
            d = await probe.getDuration().timeout(const Duration(seconds: 3));
          }
        } catch (_) {}
        if (!mounted) return;
        if (d != null) setState(() => _durations[f.path] = d!);
      }
    } finally {
      probe?.dispose();
    }
  }

  static String _clock(Duration d) {
    final s = (d.inMilliseconds / 1000).round();
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  static String _name(File f) => f.uri.pathSegments.last;

  static String _ext(File f) {
    final n = _name(f);
    final i = n.lastIndexOf('.');
    return i < 0 ? '' : n.substring(i);
  }

  static String _base(File f) {
    final n = _name(f);
    final i = n.lastIndexOf('.');
    return i < 0 ? n : n.substring(0, i);
  }

  static final RegExp _stamp =
      RegExp(r'^(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})(?:_\d+)?$');

  /// Display title: native names (`yyyyMMdd_HHmmss[_N]`) read as
  /// `M월 d일 HH:mm 녹음`; renamed files show their own name.
  static String _title(File f) {
    final base = _base(f);
    final m = _stamp.firstMatch(base);
    if (m == null) return fileEchoTitle(base) ?? base;
    return '${int.parse(m[2]!)}월 ${int.parse(m[3]!)}일 ${m[4]}:${m[5]} 녹음';
  }

  String _subtitle(File f) {
    String size = '';
    String date = '';
    try {
      final st = f.statSync();
      size = '${(st.size / (1024 * 1024)).toStringAsFixed(1)} MB';
      // The title already carries the date unless the file was renamed.
      if (!_stamp.hasMatch(_base(f))) {
        final d = st.modified;
        String two(int v) => v.toString().padLeft(2, '0');
        date =
            '${d.year}.${two(d.month)}.${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
      }
    } catch (_) {}
    final len = _durations[f.path];
    return [if (len != null) _clock(len), date, size]
        .where((s) => s.isNotEmpty)
        .join(' · ');
  }

  void _snack(String msg) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _togglePlay(File f) async {
    try {
      if (_playing == f.path) {
        await _player.stop();
        setState(() => _playing = null);
      } else {
        await _player.stop();
        await _player.play(DeviceFileSource(f.path));
        Analytics.recordingPlay();
        setState(() => _playing = f.path);
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _playing = null);
      _snack('재생할 수 없습니다.');
    }
  }

  Future<void> _addEcho() async {
    if (_echoBusy) return;
    setState(() => _echoBusy = true);
    String? path;
    try {
      if (_playing != null) {
        await _player.stop();
        _playing = null;
      }
      path = await addEchoToFile(context,
          presets: widget.echoPresets, selected: widget.echoSelected);
    } finally {
      if (mounted) setState(() => _echoBusy = false);
    }
    if (path == null || !mounted) return;
    _newPath = path;
    await _load();
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealNew());
    final done = path;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: const Text('에코를 넣은 파일을 만들었어요'),
        duration: const Duration(seconds: 8),
        action: SnackBarAction(
          label: '공유',
          onPressed: () async {
            try {
              await shareRecording(done, 'file_echo');
            } catch (_) {
              if (mounted) _snack('공유할 수 없습니다.');
            }
          },
        ),
      ));
  }

  // By file name: the plugin's path and the directory listing may spell the
  // folder differently, the name is the same.
  bool _isNew(File f) =>
      _newPath != null && _name(f) == _newPath!.split(RegExp(r'[\\/]')).last;

  /// Brings the new row into view. A lazy list has not built a row far off
  /// screen, so first jump to its estimated offset, then align it once built.
  void _revealNew({bool jumped = false}) {
    if (!mounted) return;
    final c = _newKey.currentContext;
    if (c != null) {
      Scrollable.ensureVisible(c, alignment: 0.2);
      return;
    }
    final i = _files.indexWhere(_isNew);
    if (jumped || i < 0 || !_scroll.hasClients) return;
    // Rows are ~ListTile height plus the 10 px separator.
    _scroll.jumpTo((i * 82.0).clamp(0.0, _scroll.position.maxScrollExtent));
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _revealNew(jumped: true));
  }

  Future<void> _stopIfPlaying(File f) async {
    if (_playing == f.path) {
      await _player.stop();
      _playing = null;
    }
  }

  Future<void> _share(File f) async {
    try {
      await shareRecording(f.path, 'list');
    } catch (_) {
      if (mounted) _snack('공유할 수 없습니다.');
    }
  }

  Future<void> _rename(File f) async {
    final ctrl = TextEditingController(text: _base(f));
    final newBase = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('이름 바꾸기'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(suffixText: _ext(f)),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('취소')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text),
              child: const Text('확인')),
        ],
      ),
    );
    ctrl.dispose();
    if (newBase == null || !mounted) return;
    final name = newBase.trim();
    // Path separators / reserved chars would escape the folder or fail on FAT.
    if (name.isEmpty ||
        RegExp(r'[\\/:*?"<>|]').hasMatch(name) ||
        name.startsWith('.') ||
        // `echo_*` marks a rendered file in the list; a rename must not fake it.
        fileEchoNameReserved(name)) {
      _snack('사용할 수 없는 이름입니다.');
      return;
    }
    if (name == _base(f)) return;
    final target =
        File('${f.parent.path}${Platform.pathSeparator}$name${_ext(f)}');
    if (await target.exists()) {
      if (mounted) _snack('같은 이름의 파일이 이미 있습니다.');
      return;
    }
    try {
      await _stopIfPlaying(f);
      await f.rename(target.path);
      Analytics.recordingRename();
    } catch (_) {
      if (mounted) _snack('이름을 바꿀 수 없습니다.');
    }
    await _load();
  }

  Future<void> _delete(File f) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('녹음 삭제'),
        content: Text('${_name(f)} 파일을 삭제하시겠습니까?\n삭제한 녹음은 복구할 수 없습니다.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('취소')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('삭제')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await _stopIfPlaying(f);
      await f.delete();
      Analytics.recordingDelete();
    } catch (_) {
      if (mounted) _snack('삭제할 수 없습니다.');
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final echoEnabled = !widget.echoRunning && !_echoBusy;
    return Scaffold(
      appBar: AppBar(title: const Text('녹음 목록'), centerTitle: true),
      // The empty state carries its own button.
      floatingActionButton: _echoSupported && !_loading && _files.isNotEmpty
          ? FloatingActionButton.extended(
              onPressed: echoEnabled ? _addEcho : null,
              tooltip: widget.echoRunning ? '에코를 멈춘 뒤 쓸 수 있어요' : null,
              icon: const Icon(Icons.library_music_rounded),
              label: const Text('파일에 에코 넣기'),
            )
          : null,
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _files.isEmpty
              ? _EmptyRecordings(
                  onAddEcho: _echoSupported && echoEnabled ? _addEcho : null)
              : ListView.separated(
                  controller: _scroll,
                  padding:
                      EdgeInsets.fromLTRB(16, 8, 16, _echoSupported ? 88 : 24),
                  itemCount: _files.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 10),
                  itemBuilder: (context, i) {
                    final f = _files[i];
                    final playing = _playing == f.path;
                    return Card(
                      key: _isNew(f) ? _newKey : null,
                      margin: EdgeInsets.zero,
                      clipBehavior: Clip.antiAlias,
                      child: ListTile(
                        contentPadding: const EdgeInsets.fromLTRB(12, 6, 0, 6),
                        leading: IconButton.filled(
                          style: IconButton.styleFrom(
                            backgroundColor: playing
                                ? kNeonA
                                : kNeonA.withValues(alpha: 0.18),
                            foregroundColor: Colors.white,
                          ),
                          icon: Icon(playing
                              ? Icons.stop_rounded
                              : Icons.play_arrow_rounded),
                          tooltip: playing ? '정지' : '재생',
                          onPressed: () => _togglePlay(f),
                        ),
                        title: Text(_title(f),
                            style:
                                const TextStyle(fontWeight: FontWeight.w600)),
                        subtitle: Text(_subtitle(f)),
                        onTap: () => _togglePlay(f),
                        // Share is the point of a recording: one tap, not a menu.
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              icon: const Icon(Icons.ios_share_rounded),
                              tooltip: '공유',
                              onPressed: () => _share(f),
                            ),
                            PopupMenuButton<String>(
                              tooltip: '더 보기',
                              onSelected: (v) {
                                switch (v) {
                                  case 'rename':
                                    _rename(f);
                                  case 'delete':
                                    _delete(f);
                                }
                              },
                              itemBuilder: (_) => const [
                                PopupMenuItem(
                                    value: 'rename', child: Text('이름 바꾸기')),
                                PopupMenuItem(
                                    value: 'delete', child: Text('삭제')),
                              ],
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}

class _EmptyRecordings extends StatelessWidget {
  const _EmptyRecordings({this.onAddEcho});

  /// Null hides the "파일에 에코 넣기" button (not supported, or busy).
  final VoidCallback? onAddEcho;

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.mic_none_rounded,
                size: 56, color: kNeonA.withValues(alpha: 0.6)),
            const SizedBox(height: 16),
            Text('저장된 녹음이 없습니다.', style: tt.titleMedium),
            const SizedBox(height: 6),
            Text('노래를 시작한 뒤 녹음 버튼을 눌러 보세요.',
                textAlign: TextAlign.center,
                style: tt.bodyMedium?.copyWith(color: muted)),
            if (onAddEcho != null) ...[
              const SizedBox(height: 20),
              FilledButton.tonalIcon(
                onPressed: onAddEcho,
                icon: const Icon(Icons.library_music_rounded),
                label: const Text('파일에 에코 넣기'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
