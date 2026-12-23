import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'analytics.dart';
import 'audio_engine.dart';
import 'mr_import.dart';
import 'mr_player.dart';
import 'waveform.dart';

const String kMrIndexKey = 'mrIndex';
const String kMrVolumeKey = 'mrVolume';

/// File names deleted from the list whose file is still on disk (the undo window). Written before the list
/// changes: if the app dies in the window, the next [MrController.init] deletes these files instead of
/// adopting them back as new MRs.
const String kMrPendingDeleteKey = 'mrPendingDelete';
const double kMrDefaultVolume = 0.8;

/// Above this many bytes in app storage the picker sheet suggests deleting.
const int kMrSizeHintBytes = 1024 * 1024 * 1024;

/// A take in which the MR played is saved only this long without Premium. Singing along (playback, seek,
/// volume, monitoring) stays free and unlimited: only the saved recording is cut. A take that started
/// entitled (an owner, a trial running) is never cut, even if the trial ends during it. Not shared with
/// `kFileEchoFreeSeconds` (file echo's free input length): two products that may be priced apart.
const int kMrFreeRecordSeconds = 60;

/// Stop reason of a take cut at [kMrFreeRecordSeconds] (`record_stop.reason`).
const String kMrFreeCapReason = 'mr_free_cap';

/// What the user is told when a take was cut at [kMrFreeRecordSeconds].
const String kMrFreeCapMessage =
    '반주가 들어간 녹음은 무료로 $kMrFreeRecordSeconds초까지 저장돼요';

/// [kMrFreeCapMessage] for where it would be drawn small.
const String kMrFreeCapShort = '반주 녹음 무료 $kMrFreeRecordSeconds초까지';

/// The one line on the MR card that tells a free user about [kMrFreeRecordSeconds] before it is reached.
const String kMrFreeCapNote = '무료 녹음은 $kMrFreeRecordSeconds초까지';

/// True when the take in progress has to be cut now: the MR played in it, it is [elapsed] long and the take
/// is not [entitled]. The caller passes the entitlement the take started with (or one gained since), not
/// the live clock: a trial that ends mid-take must not cut the take without warning.
bool mrFreeCapReached(
        {required bool mrPlayed,
        required Duration elapsed,
        required bool entitled}) =>
    mrPlayed &&
    !entitled &&
    elapsed >= const Duration(seconds: kMrFreeRecordSeconds);

/// "mm:ss"; minutes are not wrapped at 60 (a 75 minute file is "75:00").
String formatMmSs(int ms) {
  final total = (ms < 0 ? 0 : ms) ~/ 1000;
  final m = total ~/ 60;
  final s = total % 60;
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

String _baseName(String path) => path.split(RegExp(r'[\\/]')).last;

String _extOf(String path) {
  final name = _baseName(path);
  final i = name.lastIndexOf('.');
  if (i < 0 || i == name.length - 1) return 'unknown';
  final ext = name.substring(i + 1).toLowerCase();
  return ext.length <= 8 && RegExp(r'^[a-z0-9]+$').hasMatch(ext)
      ? ext
      : 'unknown';
}

/// One MR in the recent list.
class MrItem {
  const MrItem({
    required this.file,
    required this.title,
    required this.durationMs,
    required this.addedAt,
    required this.lastUsedAt,
    this.bytes = 0,
    this.decoded = false,
  });

  final String file;
  final String title;
  final int durationMs;
  final int addedAt; // ms since epoch
  final int lastUsedAt;
  final int bytes;

  /// [durationMs] was counted by a whole decode and the import's sidecar has it too: it is the length, and a
  /// load is told so. False: it is what the container said at import, an estimate.
  final bool decoded;

  MrItem copyWith(
          {String? file, int? lastUsedAt, int? durationMs, bool? decoded}) =>
      MrItem(
        file: file ?? this.file,
        title: title,
        durationMs: durationMs ?? this.durationMs,
        addedAt: addedAt,
        lastUsedAt: lastUsedAt ?? this.lastUsedAt,
        bytes: bytes,
        decoded: decoded ?? this.decoded,
      );

  Map<String, Object> toJson() => {
        'file': file,
        'title': title,
        'durationMs': durationMs,
        'addedAt': addedAt,
        'lastUsedAt': lastUsedAt,
        'bytes': bytes,
        'decoded': decoded,
      };

  static MrItem? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final file = raw['file'];
    if (file is! String || file.isEmpty) return null;
    int n(String k) => (raw[k] as num?)?.toInt() ?? 0;
    return MrItem(
      file: file,
      title: (raw['title'] as String?) ?? '',
      durationMs: n('durationMs'),
      addedAt: n('addedAt'),
      lastUsedAt: n('lastUsedAt'),
      bytes: n('bytes'),
      decoded: raw['decoded'] == true,
    );
  }
}

