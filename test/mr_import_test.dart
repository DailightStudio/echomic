import 'package:echomic/mr_import.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.dailightstudio.echomic/mr_import');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void mock(Future<Object?> Function(MethodCall) h) =>
      messenger.setMockMethodCallHandler(channel, h);

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('pick maps a file and an error, null on cancel', () async {
    mock((c) async => {
          'id': 'a',
          'file': '/x/a.mp3',
          'title': 'Song',
          'durationMs': 1234,
          'bytes': 99,
        });
    final r = await MrImport.instance.pick();
    expect(r!.ok, isTrue);
    expect(r.file!.title, 'Song');
    expect(r.file!.durationMs, 1234);

    mock((c) async => {'error': 'unreadable'});
    expect((await MrImport.instance.pick())!.error, 'unreadable');

    mock((c) async => null);
    expect(await MrImport.instance.pick(), isNull);
  });

  test('deviceSongs denied and granted', () async {
    mock((c) async =>
        {'granted': false, 'permanentlyDenied': true, 'items': []});
    var r = await MrImport.instance.deviceSongs();
    expect(r.granted, isFalse);
    expect(r.permanentlyDenied, isTrue);

    mock((c) async => {
          'granted': true,
          'items': [
            {
              'id': 7,
              'title': 'T',
              'artist': 'A',
              'durationMs': 200000,
              'bytes': 5
            }
          ]
        });
    r = await MrImport.instance.deviceSongs();
    expect(r.items.single.id, 7);
    expect(r.items.single.artist, 'A');
  });

  test('importDeviceSong passes id; pickUri maps fields', () async {
    MethodCall? seen;
    mock((c) async {
      seen = c;
      return {'uri': 'content://x/1', 'name': 'n.mp3', 'durationMs': 5};
    });
    final p = await MrImport.instance.pickUri();
    expect(p!.uri, 'content://x/1');
    expect(p.durationMs, 5);

    mock((c) async {
      seen = c;
      return {'error': 'permission'};
    });
    final r = await MrImport.instance.importDeviceSong(42);
    expect(seen!.arguments, {'id': 42});
    expect(r.error, 'permission');
  });

  test('missing plugin (iOS) degrades instead of throwing', () async {
    expect(await MrImport.instance.pick(), isA<MrImportResult>());
    expect((await MrImport.instance.pick())!.error, 'unsupported');
    expect(await MrImport.instance.pickUri(), isNull);
    expect((await MrImport.instance.deviceSongs()).granted, isFalse);
    expect(await MrImport.instance.list(), isEmpty);
    expect(await MrImport.instance.delete('/x'), isFalse);
  });
}
