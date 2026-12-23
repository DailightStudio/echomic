part of 'home_screen.dart';

enum _MrAction { pick, device }

/// Accompaniment (MR) card on the home screen. Hidden unless the platform
/// engine supports the MR transport.
class _MrCard extends StatefulWidget {
  const _MrCard({required this.controller, this.sideAction});

  final MrController controller;

  /// Sits beside "MR 넣기" while no song is loaded.
  final Widget? sideAction;

  @override
  State<_MrCard> createState() => _MrCardState();
}

class _MrCardState extends State<_MrCard> {
  // Seek position while the thumb is down; the live position is ignored then.
  double? _drag;
  // The song the drag belongs to: a drag does not outlive its song or the player.
  MrItem? _dragItem;
  int _asks = 0; // of the phone's songs, see _openDeviceSongs

  MrController get _c => widget.controller;

  Future<void> _openSheet() async {
    final r = await showModalBottomSheet<Object>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (_) => _MrSheet(controller: _c),
    );
    if (!mounted || r == null) return;
    if (r is MrItem) {
      await _c.load(r);
    } else if (r == _MrAction.pick) {
      await _c.pickFile();
    } else if (r == _MrAction.device) {
      await _openDeviceSongs();
    }
  }

  Future<void> _openDeviceSongs() async {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      await _c.importFromMusicLibrary();
      return;
    }
    final ask = ++_asks;
    // What one ask ran into is not said once the songs were asked for again.
    bool latest() => ask == _asks;
    final d = await _c.deviceSongs();
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    if (d.failed) {
      showNotice(messenger, Notice.message, const Text('음악 목록을 불러오지 못했어요'),
          valid: latest);
      return;
    }
    if (!d.granted) {
      showNotice(
        messenger,
        Notice.choice,
        Text(d.permanentlyDenied
            ? '설정에서 음악 접근을 허용해 주세요'
            : '음악 접근을 허용해야 내 폰 노래를 고를 수 있어요'),
        action: d.permanentlyDenied
            ? const SnackBarAction(label: '설정 열기', onPressed: openAppSettings)
            : null,
        valid: latest,
      );
      return;
    }
    if (d.items.isEmpty) {
      showNotice(messenger, Notice.message, const Text('30초 이상인 노래가 폰에 없어요'),
          valid: latest);
      return;
    }
    final song = await showModalBottomSheet<DeviceSong>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (_) => _DeviceSongsSheet(songs: d.items),
    );
    if (song != null && mounted) await _c.importSong(song);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _c,
      builder: (context, _) {
        final side = widget.sideAction;
        if (!_c.supported) {
          return side == null
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: side);
        }
        if (_c.loaded == null || _c.importing || _c.loading) _drag = null;
        final tt = Theme.of(context).textTheme;
        if (_c.loaded == null && !_c.importing && !_c.loading) {
          return KeyedSubtree(
            key: const Key('mrCard'),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Row(
                children: [
                  Expanded(child: _empty()),
                  if (side != null) ...[
                    const SizedBox(width: 12),
                    Expanded(child: side),
                  ],
                ],
              ),
            ),
          );
        }
        return Panel(
          key: const Key('mrCard'),
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_c.importing)
                _progress('MR을 가져오는 중…', onCancel: _c.cancelImport)
              else if (_c.loading)
                _progress('불러오는 중…')
              else
                ..._player(tt),
            ],
          ),
        );
      },
    );
  }

  Widget _progress(String label, {VoidCallback? onCancel}) => Row(
        children: [
          const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 12),
          Expanded(child: Text(label)),
          if (onCancel != null)
            TextButton(
                key: const Key('mrCancelImport'),
                onPressed: onCancel,
                child: const Text('취소')),
        ],
      );

  Widget _empty() => FilledButton.tonalIcon(
        key: const Key('mrAdd'),
        onPressed: _c.canChange ? _openSheet : null,
        icon: const Icon(Icons.music_note_rounded),
        label: const Text('MR 넣기'),
      );

  List<Widget> _player(TextTheme tt) {
    final cs = Theme.of(context).colorScheme;
    final item = _c.loaded!;
    if (!identical(_dragItem, item)) _drag = null;
    final dur = _c.durationMs;
    final max = dur > 0 ? dur.toDouble() : 1.0;
    final pos = (_drag ?? _c.positionMs.toDouble()).clamp(0.0, max);
    // No span (the peaks' length is nowhere near the track's): no waveform, the plain slider.
    final span = _c.peaks == null ? null : peaksSpan(dur, _c.peaksDurationMs);
    final peaks = span == null ? null : _c.peaks;
    final playing = _c.state == MrPlayState.playing;
    final broken = _c.state == MrPlayState.error;
    return [
      Row(
        children: [
          const _CoverTile(size: 52, radius: 14, colors: kCoverGradient),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('MR 반주', style: tt.bodySmall?.copyWith(color: _kLavender)),
                Text(
                  item.title.isEmpty ? '제목 없음' : item.title,
                  key: const Key('mrTitle'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          IconButton.filled(
            key: const Key('mrPlay'),
            tooltip: playing ? 'MR 일시정지' : 'MR 재생',
            style: IconButton.styleFrom(
              backgroundColor: const Color(0xFFE6D6FF),
              foregroundColor: const Color(0xFF2A1E4A),
              disabledBackgroundColor: kMrPlayDisabled,
              disabledForegroundColor: const Color(0xFF2A1E4A),
              minimumSize: const Size(48, 48),
            ),
            onPressed: _c.canPlay ? (playing ? _c.pause : _c.play) : null,
            icon: Icon(playing ? Icons.pause : Icons.play_arrow),
          ),
          IconButton(
            key: const Key('mrClose'),
            tooltip: 'MR 닫기',
            onPressed: _c.canChange ? _c.close : null,
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      if (broken)
        Text('이 MR은 재생할 수 없어요. 닫고 다른 파일을 골라 주세요',
            key: const Key('mrBroken'),
            style: tt.bodySmall?.copyWith(color: cs.error))
      else if (!_c.running)
        Text('먼저 시작을 눌러 주세요',
            key: const Key('mrStartHint'),
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
      const SizedBox(height: 8),
      Semantics(
        label: '재생 위치',
        value: '${formatMmSs(pos.round())} / ${formatMmSs(dur)}',
        child: SizedBox(
          height: peaks != null ? 56 : 48,
          child: Stack(
            children: [
              if (peaks != null)
                Positioned.fill(
                  child: ExcludeSemantics(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 9),
                      child: CustomPaint(
                        painter: WaveformPainter(
                          peaks: peaks,
                          progress: pos / max,
                          span: span!,
                          unplayed: kTrackOff,
                          unplayedEdge: kTrackEdge,
                          playhead: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              Positioned.fill(
                child: SliderTheme(
                  data: peaks != null
                      ? SliderTheme.of(context).copyWith(
                          trackHeight: 56,
                          trackShape: const RoundedRectSliderTrackShape(),
                          activeTrackColor: Colors.transparent,
                          inactiveTrackColor: Colors.transparent,
                          thumbShape: SliderComponentShape.noThumb,
                          overlayShape: SliderComponentShape.noOverlay,
                        )
                      : SliderTheme.of(context).copyWith(trackHeight: 4),
                  child: Slider(
                    value: pos,
                    min: 0,
                    max: max,
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    onChanged: dur > 0 && !broken
                        ? (v) => setState(() {
                              _drag = v;
                              _dragItem = item;
                            })
                        : null,
                    onChangeEnd: (v) {
                      setState(() => _drag = null);
                      _c.seek(v.round());
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9),
          // Half the row each, and smaller rather than past the edge (large text in a narrow window).
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              for (final (time, style) in [
                (
                  pos.round(),
                  tt.bodySmall
                      ?.copyWith(color: _kLavender, fontWeight: FontWeight.w700)
                ),
                (dur, tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
              ])
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(formatMmSs(time), style: style),
                  ),
                ),
            ],
          ),
        ),
      ),
      _SliderTile(
        label: 'MR 볼륨',
        value: _c.volume,
        min: 0,
        max: 1,
        valueLabel: '${(_c.volume * 100).round()}%',
        onChanged: _c.setVolume,
        onChangeEnd: (_) => _c.saveVolume(),
      ),
      // Said before the singer finds out at second 60 (an owner or a take that starts in a trial has no cap).
      if (!Premium.entitled) ...[
        const Divider(height: 16),
        Row(
          children: [
            const ExcludeSemantics(
                child: Icon(Icons.schedule_rounded, size: 18, color: kPremium)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(kMrFreeCapNote,
                  key: const Key('mrFreeCapNote'),
                  style: tt.bodyMedium?.copyWith(color: kPremium)),
            ),
          ],
        ),
      ],
    ];
  }
}

/// "MR 넣기": sources and the recent list (tap to load, swipe or long press to delete, with undo).
class _MrSheet extends StatefulWidget {
  const _MrSheet({required this.controller});

  final MrController controller;

  @override
  State<_MrSheet> createState() => _MrSheetState();
}

class _MrSheetState extends State<_MrSheet> {
  MrController get controller => widget.controller;

  @override
  void dispose() {
    // The sheet is closed: what was deleted last can no longer be undone.
    controller.commitDelete();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final items = controller.library.items;
        // useSafeArea only covers the top: keep the last line off the gesture bar.
        return SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Semantics(
                          header: true,
                          child: Text('MR 넣기',
                              style: tt.headlineSmall
                                  ?.copyWith(fontWeight: FontWeight.w800)),
                        ),
                      ),
                      const SheetCloseButton(),
                    ],
                  ),
                ),
                Panel(
                  padding: EdgeInsets.zero,
                  margin: const EdgeInsets.symmetric(horizontal: 16),
                  child: Material(
                    type: MaterialType.transparency,
                    borderRadius: BorderRadius.circular(kRadiusPanel),
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: [
                        ListTile(
                          key: const Key('mrPickFile'),
                          leading: const Icon(Icons.folder_open_outlined,
                              color: _kLavender),
                          title: const Text('파일에서 고르기'),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => Navigator.pop(context, _MrAction.pick),
                        ),
                        const Divider(height: 1, indent: 16, endIndent: 16),
                        ListTile(
                          key: const Key('mrPickDevice'),
                          leading: const Icon(Icons.music_note_rounded,
                              color: _kLavender),
                          title: const Text('내 폰 노래'),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => Navigator.pop(context, _MrAction.device),
                        ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
                  child: Text('MR 파일은 이 폰 안에만 저장돼요',
                      style:
                          tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                ),
                if (controller.library.overSizeHint)
                  Padding(
                    key: const Key('mrSizeHint'),
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                    child: Text(
                      '저장된 MR이 ${(controller.library.totalBytes / (1 << 30)).toStringAsFixed(1)} GB예요. '
                      '안 쓰는 MR은 옆으로 밀어서 지워 주세요',
                      style: tt.bodySmall?.copyWith(color: cs.error),
                    ),
                  ),
                const Divider(height: 1, indent: 20, endIndent: 20),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
                  child: Text('최근 MR',
                      style: tt.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700)),
                ),
                if (items.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                    child: Text('아직 불러온 MR이 없어요',
                        style: tt.bodyMedium
                            ?.copyWith(color: cs.onSurfaceVariant)),
                  )
                else
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [for (final it in items) _row(context, it)],
                    ),
                  ),
                if (controller.pendingDelete != null)
                  _undoBar(context, controller.pendingDelete!),
              ],
            ));
      },
    );
  }

  // In the sheet, not a snackbar: the sheet covers the bottom of the screen, where a snackbar would sit.
  Widget _undoBar(BuildContext context, MrItem it) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('mrUndoBar'),
        margin: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(16),
        ),
        padding: const EdgeInsets.fromLTRB(20, 4, 8, 4),
        child: Row(
          children: [
            Expanded(
              child: Text("'${it.title.isEmpty ? '제목 없음' : it.title}' 삭제했어요",
                  maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            TextButton.icon(
              key: const Key('mrUndoDelete'),
              icon: const Icon(Icons.undo_rounded, size: 18),
              label: const Text('실행 취소'),
              onPressed: controller.undoDelete,
            ),
          ],
        ),
      ),
    );
  }

  // Swiping is not reachable with a screen reader: a long press asks the same.
  Future<void> _confirmDelete(BuildContext context, MrItem it) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(it.title.isEmpty ? '제목 없음' : it.title,
            maxLines: 2, overflow: TextOverflow.ellipsis),
        content: const Text('이 MR을 지울까요? 바로 되돌릴 수 있어요'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('취소')),
          TextButton(
              key: const Key('mrDeleteConfirm'),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('지우기')),
        ],
      ),
    );
    if (yes == true) await controller.deleteItem(it);
  }

  Widget _row(BuildContext context, MrItem it) {
    final isLoaded = controller.loaded?.file == it.file;
    final cs = Theme.of(context).colorScheme;
    final tile = ListTile(
      key: ValueKey('mrItem:${it.file}'),
      leading: _CoverTile(
        size: 48,
        radius: 12,
        colors: mrCoverColors(it.file),
        icon: isLoaded ? Icons.check_rounded : Icons.music_note_rounded,
      ),
      title: Text(it.title.isEmpty ? '제목 없음' : it.title,
          maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(formatMmSs(it.durationMs)),
      trailing: isLoaded
          ? null
          : PopupMenuButton<int>(
              key: ValueKey('mrMore:${it.file}'),
              tooltip: '더 보기',
              icon: const Icon(Icons.more_vert_rounded),
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: 0,
                  child: Row(
                    children: [
                      Icon(Icons.delete_outline_rounded, color: cs.error),
                      const SizedBox(width: 12),
                      Text('삭제', style: TextStyle(color: cs.error)),
                    ],
                  ),
                ),
              ],
              onSelected: (_) => _confirmDelete(context, it),
            ),
      onTap: () => Navigator.pop(context, it),
      onLongPress: controller.loaded?.file == it.file
          ? null
          : () => _confirmDelete(context, it),
    );
    // The loaded file is in use: close it first, then delete.
    if (isLoaded) return tile;
    return Dismissible(
      key: ValueKey('mrDismiss:${it.file}'),
      direction: DismissDirection.endToStart,
      background: Container(
        color: Theme.of(context).colorScheme.errorContainer,
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        child: const Icon(Icons.delete_outline),
      ),
      onDismissed: (_) => controller.deleteItem(it),
      child: tile,
    );
  }
}