/// The recent-MR list, kept in prefs (`mrIndex`). The files themselves live in
/// app storage; [reconcile] keeps the two in step.
class MrLibrary {
  MrLibrary({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  List<MrItem> _items = [];

  /// Most recently used first.
  List<MrItem> get items => List.unmodifiable(_items);

  int get totalBytes => _items.fold(0, (a, b) => a + b.bytes);

  bool get overSizeHint => totalBytes > kMrSizeHintBytes;

  int get _nowMs => _now().millisecondsSinceEpoch;

  void _sort() => _items.sort((a, b) {
        final c = b.lastUsedAt.compareTo(a.lastUsedAt);
        return c != 0 ? c : b.addedAt.compareTo(a.addedAt);
      });

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(kMrIndexKey);
    final out = <MrItem>[];
    if (raw != null) {
      try {
        final list = jsonDecode(raw);
        if (list is List) {
          for (final m in list) {
            final it = MrItem.fromJson(m);
            if (it != null) out.add(it);
          }
        }
      } catch (e) {
        debugPrint('mr index unreadable: $e');
      }
    }
    _items = out;
    _sort();
  }

  Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(
        kMrIndexKey, jsonEncode([for (final i in _items) i.toJson()]));
  }

  /// Matches [native] (the files really in app storage) against the index by
  /// file name: entries without a file are dropped, files without an entry are
  /// added (an import whose event was lost), and the path is refreshed because
  /// an iOS container path can change between launches. True if anything changed.
  Future<bool> reconcile(List<MrFile> native) async {
    final byName = {for (final f in native) _baseName(f.file): f};
    final kept = <MrItem>[];
    final seen = <String>{};
    for (final it in _items) {
      final name = _baseName(it.file);
      final f = byName[name];
      if (f == null || !seen.add(name)) continue;
      kept.add(f.file == it.file ? it : it.copyWith(file: f.file));
    }
    final now = _nowMs;
    for (final f in native) {
      if (seen.contains(_baseName(f.file))) continue;
      kept.add(_fromFile(f, now));
    }
    final changed = kept.length != _items.length ||
        [for (final i in kept) i.file].join('|') !=
            [for (final i in _items) i.file].join('|');
    _items = kept;
    _sort();
    if (changed) await _save();
    return changed;
  }

  MrItem _fromFile(MrFile f, int now) => MrItem(
        file: f.file,
        title: f.title,
        durationMs: f.durationMs,
        addedAt: now,
        lastUsedAt: now,
        bytes: f.bytes,
        decoded: f.decoded,
      );

  /// Adds (or refreshes) an imported file and marks it as just used.
  Future<MrItem> add(MrFile f) async {
    final now = _nowMs;
    final name = _baseName(f.file);
    final old = _items.indexWhere((i) => _baseName(i.file) == name);
    final item = _fromFile(f, now);
    if (old >= 0) {
      _items[old] = item;
    } else {
      _items.add(item);
    }
    _sort();
    await _save();
    return item;
  }

  Future<void> touch(String file) async {
    final i = _items.indexWhere((e) => e.file == file);
    if (i < 0) return;
    _items[i] = _items[i].copyWith(lastUsedAt: _nowMs);
    _sort();
    await _save();
  }

  /// The entry of [file] as it is stored now (an [MrItem] a caller holds can be older than its length).
  MrItem? find(String file) {
    for (final e in _items) {
      if (e.file == file) return e;
    }
    return null;
  }

