import 'package:flutter/services.dart';

/// One MR file copied into app storage (`filesDir/mr/<id>.<ext>` on Android).
class MrFile {
  const MrFile({
    required this.id,
    required this.file,
    required this.title,
    required this.durationMs,
    required this.bytes,
  });

  final String id;
  final String file;
  final String title;
  final int durationMs;
  final int bytes;

  factory MrFile.fromMap(Map<dynamic, dynamic> m) => MrFile(
        id: m['id'] as String,
        file: m['file'] as String,
        title: (m['title'] as String?) ?? '',
        durationMs: (m['durationMs'] as num?)?.toInt() ?? 0,
        bytes: (m['bytes'] as num?)?.toInt() ?? 0,
      );
}

/// Outcome of an import: [file] on success, else [error] one of
/// `unreadable | no_space | too_large | permission | unsupported`.
class MrImportResult {
  const MrImportResult.ok(MrFile this.file) : error = null;
  const MrImportResult.fail(String this.error) : file = null;

  final MrFile? file;
  final String? error;

  bool get ok => file != null;

  factory MrImportResult.fromMap(Map<dynamic, dynamic> m) {
    final err = m['error'] as String?;
    return err != null
        ? MrImportResult.fail(err)
        : MrImportResult.ok(MrFile.fromMap(m));
  }
}

/// A song from the phone's MediaStore ("내 폰 노래").
class DeviceSong {
  const DeviceSong({
    required this.id,
    required this.title,
    required this.artist,
    required this.durationMs,
    required this.bytes,
  });

  final int id;
  final String title;
  final String artist;
  final int durationMs;
  final int bytes;

  factory DeviceSong.fromMap(Map<dynamic, dynamic> m) => DeviceSong(
        id: (m['id'] as num).toInt(),
        title: (m['title'] as String?) ?? '',
        artist: (m['artist'] as String?) ?? '',
        durationMs: (m['durationMs'] as num?)?.toInt() ?? 0,
        bytes: (m['bytes'] as num?)?.toInt() ?? 0,
      );
}

/// Result of [MrImport.deviceSongs]. When [granted] is false and
/// [permanentlyDenied] is true the system dialog will not show again.
class DeviceSongs {
  const DeviceSongs({
    required this.granted,
    this.permanentlyDenied = false,
    this.items = const [],
  });

  final bool granted;
  final bool permanentlyDenied;
  final List<DeviceSong> items;
}

/// A URI picked without copying (file echo reads it directly).
class PickedUri {
  const PickedUri({required this.uri, this.name, this.durationMs});

  final String uri;
  final String? name;
  final int? durationMs;
}

/// Android MR import (system picker, share-in, phone songs). iOS has no
/// implementation yet: calls return null / empty / `unsupported`.
class MrImport {
  MrImport._();

  static final MrImport instance = MrImport._();

  static const MethodChannel _channel =
      MethodChannel('com.dailightstudio.echomic/mr_import');
  static const EventChannel _events =
      EventChannel('com.dailightstudio.echomic/mr_import_events');

  /// Share / open-with imports: `{'type': 'imported', ...MrFile fields}` or
  /// `{'type': 'import_error', 'code': ...}`. A share that arrived at cold
  /// start is held natively until the first listener attaches.
  Stream<Map<String, dynamic>> get events => _events
      .receiveBroadcastStream()
      .map((e) => Map<String, dynamic>.from(e as Map));

  /// System picker, then copy into app storage. Null when cancelled.
  Future<MrImportResult?> pick() => _guard(() async {
        final raw = await _channel.invokeMethod<Map>('pick');
        return raw == null ? null : MrImportResult.fromMap(raw);
      }, const MrImportResult.fail('unsupported'));

  /// System picker without copying. Null when cancelled.
  Future<PickedUri?> pickUri() => _guard(() async {
        final raw = await _channel.invokeMethod<Map>('pickUri');
        if (raw == null) return null;
        return PickedUri(
          uri: raw['uri'] as String,
          name: raw['name'] as String?,
          durationMs: (raw['durationMs'] as num?)?.toInt(),
        );
      }, null);

  /// Asks for the audio permission (only if missing) and lists phone songs.
  /// Call only when the user opens the list.
  Future<DeviceSongs> deviceSongs() => _guard(() async {
        final raw = await _channel.invokeMethod<Map>('deviceSongs');
        if (raw == null) return const DeviceSongs(granted: false);
        return DeviceSongs(
          granted: raw['granted'] == true,
          permanentlyDenied: raw['permanentlyDenied'] == true,
          items: [
            for (final m in (raw['items'] as List? ?? const []))
              DeviceSong.fromMap(m as Map),
          ],
        );
      }, const DeviceSongs(granted: false));

  Future<MrImportResult> importDeviceSong(int id) => _guard(() async {
        final raw =
            await _channel.invokeMethod<Map>('importDeviceSong', {'id': id});
        return raw == null
            ? const MrImportResult.fail('unreadable')
            : MrImportResult.fromMap(raw);
      }, const MrImportResult.fail('unsupported'));

  /// Files currently in app MR storage (newest first).
  Future<List<MrFile>> list() => _guard(() async {
        final raw = await _channel.invokeMethod<List>('list');
        return [
          for (final m in (raw ?? const []))
            MrFile.fromMap({
              'title': '',
              'durationMs': 0,
              ...(m as Map),
            }),
        ];
      }, const <MrFile>[]);

  /// Deletes a file under app MR storage; false if refused or missing.
  Future<bool> delete(String file) => _guard(() async {
        final ok = await _channel.invokeMethod<bool>('delete', {'file': file});
        return ok ?? false;
      }, false);

  Future<T> _guard<T>(Future<T> Function() body, T unsupported) async {
    try {
      return await body();
    } on MissingPluginException {
      return unsupported;
    }
  }
}
