import 'package:echomic/mr_player.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.dailightstudio.echomic/audio');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  void mock(Future<Object?> Function(MethodCall) h) =>
      messenger.setMockMethodCallHandler(channel, (c) async {
        calls.add(c);
        return h(c);
      });

  setUp(calls.clear);
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('load sends path and duration hint, maps ok and error', () async {
    mock((c) async => {'durationMs': 1234, 'sampleRate': 44100, 'channels': 2});
    var r = await MrPlayer.instance.load('/f/a.mp3', durationMs: 99);
    expect(calls.single.method, 'mrLoad');
    expect(calls.single.arguments, {'path': '/f/a.mp3', 'durationMs': 99});
    expect(r.ok, isTrue);
    expect(r.durationMs, 1234);

    // a length a whole decode counted is sent as that (waveform round 6, item 2)
    r = await MrPlayer.instance
        .load('/f/a.mp3', durationMs: 26122, decoded: true);
    expect(calls.last.arguments,
        {'path': '/f/a.mp3', 'durationMs': 26122, 'decoded': true});

    mock((c) async => {'error': 'unsupportedRate'});
    r = await MrPlayer.instance.load('/f/a.mp3');
    expect(calls.last.arguments, {'path': '/f/a.mp3'});
    expect(r.ok, isFalse);
    expect(r.error, 'unsupportedRate');
  });

  test('transport calls use the native method names and arguments', () async {
    mock((c) async => c.method == 'mrPlay' || c.method == 'mrUnload');
    expect(await MrPlayer.instance.play(), isTrue);
    expect(await MrPlayer.instance.unload(), isTrue);
    await MrPlayer.instance.pause();
    await MrPlayer.instance.seek(-5);
    await MrPlayer.instance.seek(4200);
    await MrPlayer.instance.setVolume(1.7);
    await MrPlayer.instance.setVolume(double.nan);
    expect(calls.map((c) => c.method), [
      'mrPlay',
      'mrUnload',
      'mrPause',
      'mrSeek',
      'mrSeek',
      'mrVolume',
      'mrVolume',
    ]);
    expect(calls[3].arguments, {'ms': 0});
    expect(calls[4].arguments, {'ms': 4200});
    expect(calls[5].arguments, {'v': 1.0});
    expect(calls[6].arguments, {'v': 1.0});
  });

  test('setDuration sends the decoded length of the file', () async {
    mock((c) async => null);
    await MrPlayer.instance.setDuration('/f/a.mp3', 26122);
    expect(calls.single.method, 'mrDuration');
    expect(calls.single.arguments, {'path': '/f/a.mp3', 'ms': 26122});
  });

  test('state maps codes; unknown code is error', () async {
    mock((c) async => {'state': 2, 'positionMs': 1500, 'durationMs': 60000});
    final s = await MrPlayer.instance.state();
    expect(s.state, MrPlayState.playing);
    expect(s.positionMs, 1500);
    expect(s.durationMs, 60000);
    expect(MrPlayer.parseState(0), MrPlayState.none);
    expect(MrPlayer.parseState(3), MrPlayState.ended);
    expect(MrPlayer.parseState(9), MrPlayState.error);
  });

  test('missing plugin and native errors never throw', () async {
    messenger.setMockMethodCallHandler(channel, null);
    expect(await MrPlayer.instance.supported, isFalse);
    expect((await MrPlayer.instance.load('/x')).error, 'unsupported');
    expect(await MrPlayer.instance.play(), isFalse);
    expect((await MrPlayer.instance.state()).state, MrPlayState.none);

    mock((c) async => throw PlatformException(code: 'bad_args'));
    expect((await MrPlayer.instance.load('/x')).error, 'unreadable');
    expect(await MrPlayer.instance.play(), isFalse);
    await MrPlayer.instance.seek(1);
    await MrPlayer.instance.setDuration('/x', 1);
  });
}