  /// Replaces the length the import stored (the container's estimate) with the one a whole decode counted.
  /// [decoded]: the sidecar has it too (see [MrItem.decoded]). True if anything changed.
  Future<bool> setDuration(String file, int ms, {required bool decoded}) async {
    final i = _items.indexWhere((e) => e.file == file);
    if (i < 0 || ms <= 0) return false;
    final it = _items[i];
    if (it.durationMs == ms && it.decoded == decoded) return false;
    _items[i] = it.copyWith(durationMs: ms, decoded: decoded);
    await _save();
    return true;
  }

  Future<void> remove(String file) async {
    _items.removeWhere((e) => e.file == file);
    await _save();
  }

  /// Puts back an item that [remove] took out, in its place by last use.
  Future<void> restore(MrItem item) async {
    if (_items.any((e) => e.file == item.file)) return;
    _items.add(item);
    _sort();
    await _save();
  }
}

/// Where an import came from (analytics `mr_src`).
enum MrSrc { pick, device, share, open }

/// What stays true of the messages below once there is nothing to wait for.
const kMrListed = 'MR을 목록에 담았어요';

/// Messages of an import that waits, see [MrController.stillTrue].
const _kLoadAfterTake = '$kMrListed. 녹음이 끝나면 불러올 수 있어요';
const _kLoadLater = '$kMrListed. 지금 하는 일이 끝나면 불러올 수 있어요';

/// The MR card's state: library, the loaded file, live transport and imports.
/// Position and state arrive in the engine's `level` events ([onLevel]); other
/// engine events go through [onMrEvent]; share / open-with imports arrive on
/// the import event channel.
class MrController extends ChangeNotifier {
  /// The engine can play an MR on this device (set by [init]). The Premium sheet lists the MR perk only then
  /// (iOS keeps the MR hidden in release builds until its spike passes).
  static bool available = false;

  MrController(
      {MrLibrary? library,
      MrPlayer? player,
      MrImport? importer,
      PeaksClient? peaks})
      : library = library ?? MrLibrary(),
        _player = player ?? MrPlayer.instance,
        _import = importer ?? MrImport.instance,
        _peaks = peaks ?? PeaksClient.instance;

  final MrLibrary library;
  final MrPlayer _player;
  final MrImport _import;
  final PeaksClient _peaks;

  /// Shown by the owner as a snackbar.
  void Function(String message)? onMessage;

  bool supported = false;
  MrItem? loaded;

  /// The loudness outline of [loaded] ([kPeakCount] bytes), null while it computes or when it failed.
  Uint8List? peaks;

  /// Length of the decoded audio [peaks] were taken from (a VBR file's container estimate can differ).
  int peaksDurationMs = 0;
  MrPlayState state = MrPlayState.none;
  int positionMs = 0;
  int durationMs = 0;
  double volume = kMrDefaultVolume;
  bool running = false;
  bool recording = false;
  bool importing = false;
  bool loading = false;
  AudioOutput output = AudioOutput.other;

  /// The MR played while the output was the speaker in this session: its bleed
  /// can steer the pitch detector, so the session gets no score.
  bool speakerTainted = false;
  bool _playLogged = false;
  bool _playedInTake = false;
  bool _disposed = false;
  StreamSubscription<Map<String, dynamic>>? _importSub;

  bool get busy => importing || loading;

  /// Load, close, import: nothing changes while a recording holds the MR.
  bool get canChange => !recording && !busy;

