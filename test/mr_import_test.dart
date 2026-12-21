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

  test('native error codes map to documented values, never throw', () async {
    for (final code in ['busy', 'no_activity', 'detached', 'bad_args']) {
      mock((c) async => throw PlatformException(code: code));
      expect((await MrImport.instance.pick())!.error, 'unreadable',
          reason: code);
      expect(await MrImport.instance.pickUri(), isNull, reason: code);
      final d = await MrImport.instance.deviceSongs();
      expect(d.granted, isFalse, reason: code);
      expect(d.permanentlyDenied, isFalse, reason: code);
      expect((await MrImport.instance.importDeviceSong(1)).error, 'unreadable',
          reason: code);
      expect(await MrImport.instance.list(), isNull, reason: code);
      expect(d.failed, isTrue, reason: code);
      expect(await MrImport.instance.delete('/x'), isFalse, reason: code);
      await MrImport.instance.cancelImport();
    }
    mock((c) async => throw PlatformException(code: 'no_picker'));
    expect((await MrImport.instance.pick())!.error, 'unsupported');
    expect((await MrImport.instance.importDeviceSong(1)).error, 'unsupported');
  });

  test('cancelImport calls native; cancelled error maps through', () async {
    MethodCall? seen;
    mock((c) async {
      seen = c;
      return c.method == 'pick' ? {'error': 'cancelled'} : null;
    });
    await MrImport.instance.cancelImport();
    expect(seen!.method, 'cancelImport');
    expect((await MrImport.instance.pick())!.error, 'cancelled');
  });

  test('list returns stored title and duration', () async {
    mock((c) async => [
          {
            'id': 'a',
            'file': '/x/a.mp3',
            'title': 'Kept',
            'durationMs': 180000,
            'bytes': 9,
          }
        ]);
    final l = await MrImport.instance.list();
    expect(l!.single.title, 'Kept');
    expect(l.single.durationMs, 180000);
    expect(l.single.decoded, isFalse, reason: "the import's length");
  });

  // Waveform round 6, item 2: the sidecar says whether its length was decoded.
  test('list returns whether the stored length was decoded', () async {
    mock((c) async => [
          {
            'id': 'a',
            'file': '/x/a.mp3',
            'title': 'Kept',
            'durationMs': 26122,
            'decoded': true,
            'bytes': 9,
          }
        ]);
    expect((await MrImport.instance.list())!.single.decoded, isTrue);
  });

  test('setDuration sends the file and its decoded length', () async {
    final calls = <MethodCall>[];
    mock((c) async {
      calls.add(c);
      return true;
    });
    expect(await MrImport.instance.setDuration('/x/a.mp3', 26122), isTrue);
    expect(calls.single.method, 'setDuration');
    expect(calls.single.arguments, {'file': '/x/a.mp3', 'durationMs': 26122});
    mock((c) async => throw PlatformException(code: 'bad_args'));
    expect(await MrImport.instance.setDuration('/x/a.mp3', 1), isFalse);
  });

  test('events is one cached stream', () {
    expect(
        identical(MrImport.instance.events, MrImport.instance.events), isTrue);
  });

  test('missing plugin (iOS) degrades instead of throwing', () async {
    expect(await MrImport.instance.pick(), isA<MrImportResult>());
    expect((await MrImport.instance.pick())!.error, 'unsupported');
    expect(await MrImport.instance.pickUri(), isNull);
    expect((await MrImport.instance.deviceSongs()).granted, isFalse);
    expect(await MrImport.instance.list(), isNull);
    expect(await MrImport.instance.delete('/x'), isFalse);
    expect(await MrImport.instance.setDuration('/x', 1), isFalse);
    await MrImport.instance.cancelImport();
  });

  test('list: an error map or a bad reply is null, an empty list is empty',
      () async {
    mock((c) async => {'error': 'unreadable'}); // Android runOn worker failure
    expect(await MrImport.instance.list(), isNull);
    mock((c) async => 'nope');
    expect(await MrImport.instance.list(), isNull);
    mock((c) async => []);
    expect(await MrImport.instance.list(), isEmpty);
    mock((c) async => null);
    expect(await MrImport.instance.list(), isNull);
  });

  test('deviceSongs: a failure is told apart from a denial', () async {
    mock((c) async => {'error': 'unreadable'});
    var d = await MrImport.instance.deviceSongs();
    expect((d.granted, d.failed), (false, true));
    mock((c) async => throw PlatformException(code: 'busy'));
    d = await MrImport.instance.deviceSongs();
    expect((d.granted, d.failed), (false, true));
    mock((c) async => {'granted': false, 'permanentlyDenied': true});
    d = await MrImport.instance.deviceSongs();
    expect((d.granted, d.failed), (false, false));
  });
}