const Color _kLavender = Color(0xFFC9A8FF);

const List<List<Color>> _kCoverPresets = [
  kCoverGradient,
  [Color(0xFF6C8EE0), Color(0xFF4A5BA8)],
  [Color(0xFFF08A7A), Color(0xFFB5577A)],
  [Color(0xFF3FB5A8), Color(0xFF3A6A9E)],
];

/// The cover colours of an MR: picked by a stable hash of its [file], not its
/// place in the list, so deleting another MR does not recolour the rest.
@visibleForTesting
List<Color> mrCoverColors(String file) {
  var h = 0;
  for (final c in file.codeUnits) {
    h = (h * 31 + c) & 0x7fffffff;
  }
  return _kCoverPresets[h % _kCoverPresets.length];
}

/// Gradient cover square (the mockups' album art) with a centred icon.
class _CoverTile extends StatelessWidget {
  const _CoverTile({
    required this.size,
    required this.radius,
    required this.colors,
    this.icon = Icons.album_rounded,
  });

  final double size;
  final double radius;
  final List<Color> colors;
  final IconData icon;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: colors),
            borderRadius: BorderRadius.circular(radius),
          ),
          child: Icon(icon, color: Colors.white, size: size * 0.54),
        ),
      );
}

/// Phone songs (Android MediaStore), searchable by title or artist.
class _DeviceSongsSheet extends StatefulWidget {
  const _DeviceSongsSheet({required this.songs});

  final List<DeviceSong> songs;

  @override
  State<_DeviceSongsSheet> createState() => _DeviceSongsSheetState();
}

class _DeviceSongsSheetState extends State<_DeviceSongsSheet> {
  String _q = '';

  @override
  Widget build(BuildContext context) {
    final q = _q.trim().toLowerCase();
    final shown = q.isEmpty
        ? widget.songs
        : [
            for (final s in widget.songs)
              if (s.title.toLowerCase().contains(q) ||
                  s.artist.toLowerCase().contains(q))
                s,
          ];
    return Padding(
      padding:
          EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: TextField(
              key: const Key('mrSongSearch'),
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: '제목이나 가수로 찾기',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              onChanged: (v) => setState(() => _q = v),
            ),
          ),
          if (shown.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: Text('찾는 노래가 없어요')),
            )
          else
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: shown.length,
                itemBuilder: (_, i) {
                  final s = shown[i];
                  return ListTile(
                    key: ValueKey('mrSong:${s.id}'),
                    title: Text(s.title.isEmpty ? '제목 없음' : s.title,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                        '${s.artist.isEmpty ? '' : '${s.artist} · '}${formatMmSs(s.durationMs)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    onTap: () => Navigator.pop(context, s),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}