  Future<void> init() async {
    final native = await _player.supported;
    if (_disposed) return;
    if (!native) {
      notifyListeners();
      return;
    }
    // The library is best effort: whatever fails here, the volume, the leftover
    // unload and the share-in subscription below still happen.
    try {
      final p = await SharedPreferences.getInstance();
      volume = (p.getDouble(kMrVolumeKey) ?? kMrDefaultVolume).clamp(0.0, 1.0);
      await library.load();
      // A failed listing (null) says nothing about the files: keep the index.
      var files = await _import.list();
      // Files deleted just before the app died are removed now, not adopted back.
      if (files != null) files = await _finishPendingDeletes(files, p);
      if (files != null) await library.reconcile(files);
    } catch (e) {
      debugPrint('mr init: $e');
    }
    // A native MR left from an earlier Dart state would still be mixed into
    // recordings while the card shows nothing.
    if ((await _player.state()).state != MrPlayState.none) {
      await _player.unload();
    }
    await _player.setVolume(volume);
    if (_disposed) return;
    _importSub = _import.events.listen(_onImportEvent, onError: (Object e) {
      debugPrint('mr import events: $e');
    });
    supported = true; // the card shows only once everything is set up
    available = true;
    notifyListeners();
  }

  // Async native replies can land after the screen is gone.
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    final l = loaded;
    if (l != null) unawaited(_peaks.cancel(l.file));
    _importSub?.cancel();
    super.dispose();
  }

  void _say(String m) => onMessage?.call(m);

  /// Whether [message] (from [onMessage]) still holds: one that says to wait
  /// for something does not once that is over.
  bool stillTrue(String message) => switch (message) {
        _kLoadAfterTake => recording,
        _kLoadLater => !canChange,
        _ => true,
      };

  // ---- session / engine events -------------------------------------------

  void setRunning(bool r) {
    if (r == running) return;
    running = r;
    if (r) {
      _playLogged = false;
      speakerTainted = false;
    } else if (state == MrPlayState.playing) {
      state = MrPlayState.paused; // native pauses the MR with the session
    }
    notifyListeners();
  }

  /// The MR was playing at some point of the current (or just ended) take.
  /// Valid until the next take starts.
  bool get playedInTake => _playedInTake;

  void setRecording(bool r) {
    if (r == recording) return;
    recording = r;
    if (r) _playedInTake = state == MrPlayState.playing;
    notifyListeners();
  }

  void onRoute(AudioOutput o) {
    output = o;
    if (o == AudioOutput.speaker && state == MrPlayState.playing) {
      speakerTainted = true;
    }
  }

  /// `mrPos` / `mrState` ride on every level event while an MR is loaded.
  /// Native leaves `mrState` out when nothing is loaded (state 0), e.g. after a
  /// failed load or an engine-side unload: the card must drop the song too.
  void onLevel(Map<String, dynamic> e) {
    if (loaded == null || loading) return; // a load in flight settles itself
    final s = (e['mrState'] as num?)?.toInt();
    if (s == null) {
      _clearLoaded();
      notifyListeners();
      return;
    }
    final st = MrPlayer.parseState(s);
    final pos = (e['mrPos'] as num?)?.toInt() ?? positionMs;
    final moved = (pos - positionMs).abs() >= 250;
    if (st == state && !moved) return;
    state = st;
    if (recording && st == MrPlayState.playing) _playedInTake = true;
    positionMs = pos;
    notifyListeners();
  }

  /// `{type: mr, ...}`: focus loss pauses, a decoder error or an unsupported
  /// rate leaves the file loaded but unplayable, `durationMs` is the length of
  /// the loaded file now that the player decoded it to its end.
  void onMrEvent(Map<String, dynamic> e) {
    final err = e['error'] as String?;
    final ms = (e['durationMs'] as num?)?.toInt() ?? 0;
    if (ms > 0) {
      final l = loaded;
      if (l == null) return;
      _setLength(l, ms);
      notifyListeners();
    } else if (err != null) {
      if (loaded == null) return;
      state = MrPlayState.error;
      notifyListeners();
      _say(_loadMessage(err));
    } else if (e['state'] == 'paused' && state == MrPlayState.playing) {
      state = MrPlayState.paused;
      notifyListeners();
    }
  }

  // ---- transport ---------------------------------------------------------

  String _loadMessage(String? err) => switch (err) {
        'unsupportedRate' => '이 파일은 샘플레이트가 너무 높아서 쓸 수 없어요',
        'recording' => '녹음 중에는 MR을 바꿀 수 없어요',
        _ => '이 파일은 재생할 수 없어요',
      };

  void _clearLoaded() {
    final l = loaded;
    if (l != null) unawaited(_peaks.cancel(l.file));
    peaks = null;
    peaksDurationMs = 0;
    loaded = null;
    state = MrPlayState.none;
    positionMs = 0;
    durationMs = 0;
  }

  Future<bool> load(MrItem item) async {
    if (!canChange) {
      if (recording) _say(_loadMessage('recording'));
      return false;
    }
    return _load(item);
  }

  /// [load] without the busy check (a user import loads its own result).
  Future<bool> _load(MrItem item) async {
    loading = true;
    notifyListeners();
    try {
      // The length as it is stored now: [item] can be a copy from before its length was counted.
      final stored = library.find(item.file) ?? item;
      final known = stored.decoded && stored.durationMs > 0;
      final r = await _player.load(item.file,
          durationMs: stored.durationMs, decoded: known);
      if (!r.ok) {
        // Native unloads the old song before it decodes the new one; only the
        // `recording` refusal leaves it in place.
        if (r.error != 'recording') _clearLoaded();
        _say(_loadMessage(r.error));
        return false;
      }
      // The old song (and its peaks) stays until the new one is in: a refused load keeps it playing.
      final old = loaded;
      if (old != null && old.file != item.file) {
        unawaited(_peaks.cancel(old.file));
        peaks = null;
        peaksDurationMs = 0;
      }
      loaded = item;
      state = MrPlayState.paused;
      positionMs = 0;
      // A length a whole decode counted is the length. Without one the answer's is all there is: the
      // container's, provisional until the peaks pass or the player has been through the file.
      final d = r.durationMs ?? 0;
      durationMs = known || d <= 0 ? stored.durationMs : d;
      await _player.setVolume(volume);
      await library.touch(item.file);
      unawaited(_fetchPeaks(item));
      return true;
    } finally {
      loading = false;
      notifyListeners();
    }
  }

  /// Asked after the engine loaded the song, so the peaks decoder never races its prebuffer.
  Future<void> _fetchPeaks(MrItem item) async {
    final p = await _peaks.forFile(item.file);
    if (p == null || _disposed || !identical(loaded, item)) return;
    peaks = p.values;
    peaksDurationMs = p.durationMs;
    // A whole decode counted the frames: that is the length (a partial one only got so far).
    if (p.complete && p.durationMs > 0) {
      _setLength(item, p.durationMs);
      unawaited(_player.setDuration(item.file, p.durationMs));
    }
    notifyListeners();
  }

  /// The length of [item], the loaded song, counted from its decoded audio (by the peaks pass, or by the player
  /// reaching the end). What the import stored and what the load answered is the container's estimate, which
  /// can be twice or a fraction of the audio: this replaces it on the card, in the list and in the import's
  /// sidecar, so that there is one length.
  void _setLength(MrItem item, int ms) {
    durationMs = ms;
    unawaited(() async {
      final stored = library.find(item.file);
      if (stored == null || (stored.decoded && stored.durationMs == ms)) return;
      // The sidecar first: the list marks the length as decoded only once it is written there too. A write
      // that failed leaves it unmarked, so it is made again the next time the length is counted (the next
      // load), in this run of the app or a later one.
      final written = await _import.setDuration(item.file, ms);
      await library.setDuration(item.file, ms, decoded: written);
    }());
  }

  Future<void> close() async {
    if (loaded == null || !canChange) return;
    if (await _player.unload()) {
      _clearLoaded();
      notifyListeners();
    } else {
      _say(_loadMessage('recording'));
    }
  }

  bool get canPlay =>
      running && loaded != null && state != MrPlayState.error && !loading;

  Future<bool> play() async {
    if (!canPlay) return false;
    if (state == MrPlayState.ended) {
      await _player.seek(0);
      positionMs = 0;
    }
    if (!await _player.play()) {
      _say('재생하지 못했어요');
      return false;
    }
    state = MrPlayState.playing;
    if (recording) _playedInTake = true;
    if (output == AudioOutput.speaker) speakerTainted = true;
    if (!_playLogged) {
      _playLogged = true;
      Analytics.mrPlay(output.name);
    }
    notifyListeners();
    return true;
  }

  Future<void> pause() async {
    if (state != MrPlayState.playing) return;
    state = MrPlayState.paused;
    notifyListeners();
    await _player.pause();
  }

  Future<void> seek(int ms) async {
    if (loaded == null) return;
    final max = durationMs > 0 ? durationMs : ms;
    positionMs = ms.clamp(0, max);
    if (state == MrPlayState.ended) state = MrPlayState.paused;
    notifyListeners();
    await _player.seek(positionMs);
  }

  void setVolume(double v) {
    volume = v.clamp(0.0, 1.0);
    notifyListeners();
    _player.setVolume(volume);
  }

  Future<void> saveVolume() async {
    final p = await SharedPreferences.getInstance();
    await p.setDouble(kMrVolumeKey, volume);
  }

  // ---- library -----------------------------------------------------------

  MrItem? _pendingDelete;
  // Names of every file still on disk after its row was deleted (the pending one, and one whose delete is
  // being finished): mirrored in prefs under [kMrPendingDeleteKey].
  final Set<String> _pendingNames = {};

  /// The item taken off the list that [undoDelete] can still bring back; its file waits for [commitDelete].
  MrItem? get pendingDelete => _pendingDelete;

  Future<void> _savePending() async {
    final p = await SharedPreferences.getInstance();
    if (_pendingNames.isEmpty) {
      await p.remove(kMrPendingDeleteKey);
    } else {
      await p.setStringList(kMrPendingDeleteKey, _pendingNames.toList());
    }
  }

  /// Deletes (and forgets) what an earlier run left in the undo window. Returns [files] without them, so
  /// [MrLibrary.reconcile] does not adopt them. A file that could not be deleted stays listed in prefs and
  /// out of the library.
  Future<List<MrFile>> _finishPendingDeletes(
      List<MrFile> files, SharedPreferences p) async {
    final names = p.getStringList(kMrPendingDeleteKey) ?? const <String>[];
    if (names.isEmpty) return files;
    _pendingNames.clear();
    final out = <MrFile>[];
    for (final f in files) {
      if (!names.contains(_baseName(f.file))) {
        out.add(f);
      } else if (!await _import.delete(f.file)) {
        _pendingNames.add(_baseName(f.file));
      }
    }
    await _savePending();
    return out;
  }

  /// Takes [item] off the list at once. Its file is kept until [commitDelete] (the picker sheet closing, the
  /// app going to the background, or the next delete), so [undoDelete] has something to bring back.
  Future<void> deleteItem(MrItem item) async {
    if (loaded?.file == item.file) return;
    final earlier = _pendingDelete;
    _pendingDelete = item;
    _pendingNames.add(_baseName(item.file));
    // The removal from the list is synchronous: a swiped row has to be gone in the same frame.
    final saving = _savePending(); // issued before the list is saved without it
    final removing = library.remove(item.file);
    notifyListeners();
    await saving;
    if (earlier != null) await _deleteFile(earlier);
    await removing;
  }

  Future<void> _deleteFile(MrItem item) async {
    _peaks.forget(item.file);
    await _import.delete(item.file);
    _pendingNames.remove(_baseName(item.file));
    await _savePending();
  }

  Future<void> undoDelete() async {
    final item = _pendingDelete;
    if (item == null) return;
    _pendingDelete = null;
    _pendingNames.remove(_baseName(item.file));
    await _savePending();
    await library.restore(item);
    notifyListeners();
  }

  /// Deletes the file of the pending delete for good. Quiet by default: it runs while the sheet closes. The
  /// app going to the background commits too ([notify]: the undo bar goes).
  Future<void> commitDelete({bool notify = false}) async {
    final item = _pendingDelete;
    if (item == null) return;
    _pendingDelete = null;
    if (notify) notifyListeners();
    await _deleteFile(item);
  }

  // ---- import ------------------------------------------------------------

  bool _begin() {
    if (!canChange) return false;
    importing = true;
    notifyListeners();
    return true;
  }

  void _end() {
    importing = false;
    notifyListeners();
  }

  Future<void> pickFile() async {
    if (!_begin()) return;
    try {
      await _handle(await _import.pick(), MrSrc.pick);
    } finally {
      _end();
    }
  }

  /// Android: lists phone songs (asks for the permission); logs a denial.
  Future<DeviceSongs> deviceSongs() async {
    final d = await _import.deviceSongs();
    if (d.failed) {
      Analytics.mrImport(MrSrc.device.name, 'unreadable', 'unknown');
    } else if (!d.granted) {
      Analytics.mrImport(MrSrc.device.name, 'denied', 'unknown');
    }
    return d;
  }

  Future<void> importSong(DeviceSong song) async {
    if (!_begin()) return;
    try {
      await _handle(await _import.importDeviceSong(song.id), MrSrc.device);
    } finally {
      _end();
    }
  }

  /// iOS: the system music picker imports the chosen song itself.
  Future<void> importFromMusicLibrary() async {
    if (!_begin()) return;
    try {
      final d = await _import.deviceSongs();
      if (d.failed) {
        Analytics.mrImport(MrSrc.device.name, 'unreadable', 'unknown');
        _say('음악 목록을 불러오지 못했어요');
        return;
      }
      if (!d.granted) {
        Analytics.mrImport(MrSrc.device.name, 'denied', 'unknown');
        _say('설정에서 음악 접근을 허용해 주세요');
        return;
      }
      await _handle(d.imported, MrSrc.device);
    } finally {
      _end();
    }
  }

  Future<void> cancelImport() => _import.cancelImport();

  Future<void> _onImportEvent(Map<String, dynamic> e) async {
    final src =
        defaultTargetPlatform == TargetPlatform.iOS ? MrSrc.open : MrSrc.share;
    try {
      if (e['type'] == 'imported') {
        await _handle(MrImportResult.ok(MrFile.fromMap(e)), src);
      } else if (e['type'] == 'import_error') {
        await _handle(
            MrImportResult.fail((e['code'] as String?) ?? 'unreadable'), src);
      }
    } catch (err) {
      debugPrint('mr import event: $err');
    }
  }

  static String resultCode(String? error) => switch (error) {
        null => 'ok',
        'cancelled' => 'cancel',
        'no_space' => 'no_space',
        'drm' => 'drm',
        'permission' => 'denied',
        _ => 'unreadable',
      };

  String? _errorMessage(String error) => switch (error) {
        'cancelled' => null,
        'drm' => 'Apple Music·iCloud 곡은 쓸 수 없어요',
        'no_space' => '저장 공간이 부족해요',
        'too_large' => '파일이 너무 커요',
        'permission' => '음악 접근 권한이 필요해요',
        'unsupported' => '이 기기에서는 쓸 수 없어요',
        _ => '이 파일은 재생할 수 없어요',
      };

  /// Logs, adds to the library and loads (unless a recording or another load
  /// holds the MR). A pick / device import holds [importing] itself and loads
  /// its own result; a share / open event loads only when the card is idle.
  Future<void> _handle(MrImportResult? r, MrSrc src) async {
    if (r == null) {
      Analytics.mrImport(src.name, 'cancel', 'unknown');
      return;
    }
    final file = r.file;
    if (file == null) {
      final err = r.error ?? 'unreadable';
      Analytics.mrImport(src.name, resultCode(err), 'unknown');
      final m = _errorMessage(err);
      if (m != null) _say(m);
      return;
    }
    Analytics.mrImport(src.name, 'ok', _extOf(file.file));
    final item = await library.add(file);
    // The same name imported again is a new file: the old delete must not take it.
    if (_pendingDelete != null &&
        _baseName(_pendingDelete!.file) == _baseName(file.file)) {
      _pendingDelete = null;
    }
    if (_pendingNames.remove(_baseName(file.file))) await _savePending();
    notifyListeners();
    if (recording) {
      _say(_kLoadAfterTake);
      return;
    }
    final own = src == MrSrc.pick || src == MrSrc.device;
    if (!own && !canChange) {
      _say(_kLoadLater);
      return;
    }
    if (await _load(item)) _say('MR을 불러왔어요');
  }
}
