// ignore_for_file: avoid_print
//
// Drives the real iOS platform channels (file echo F3, MR import dir + engine M5/M6) on a
// simulator, no UI: `flutter test integration_test -d <simulator>` (debug build, so
// `mrSupported` is true). Inputs are generated here and passed the way `pickUri` returns
// them: a file:// URL of a file in the app's tmp directory.
//
// Optional: --dart-define=M4A_FIXTURE=/abs/path/sine.m4a (made by afconvert in CI) adds the
// AAC decode checks.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:echomic/file_echo.dart';
import 'package:echomic/mr_player.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'mp3_util.dart';
import 'wav_util.dart';

const String _m4aFixture = String.fromEnvironment('M4A_FIXTURE');
const Timeout _long = Timeout(Duration(minutes: 5));

final Directory _tmp = Directory.systemTemp;
// <container>/tmp -> <container>
final String _container = _tmp.parent.path;
final Directory _recordings = Directory('$_container/Documents/Recordings');
final Directory _mrDir = Directory('$_container/Library/Application Support/mr');
final File _renderTemp = File('${_tmp.path}/echo_render.tmp');

const FileEchoPreset _preset = FileEchoPreset('test', 300, 0.4, 0.3);

List<String> _recordingNames() => _recordings.existsSync()
    ? (_recordings.listSync().map((e) => e.path.split('/').last).toList()..sort())
    : <String>[];

String _uri(File f) => Uri.file(f.path).toString();

/// One event subscription; the native sink only exists while a listener is attached.
class _Session {
  _Session._();

  final events = <FileEchoEvent>[];
  final _terminal = Completer<FileEchoEvent>();
  late final StreamSubscription<FileEchoEvent> _sub;
  void Function(FileEchoEvent)? onEvent;

  static Future<_Session> open() async {
    final s = _Session._();
    s._sub = FileEcho.instance.events.listen((e) {
      s.events.add(e);
      s.onEvent?.call(e);
      if (e.terminal && !s._terminal.isCompleted) s._terminal.complete(e);
    });
    await Future<void>.delayed(const Duration(milliseconds: 150));
    return s;
  }

  Future<FileEchoEvent> get terminal => _terminal.future.timeout(
      const Duration(minutes: 4),
      onTimeout: () => throw TimeoutException('no terminal event; got ${events.length} events'));

  List<double> get progress =>
      [for (final e in events) if (e.type == 'progress') e.p];

  Future<void> close() => _sub.cancel();
}

/// Started render; fails the test if the native side refuses it.
Future<_Session> _render(File input, {int maxSeconds = kFileEchoFreeSeconds, int? decodedMs}) async {
  final s = await _Session.open();
  final refused = await FileEcho.instance
      .render(uri: _uri(input), maxSeconds: maxSeconds, preset: _preset, decodedMs: decodedMs);
  if (refused != null) {
    await s.close();
    fail('render refused: $refused');
  }
  return s;
}

/// An MP3 of [frames] silent frames (26.1 ms each) whose Xing header claims [claimed] (default twice as many): the
/// container's length is an estimate that differs from what the decoder gives, as it can be for VBR files.
File _writeOverstatedMp3(String path, {int frames = 1000, int? claimed}) {
  // MPEG1 Layer III, 128 kbps, 44.1 kHz, mono, no padding: 417 bytes, all zero = a silent frame
  final frame = Uint8List(417)..setAll(0, [0xFF, 0xFB, 0x90, 0xC4]);
  final head = Uint8List.fromList(frame);
  final tag = ByteData.sublistView(head, 21); // after the 17 bytes of mono side info
  for (var i = 0; i < 4; i++) {
    tag.setUint8(i, 'Xing'.codeUnitAt(i));
  }
  tag.setUint32(4, 3); // frames + bytes follow
  tag.setUint32(8, claimed ?? frames * 2);
  tag.setUint32(12, (frames + 1) * frame.length);
  return File(path)
    ..writeAsBytesSync([
      ...head,
      for (var i = 0; i < frames; i++) ...frame,
    ]);
}

Future<void> _waitGone(File f, {int seconds = 30}) async {
  for (var i = 0; i < seconds * 10 && f.existsSync(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final cleanup = <String>[];
  File gen(String name, {required int rate, required int channels, required int seconds}) {
    final f = writeSineWav('${_tmp.path}/$name',
        rate: rate, channels: channels, seconds: seconds);
    cleanup.add(f.path);
    return f;
  }

  setUpAll(() {
    print('container=$_container tmp=${_tmp.path}');
    print('recordings=${_recordings.path} (${_recordingNames().length} files)');
  });

  tearDown(() async {
    // Renders write into the app's real recordings dir: remove what the tests made.
    for (final n in _recordingNames()) {
      if (n.startsWith('echo_') && n.endsWith('.wav')) {
        File('${_recordings.path}/$n').deleteSync();
      }
    }
    for (final p in cleanup) {
      final f = File(p);
      if (f.existsSync()) f.deleteSync();
    }
    cleanup.clear();
  });

  // ---------------------------------------------------------------- file echo
  group('file echo', () {
    test('supported', () async {
      expect(await FileEcho.instance.supported, isTrue);
    });

    Future<WavInfo> renderOk(File input, {required int rate, required int channels,
        required double inSeconds, int maxSeconds = kFileEchoFreeSeconds,
        required double maxOutSeconds, required double minOutSeconds}) async {
      final sw = Stopwatch()..start();
      final s = await _render(input, maxSeconds: maxSeconds);
      final end = await s.terminal;
      sw.stop();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await s.close();
      expect(end.type, 'done', reason: 'terminal event: ${end.type} ${end.code}');
      expect(s.events.last, same(end), reason: 'nothing may follow done');
      final out = File(end.path!);
      expect(out.existsSync(), isTrue);
      // The result is in the recordings dir, named echo_<name>[_N].wav.
      expect(out.parent.resolveSymbolicLinksSync(), _recordings.resolveSymbolicLinksSync());
      final base = out.path.split('/').last;
      expect(base, matches(RegExp(r'^echo_.+\.wav$')));
      expect(fileEchoTitle(base.substring(0, base.length - 4)), isNotNull);
      final w = parseWav(out.path);
      final p = s.progress;
      print('RESULT ${input.path.split('/').last}: in=${inSeconds}s cap=${maxSeconds}s '
          '-> out=${w.seconds.toStringAsFixed(3)}s ${w.rate}Hz ${w.channels}ch '
          '${w.bits}bit peak=${w.peak.toStringAsFixed(3)} bytes=${w.fileBytes} '
          'render=${sw.elapsedMilliseconds}ms progress=${p.length} events '
          '(first=${p.isEmpty ? '-' : p.first} last=${p.isEmpty ? '-' : p.last})');
      expect((w.formatTag, w.bits), (1, 16));
      expect(w.rate, rate);
      expect(w.channels, channels);
      expect(w.sizeConsistent, isTrue,
          reason: 'data chunk ${w.dataBytes} vs file ${w.fileBytes} (offset ${w.dataOffset})');
      expect(w.seconds, greaterThanOrEqualTo(minOutSeconds));
      expect(w.seconds, lessThanOrEqualTo(maxOutSeconds));
      expect(w.peak, greaterThan(0.01), reason: 'output is silent');
      expect(p, isNotEmpty, reason: 'no progress event before done');
      for (var i = 0; i < p.length; i++) {
        expect(p[i], inInclusiveRange(0.0, 0.99));
        if (i > 0) expect(p[i], greaterThanOrEqualTo(p[i - 1]));
      }
      // The picker's temp copy is removed when the render ends.
      expect(input.existsSync(), isFalse, reason: 'picked temp copy left behind');
      expect(_renderTemp.existsSync(), isFalse);
      return w;
    }

    test('3 s mono 44.1 kHz renders to a valid WAV', () async {
      final f = gen('sine3s.wav', rate: 44100, channels: 1, seconds: 3);
      // Echo/reverb tail follows the input: at most kMaxTailSeconds (8 s).
      await renderOk(f, rate: 44100, channels: 1, inSeconds: 3,
          minOutSeconds: 3.0, maxOutSeconds: 11.2);
    }, timeout: _long);

    test('5 s stereo 48 kHz keeps rate and channels', () async {
      final f = gen('sine5s_st.wav', rate: 48000, channels: 2, seconds: 5);
      await renderOk(f, rate: 48000, channels: 2, inSeconds: 5,
          minOutSeconds: 5.0, maxOutSeconds: 13.2);
    }, timeout: _long);

    test('75 s input is cut at the 60 s free cap', () async {
      final f = gen('sine75s.wav', rate: 44100, channels: 1, seconds: 75);
      expect(fileEchoMaxSeconds(false), 60);
      await renderOk(f, rate: 44100, channels: 1, inSeconds: 75,
          maxSeconds: fileEchoMaxSeconds(false),
          minOutSeconds: 59.9, maxOutSeconds: 68.2);
    }, timeout: _long);

    test('AAC (m4a) input decodes and renders', () async {
      if (_m4aFixture.isEmpty || !File(_m4aFixture).existsSync()) {
        print('SKIP m4a: no M4A_FIXTURE ($_m4aFixture)');
        return;
      }
      final f = File('${_tmp.path}/fixture.m4a')..writeAsBytesSync(File(_m4aFixture).readAsBytesSync());
      cleanup.add(f.path);
      await renderOk(f, rate: 44100, channels: 1, inSeconds: 3,
          minOutSeconds: 2.8, maxOutSeconds: 11.4);
    }, timeout: _long);

    // The render ended `unreadable` at the real end of such a file: AVAudioFile throws there, short of the
    // length it claims, and every throw was taken for a broken file.
    test('an MP3 whose header overstates its length renders what it holds', () async {
      final f = _writeOverstatedMp3('${_tmp.path}/xing.mp3');
      cleanup.add(f.path);
      final s = await _render(f);
      final end = await s.terminal;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await s.close();
      print('RESULT xing.mp3 -> ${end.type} ${end.code ?? ''}');
      expect(end.type, 'done', reason: 'terminal event: ${end.type} ${end.code}');
      final w = parseWav(end.path!);
      print('RESULT xing.mp3: out=${w.seconds.toStringAsFixed(3)}s');
      // the 26.1 s it holds (plus at most the tail), not the 52.2 s of its header
      expect(w.seconds, inInclusiveRange(26.0, 35.0));
      expect(w.sizeConsistent, isTrue);
    }, timeout: _long);

    // Waveform round 6: told the length a whole decode counted (the peaks pass), the progress is a line to the end
    // of the audio. Going by the header's 52.2 s it stood at 0.45 when the input ended, then jumped to 0.99.
    test('an MP3 rendered with its decoded length: the progress runs evenly to its end', () async {
      final f = _writeOverstatedMp3('${_tmp.path}/xing_known.mp3');
      cleanup.add(f.path);
      final s = await _render(f, maxSeconds: 60, decodedMs: 26122);
      final end = await s.terminal;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await s.close();
      final p = [0.0, ...s.progress];
      var step = 0.0;
      for (var i = 1; i < p.length; i++) {
        step = math.max(step, p[i] - p[i - 1]);
      }
      print('RESULT xing known: ${end.type} ${end.code ?? ''} progress=${s.progress.length} '
          'largest step=${step.toStringAsFixed(2)}');
      expect(end.type, 'done', reason: 'terminal event: ${end.type} ${end.code}');
      expect(s.progress.last, 0.99);
      expect(step, lessThanOrEqualTo(0.05), reason: '${s.progress}');
    }, timeout: _long);

    // Container 58 s, decoder 66 s, cap 60 s (and the reverse, 62 s / 58 s): the cap and the progress follow what
    // is decoded. (The fixture is silent: the fade at the cut is covered by the JVM tests of the shared rule.)
    test('an MP3 whose header disagrees with its audio renders to the cap or its end, progress never back', () async {
      for (final c in const [(2529, 2220, 59.9, 68.2), (2220, 2373, 57.9, 66.2)]) {
        final f = _writeOverstatedMp3('${_tmp.path}/len_${c.$1}_${c.$2}.mp3', frames: c.$1, claimed: c.$2);
        cleanup.add(f.path);
        final s = await _render(f, maxSeconds: 60);
        final end = await s.terminal;
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await s.close();
        expect(end.type, 'done', reason: 'terminal event: ${end.type} ${end.code}');
        final w = parseWav(end.path!);
        print('RESULT len ${c.$1}/${c.$2}: out=${w.seconds.toStringAsFixed(3)}s progress=${s.progress.length}');
        expect(w.seconds, inInclusiveRange(c.$3, c.$4));
        expect(s.progress, orderedEquals([...s.progress]..sort()));
        // all of the input is in, at the cap or at its own end (it stopped at 0.95 for the 58 s of a claimed 62)
        expect(s.progress.last, 0.99);
      }
    }, timeout: _long);

    test('refusals and unreadable inputs map to the codes Dart expects', () async {
      final before = _recordingNames();

      // Not a file URL -> refused at the call (FileEcho.render returns the code).
      expect(
          await FileEcho.instance.render(
              uri: 'https://example.com/a.wav',
              maxSeconds: 60,
              preset: _preset),
          'bad_args');

      Future<FileEchoEvent> failing(String name, void Function(File) make) async {
        final f = File('${_tmp.path}/$name');
        make(f);
        cleanup.add(f.path);
        final s = await _render(f);
        final end = await s.terminal;
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await s.close();
        expect(s.events.last, same(end));
        print('RESULT $name -> ${end.type} ${end.code}');
        return end;
      }

      var e = await failing('garbage.wav', (f) => f.writeAsStringSync('this is not audio ' * 200));
      expect((e.type, e.code), ('error', 'unreadable'));
      e = await failing('empty.wav', (f) => writeEmptyWav(f.path));
      expect((e.type, e.code), ('error', 'unreadable'));
      e = await failing('missing.wav', (f) {}); // never created
      expect((e.type, e.code), ('error', 'unreadable'));

      expect(_recordingNames(), before, reason: 'a failed render left an output');
      expect(_renderTemp.existsSync(), isFalse);
    }, timeout: _long);

    test('cancel mid-render ends with cancelled and leaves no file; second render is busy', () async {
      // 10 minutes at 44.1 kHz: long enough that the cancel cannot lose to the end.
      final f = gen('sine600s.wav', rate: 44100, channels: 1, seconds: 600);
      final before = _recordingNames();
      final s = await _Session.open();
      final first = Completer<void>();
      s.onEvent = (e) {
        if (e.type == 'progress' && !first.isCompleted) first.complete();
      };
      final refused = await FileEcho.instance.render(
          uri: _uri(f), maxSeconds: kFileEchoPremiumSeconds, preset: _preset);
      expect(refused, isNull);

      await first.future.timeout(const Duration(minutes: 2));
      final busy = await FileEcho.instance
          .render(uri: _uri(f), maxSeconds: 60, preset: _preset);
      await FileEcho.instance.cancel();
      final end = await s.terminal;
      // Whatever the worker still emits must not include a done.
      await Future<void>.delayed(const Duration(seconds: 2));
      await s.close();
      print('RESULT cancel: busy=$busy terminal=${end.type}/${end.code} '
          'progress events=${s.progress.length} '
          'last=${s.progress.isEmpty ? '-' : s.progress.last} total events=${s.events.length}');
      expect(busy, 'busy');
      if (end.type == 'done') {
        print('NOTE render finished before the cancel landed (CI is faster than expected)');
        fail('could not cancel a 600 s render after the first progress event');
      }
      expect((end.type, end.code), ('error', 'cancelled'));
      expect(s.events.where((e) => e.type == 'done'), isEmpty);
      await _waitGone(_renderTemp);
      expect(_renderTemp.existsSync(), isFalse, reason: 'temp file left after cancel');
      expect(_recordingNames(), before, reason: 'cancel left an output');
      expect(f.existsSync(), isFalse, reason: 'picked temp copy left after cancel');

      // The slot is free again: a render after the cancel starts.
      final g = gen('sine3s_after.wav', rate: 44100, channels: 1, seconds: 3);
      final s2 = await _render(g);
      final end2 = await s2.terminal;
      await s2.close();
      expect(end2.type, 'done');
    }, timeout: _long);
  });

  // ----------------------------------------------------------------- MR
  group('MR', () {
    const audio = MethodChannel('com.dailightstudio.echomic/audio');
    final mr = MrPlayer.instance;
    final files = <File>[];

    File put(String name, {int rate = 44100, int channels = 2, int seconds = 3}) {
      _mrDir.createSync(recursive: true);
      final f = writeSineWav('${_mrDir.path}/$name',
          rate: rate, channels: channels, seconds: seconds);
      files.add(f);
      return f;
    }

    tearDownAll(() async {
      await mr.unload();
      for (final f in files) {
        if (f.existsSync()) f.deleteSync();
      }
    });

    test('mrSupported is true in a debug build', () async {
      // AudioEnginePlugin.swift gates MR on `#if DEBUG` until the M6 spike passes. Swift only sees
      // DEBUG when the Xcode project defines it (SWIFT_ACTIVE_COMPILATION_CONDITIONS).
      expect(await mr.supported, isTrue,
          reason: 'mrSupported is false in this debug build: `#if DEBUG` is never true');
    });

    test('empty at start', () async {
      expect(await mr.unload(), isTrue);
      final s = await mr.state();
      print('RESULT mr initial: ${s.state} pos=${s.positionMs} dur=${s.durationMs}');
      expect(s.state, MrPlayState.none);
      expect(s.durationMs, 0);
      expect(await mr.play(), isFalse, reason: 'nothing loaded');
    });

    test('load reports duration, paused at 0; seek, unload', () async {
      final f = put('t3s.wav');
      final r = await mr.load(f.path);
      print('RESULT mr load: ok=${r.ok} dur=${r.durationMs} err=${r.error}');
      expect(r.ok, isTrue, reason: 'load error ${r.error}');
      expect(r.durationMs, 3000);

      var s = await mr.state();
      expect((s.state, s.positionMs, s.durationMs), (MrPlayState.paused, 0, 3000));

      // mrSeek answers at once; the position moves when the decode queue has run it.
      Future<MrPlayerState> afterSeek(int ms, bool Function(int) done) async {
        await mr.seek(ms);
        final sw = Stopwatch()..start();
        var st = await mr.state();
        while (!done(st.positionMs) && sw.elapsedMilliseconds < 3000) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          st = await mr.state();
        }
        print('RESULT mr seek $ms: pos=${st.positionMs} state=${st.state} '
            'after ${sw.elapsedMilliseconds}ms');
        return st;
      }

      s = await afterSeek(1500, (p) => p == 1500);
      expect(s.positionMs, 1500);
      expect(s.state, MrPlayState.paused);

      s = await afterSeek(-20, (p) => p == 0); // Dart clamps to 0
      expect(s.positionMs, 0);

      // clamped to the end by the transport
      s = await afterSeek(999999, (p) => p >= 2900);
      expect(s.positionMs, inInclusiveRange(2900, 3000));

      expect(await mr.play(), isFalse, reason: 'engine is not running');

      expect(await mr.unload(), isTrue);
      s = await mr.state();
      expect((s.state, s.durationMs), (MrPlayState.none, 0));
    });

    test('mono 22.05 kHz file loads at its own rate', () async {
      final f = put('t2s_22k.wav', rate: 22050, channels: 1, seconds: 2);
      final r = await mr.load(f.path);
      print('RESULT mr 22k mono: ok=${r.ok} dur=${r.durationMs} err=${r.error}');
      expect(r.ok, isTrue);
      expect(r.durationMs, 2000);
      await mr.unload();
    });

    test('errors: outside mr/, missing, garbage, empty; a failed load unloads', () async {
      final good = put('good.wav');
      expect((await mr.load(good.path)).ok, isTrue);

      // A real WAV outside Application Support/mr is refused (only imported files play).
      final outside = writeSineWav('${_tmp.path}/outside.wav',
          rate: 44100, channels: 1, seconds: 1);
      addTearDown(() => outside.deleteSync());
      var r = await mr.load(outside.path);
      print('RESULT mr outside: ${r.error}');
      expect(r.error, 'unreadable');
      expect((await mr.state()).state, MrPlayState.paused,
          reason: 'a refused path must not touch the loaded song');

      r = await mr.load('${_mrDir.path}/missing.wav');
      expect(r.error, 'unreadable');
      expect((await mr.state()).state, MrPlayState.paused);

      // ".." must not escape mr/.
      r = await mr.load('${_mrDir.path}/../../../tmp/x.wav');
      expect(r.error, 'unreadable');

      final garbage = File('${_mrDir.path}/garbage.wav')
        ..writeAsStringSync('not audio ' * 300);
      files.add(garbage);
      r = await mr.load(garbage.path);
      print('RESULT mr garbage: ${r.error}');
      expect(r.error, 'unreadable');
      var s = await mr.state();
      expect((s.state, s.durationMs), (MrPlayState.none, 0),
          reason: 'an unreadable file leaves the old song unloaded');

      files.add(writeEmptyWav('${_mrDir.path}/empty.wav'));
      expect((await mr.load('${_mrDir.path}/empty.wav')).error, 'unreadable');

      // Loads again afterwards.
      expect((await mr.load(good.path)).ok, isTrue);
      s = await mr.state();
      expect(s.state, MrPlayState.paused);
      await mr.unload();
    });

    test('channel contract: missing arguments are bad_args, not a crash', () async {
      await expectLater(audio.invokeMethod('mrSeek'),
          throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'bad_args')));
      await expectLater(audio.invokeMethod('mrLoad', <String, Object>{}),
          throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'bad_args')));
      // The Dart client maps both to its "failed" values and never throws.
      expect((await mr.load('')).error, 'unreadable');
    });

    test('AAC (m4a) loads with ~3 s duration', () async {
      if (_m4aFixture.isEmpty || !File(_m4aFixture).existsSync()) {
        print('SKIP mr m4a: no M4A_FIXTURE ($_m4aFixture)');
        return;
      }
      _mrDir.createSync(recursive: true);
      final f = File('${_mrDir.path}/fixture.m4a')
        ..writeAsBytesSync(File(_m4aFixture).readAsBytesSync());
      files.add(f);
      final r = await mr.load(f.path);
      print('RESULT mr m4a: ok=${r.ok} dur=${r.durationMs} err=${r.error}');
      expect(r.ok, isTrue, reason: 'load error ${r.error}');
      expect(r.durationMs, inInclusiveRange(2800, 3200));
      await mr.unload();
    });

    // Last: starting the engine needs an audio device and the microphone permission, which a CI
    // runner may lack. Then only the play asserts are skipped.
    test('play through the live engine', () async {
      const eventChannel = EventChannel('com.dailightstudio.echomic/events');
      final seen = <String>[];
      var engineStopped = false;
      var maxPos = 0;
      final sub = eventChannel.receiveBroadcastStream().listen((e) {
        final m = e as Map;
        final type = m['type'] as String?;
        if (type == 'level') {
          maxPos = math.max(maxPos, (m['mrPos'] as num?)?.toInt() ?? 0);
        } else {
          seen.add('$type:${m['running'] ?? m['error'] ?? ''}'
              '${m['reason'] != null ? '/${m['reason']}' : ''}');
        }
        if (type == 'state' && m['running'] == false) engineStopped = true;
      });
      var started = false;
      try {
        try {
          started = await audio.invokeMethod<bool>('start') ?? false;
        } on PlatformException catch (e) {
          print('engine start threw ${e.code}: ${e.message}');
        }
        if (!started) {
          print('SKIPPED MR play asserts: audio engine did not start on this runner '
              '(no audio device or no microphone permission); load/unload/state asserts above ran');
          return;
        }
        // Let a configuration change right after start settle (it pauses the MR by design).
        await Future<void>.delayed(const Duration(seconds: 2));
        print('engine started; events so far: $seen '
            'route=${await audio.invokeMethod('routeInfo')}');
        final f = put('play.wav', seconds: 3);
        final r = await mr.load(f.path);
        expect(r.ok, isTrue, reason: 'load error ${r.error}');
        expect(await mr.play(), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        var s = await mr.state();
        print('RESULT mr playing: ${s.state} pos=${s.positionMs} '
            'maxLevelPos=$maxPos events=$seen');
        if (engineStopped && s.state != MrPlayState.playing) {
          print('SKIPPED MR play asserts: the engine stopped itself on this runner '
              '(events $seen), which pauses the MR by design');
          return;
        }
        expect(s.state, MrPlayState.playing, reason: 'events $seen');
        expect(s.positionMs, greaterThan(300));
        await mr.pause();
        // The audio block in flight when pause lands still advances the position once.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        s = await mr.state();
        expect(s.state, MrPlayState.paused);
        final frozen = s.positionMs;
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect((await mr.state()).positionMs, frozen);
        // Play to the end: state ended, play again restarts from 0.
        await mr.seek(2600);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(await mr.play(), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        s = await mr.state();
        print('RESULT mr end: ${s.state} pos=${s.positionMs}');
        expect(s.state, MrPlayState.ended);
        expect(await mr.play(), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        s = await mr.state();
        expect(s.state, MrPlayState.playing);
        expect(s.positionMs, lessThan(1500));
        // Unload while the engine runs and not recording.
        expect(await mr.unload(), isTrue);
        expect((await mr.state()).state, MrPlayState.none);
      } finally {
        if (started) await audio.invokeMethod<void>('stop');
        await sub.cancel();
      }
    }, timeout: _long);
  });

  // ------------------------------------------------------------- peaks
  group('peaks', () {
    const peaks = MethodChannel('com.dailightstudio.echomic/peaks');
    const mrImport = MethodChannel('com.dailightstudio.echomic/mr_import');
    final cacheDir = Directory('$_container/Library/Caches/peaks');
    final files = <File>[];

    /// 120 s of silence, then 120 s of a 440 Hz sine, 44.1 kHz stereo.
    File put(String name, {int silentSeconds = 120, int toneSeconds = 120}) {
      _mrDir.createSync(recursive: true);
      final f = File('${_mrDir.path}/$name');
      final silence = Uint8List(44100 * 2 * 2);
      final tone = sineSecond(44100, 2);
      final raf = f.openSync(mode: FileMode.write);
      try {
        raf.writeFromSync(
            wavHeader(44100, 2, (silentSeconds + toneSeconds) * silence.length));
        for (var s = 0; s < silentSeconds; s++) {
          raf.writeFromSync(silence);
        }
        for (var s = 0; s < toneSeconds; s++) {
          raf.writeFromSync(tone);
        }
      } finally {
        raf.closeSync();
      }
      files.add(f);
      return f;
    }

    Future<Map<Object?, Object?>> ask(Map<String, Object?> args) async {
      final r = await peaks.invokeMethod<Map<Object?, Object?>>('peaks', args);
      return r!;
    }

    List<File> pk() => cacheDir.existsSync()
        ? cacheDir.listSync().whereType<File>().where((e) => e.path.endsWith('.pk')).toList()
        : <File>[];

    tearDownAll(() async {
      for (final f in files) {
        // Native delete also drops a peaks cache file the cancel test may have left.
        if (f.existsSync()) await mrImport.invokeMethod<bool>('delete', {'file': f.path});
        if (f.existsSync()) f.deleteSync();
      }
    });

    test('cold, warm (cached), then delete drops the cache file', () async {
      final f = put('peaks240.wav');
      final sw = Stopwatch()..start();
      final r = await ask({'path': f.path, 'count': 160});
      final coldMs = sw.elapsedMilliseconds;
      print('RESULT peaks cold $coldMs');
      expect(r['error'], isNull, reason: '$r');
      // Was 11491 ms with a Swift loop per sample in the Debug simulator build; 89 ms since (f3bd92c CI).
      expect(coldMs, lessThan(2000), reason: 'a 4 minute WAV must not take seconds');
      final p = r['peaks'] as Uint8List;
      expect(p.length, 160);
      expect((r['durationMs'] as int) - 240000, inInclusiveRange(-50, 50));
      expect(r['cached'], isFalse);
      expect(r['complete'], isTrue);
      final quiet = p.sublist(0, 71).reduce(math.max);
      final loud = p.sublist(90).reduce(math.min);
      expect(quiet, lessThan(loud), reason: 'silence $quiet, tone $loud');

      sw
        ..reset()
        ..start();
      final w = await ask({'path': f.path, 'count': 160});
      print('RESULT peaks warm ${sw.elapsedMilliseconds}');
      expect(w['cached'], isTrue);
      expect(w['complete'], isTrue);
      expect(w['peaks'], p);
      expect(pk(), isNotEmpty);

      expect(await mrImport.invokeMethod<bool>('delete', {'file': f.path}), isTrue);
      expect(pk(), isEmpty, reason: 'delete must drop the peaks cache file');
    }, timeout: _long);

    test('a WAV cut short of its header length still gives the peaks read', () async {
      _mrDir.createSync(recursive: true);
      final f = File('${_mrDir.path}/peaks_cut.wav');
      files.add(f);
      // the header promises 60 s, the file holds 10 s of tone
      f.writeAsBytesSync([
        ...wavHeader(44100, 2, 60 * 44100 * 4),
        for (var s = 0; s < 10; s++) ...sineSecond(44100, 2),
      ]);
      final r = await ask({'path': f.path, 'count': 160});
      print('RESULT peaks cut: ${r['error'] ?? r['durationMs']}');
      expect(r['error'], isNull, reason: '$r');
      expect((r['peaks'] as Uint8List).reduce(math.max), 255);
      // The decoder ended cleanly at the data's real end: that is the whole file, whatever the header said.
      expect(r['complete'], isTrue);
      final again = await ask({'path': f.path, 'count': 160});
      print('RESULT peaks cut again: cached=${again['cached']} dur=${again['durationMs']}');
      expect(again['cached'], isTrue);
      expect(again['durationMs'], r['durationMs']);
    }, timeout: _long);

    // The container claims 52.2 s, the decoder gives 26.1 s and AVAudioFile throws at that real end. Reaching
    // the end of the audio is a whole read: it was judged against the container's length (then: any throw short
    // of it), called incomplete and never cached, so every open decoded the file again.
    test('an MP3 whose header overstates its length is whole, and cached', () async {
      _mrDir.createSync(recursive: true);
      final f = _writeOverstatedMp3('${_mrDir.path}/peaks_xing.mp3');
      files.add(f);

      final r = await ask({'path': f.path, 'count': 160});
      final again = await ask({'path': f.path, 'count': 160});
      // what the container says (the MR track length), next to what was decoded
      final loaded = await MrPlayer.instance.load(f.path);
      await MrPlayer.instance.unload();
      print('RESULT peaks xing: ${r['error'] ?? r['durationMs']} complete=${r['complete']} '
          'again cached=${again['cached']} container=${loaded.error ?? loaded.durationMs}');
      expect(r['error'], isNull, reason: '$r');
      expect((r['durationMs'] as int) - 26122, inInclusiveRange(-100, 100));
      expect(r['complete'], isTrue);
      expect(again['cached'], isTrue);
      expect(again['durationMs'], r['durationMs']);
    }, timeout: _long);

    /// The player's state once its duration is [want] ms (to 100 ms), or as it is after 5 s.
    Future<MrPlayerState> lengthSettles(int want) async {
      final sw = Stopwatch()..start();
      var st = await MrPlayer.instance.state();
      while ((st.durationMs - want).abs() > 100 && sw.elapsedMilliseconds < 5000) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        st = await MrPlayer.instance.state();
      }
      return st;
    }

    // Waveform round 5: one length, the frames decoded. The load answers at once with the container's 52.2 s, an
    // estimate; the peaks pass decodes the file and counts 26.1 s, and the player takes that (as MrController
    // hands it over). Its own search for the end at load (a seek and bisect) is gone: it measured the seek map.
    test('an MP3 whose header overstates its length: the container length at load, the decoded one after the peaks',
        () async {
      _mrDir.createSync(recursive: true);
      final f = _writeOverstatedMp3('${_mrDir.path}/mr_xing.mp3');
      files.add(f);
      final mr = MrPlayer.instance;
      final loaded = await mr.load(f.path);
      expect(loaded.error, isNull);
      final r = await ask({'path': f.path, 'count': 160});
      expect(r['error'], isNull, reason: '$r');
      expect(r['complete'], isTrue);
      await mr.setDuration(f.path, r['durationMs'] as int);
      var s = await lengthSettles(26122);
      print('RESULT mr xing: load=${loaded.durationMs} peaks=${r['durationMs']} state=${s.durationMs}');
      expect(loaded.durationMs, greaterThan(40000), reason: 'provisional: what the container says');
      expect(s.durationMs - 26122, inInclusiveRange(-100, 100));
      // a length for another file is not this one's
      await mr.setDuration('${_mrDir.path}/other.mp3', 1000);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      s = await mr.state();
      expect(s.durationMs - 26122, inInclusiveRange(-100, 100));
      await mr.unload();
    }, timeout: _long);

    // 2.1 s of audio fits the player's buffer: it is decoded to its end right after the load, and that end is the
    // length, with no peaks pass.
    test('an MP3 the player decodes to its end has the length it decoded', () async {
      _mrDir.createSync(recursive: true);
      final f = _writeOverstatedMp3('${_mrDir.path}/mr_xing_short.mp3', frames: 80);
      files.add(f);
      final mr = MrPlayer.instance;
      final loaded = await mr.load(f.path);
      final s = await lengthSettles(2090);
      print('RESULT mr xing short: load=${loaded.error ?? loaded.durationMs} state=${s.durationMs} ${s.state}');
      await mr.unload();
      expect(loaded.error, isNull);
      expect(s.durationMs - 2090, inInclusiveRange(-100, 100));
      expect(s.state, MrPlayState.paused);
    }, timeout: _long);

    // The reverse: the container says 58.0 s, the file holds 66.1 s. Peaks and player stopped at the container's
    // length, so the last 8 s had no bars and could not be reached. (62 s claimed / 58 s held: as before.)
    test('an MP3 whose header understates its length is whole: peaks to its end, a seek into the rest', () async {
      _mrDir.createSync(recursive: true);
      final f = _writeOverstatedMp3('${_mrDir.path}/peaks_under.mp3', frames: 2529, claimed: 2220);
      final g = _writeOverstatedMp3('${_mrDir.path}/peaks_over.mp3', frames: 2220, claimed: 2373);
      files.addAll([f, g]);
      final r = await ask({'path': f.path, 'count': 160});
      final again = await ask({'path': f.path, 'count': 160});
      final o = await ask({'path': g.path, 'count': 160});
      print('RESULT peaks 58/66: ${r['error'] ?? r['durationMs']} complete=${r['complete']} '
          'cached=${again['cached']}; 62/58: ${o['error'] ?? o['durationMs']} complete=${o['complete']}');
      expect(r['error'], isNull, reason: '$r');
      expect((r['durationMs'] as int) - 66063, inInclusiveRange(-100, 100));
      expect(r['complete'], isTrue);
      expect(again['cached'], isTrue);
      expect(o['error'], isNull, reason: '$o');
      expect((o['durationMs'] as int) - 57991, inInclusiveRange(-100, 100));
      expect(o['complete'], isTrue);

      final mr = MrPlayer.instance;
      final loaded = await mr.load(f.path);
      expect(loaded.error, isNull);
      await mr.setDuration(f.path, r['durationMs'] as int);
      var s = await lengthSettles(66063);
      expect(s.durationMs - 66063, inInclusiveRange(-100, 100));
      await mr.seek(62000);
      final sw = Stopwatch()..start();
      s = await mr.state();
      while (s.positionMs < 61900 && s.state == MrPlayState.paused && sw.elapsedMilliseconds < 10000) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        s = await mr.state();
      }
      print('RESULT mr 58/66: load=${loaded.durationMs} state=${s.durationMs} seek 62000: pos=${s.positionMs} '
          '${s.state} after ${sw.elapsedMilliseconds}ms');
      await mr.unload();
      expect(s.state, MrPlayState.paused, reason: 'a seek past the container length is not an error');
      expect(s.positionMs, inInclusiveRange(61900, 62000));
    }, timeout: _long);

    /// The player's state once its position is [want] ms (to 100 ms), or as it is after 10 s.
    Future<MrPlayerState> positionSettles(int want) async {
      final sw = Stopwatch()..start();
      var st = await MrPlayer.instance.state();
      while ((st.positionMs - want).abs() > 100 && sw.elapsedMilliseconds < 10000) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        st = await MrPlayer.instance.state();
      }
      return st;
    }

    // Waveform round 6. A length that was decoded is stored with the song and handed to the next load: it is the
    // length from then on, in the answer and as the seek limit. (Every load answered with the container's 52.2 s
    // again, and it stood until the file had been decoded once more.)
    test('a stored decoded length is the length from the load on', () async {
      _mrDir.createSync(recursive: true);
      final f = _writeOverstatedMp3('${_mrDir.path}/mr_xing_known.mp3');
      files.add(f);
      final mr = MrPlayer.instance;
      final loaded = await mr.load(f.path, durationMs: 26122, decoded: true);
      final s = await mr.state();
      await mr.seek(40000);
      final at = await positionSettles(26122);
      // a stored length that is not marked as decoded is the import's: the container's stands
      final plain = await mr.load(f.path, durationMs: 26122);
      await mr.unload();
      print('RESULT mr xing known: load=${loaded.error ?? loaded.durationMs} state=${s.durationMs} '
          'seek 40000: pos=${at.positionMs} ${at.state}; not decoded: load=${plain.error ?? plain.durationMs}');
      expect(loaded.error, isNull);
      expect(loaded.durationMs, 26122);
      expect(s.durationMs, 26122);
      expect(at.positionMs, inInclusiveRange(26000, 26200));
      expect(at.state, MrPlayState.paused);
      expect(plain.durationMs, greaterThan(40000));
    }, timeout: _long);

    // A seek made while the container's 52.2 s were the limit is past the end once the decoded 26.1 s arrive. The
    // position stayed where it was, beyond the length.
    test('a position past the decoded length comes back to it when the length arrives', () async {
      _mrDir.createSync(recursive: true);
      final f = _writeOverstatedMp3('${_mrDir.path}/mr_xing_seek.mp3');
      files.add(f);
      final mr = MrPlayer.instance;
      final loaded = await mr.load(f.path);
      await mr.seek(40000);
      final before = await positionSettles(40000);
      await mr.setDuration(f.path, 26122);
      final s = await positionSettles(26122);
      await mr.unload();
      print('RESULT mr xing seek: load=${loaded.error ?? loaded.durationMs} seek 40000: pos=${before.positionMs} '
          '${before.state}; after the length: ${s.durationMs} pos=${s.positionMs} ${s.state}');
      expect(loaded.error, isNull);
      expect(before.positionMs, inInclusiveRange(39900, 40000));
      expect(s.durationMs, 26122);
      expect(s.positionMs, inInclusiveRange(26000, 26200));
      expect(s.state, MrPlayState.paused);
    }, timeout: _long);

    // A seek to where the file has no audio any more (the player was given a length above what it holds; the
    // container says 58.0 s, so the 66.1 s are reached by reading on). The position is where the audio ended, not
    // where the seek asked to be, and the next seek does not wait behind it.
    test('a seek past the end of the audio lands where the audio ends', () async {
      _mrDir.createSync(recursive: true);
      final f = _writeOverstatedMp3('${_mrDir.path}/mr_under_seek.mp3', frames: 2529, claimed: 2220);
      files.add(f);
      final mr = MrPlayer.instance;
      final loaded = await mr.load(f.path);
      await mr.setDuration(f.path, 70000);
      final len = await lengthSettles(70000);
      await mr.seek(69000);
      final s = await positionSettles(66063);
      await mr.seek(1000);
      final t = await positionSettles(1000);
      await mr.unload();
      print('RESULT mr 58/66 past the end: load=${loaded.error ?? loaded.durationMs} length=${len.durationMs} '
          'seek 69000: pos=${s.positionMs} ${s.state}; seek 1000: pos=${t.positionMs} ${t.state}');
      expect(loaded.error, isNull);
      expect(s.positionMs - 66063, inInclusiveRange(-100, 100));
      expect(s.state, MrPlayState.paused, reason: 'the end of the audio is not an error');
      expect(t.positionMs, inInclusiveRange(900, 1000));
    }, timeout: _long);

    /// The peak of the first audio the player's buffer got after a seek to [ms], a place inside the length it has
    /// for the file (a DEBUG build reports it); -1: no audio within [waitMs].
    Future<double> peakAfterSeek(int ms, {int waitMs = 10000}) async {
      const audio = MethodChannel('com.dailightstudio.echomic/audio');
      await MrPlayer.instance.seek(ms);
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < waitMs) {
        final s = (await audio.invokeMethod<Map<Object?, Object?>>('mrState'))!;
        final peak = (s['firstPeak'] as num?)?.toDouble() ?? -1;
        if (((s['positionMs'] as num).toInt() - ms).abs() <= 100 && peak > 0) return peak;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      return -1;
    }

    // Waveform round 7, item 4. Where a seek lands, told by the audio (the position the player reports is the one
    // it was asked for). The file is VBR, 64 kbps then 128, and its header says twice its length: a seek that maps
    // the time onto the bytes in a straight line, or by that header, lands seconds away. Each second of it has a
    // level of its own, 1.5 dB above the one before.
    test('a seek in an MP3 whose header overstates its length lands on that time of the audio', () async {
      _mrDir.createSync(recursive: true);
      final f = writeMp3('${_mrDir.path}/mr_marker.mp3', markerFrames(1000), claimed: 2000);
      files.add(f);
      final mr = MrPlayer.instance;
      final r = await ask({'path': f.path, 'count': 160});
      expect(r['error'], isNull, reason: '$r');
      expect((r['durationMs'] as int) - 26122, inInclusiveRange(-100, 100));
      final loaded = await mr.load(f.path);
      expect(loaded.error, isNull);
      await mr.setDuration(f.path, r['durationMs'] as int);
      await lengthSettles(26122);

      // second 0 is second 0 wherever in it a seek lands
      final base = await peakAfterSeek(400);
      // forward, into the 128 kbps half, back, and near the end; .4: the first chunk stays inside the second
      const targets = [5400, 20400, 10400, 25400, 13400, 1400];
      final landed = <double>[];
      for (final ms in targets) {
        final p = await peakAfterSeek(ms);
        landed.add(p > 0 && base > 0 ? 4 * math.log(p / base) / math.ln2 : double.nan);
      }
      await mr.unload();
      print('RESULT mr marker: load=${loaded.durationMs} peaks=${r['durationMs']} base=$base '
          'seeks to $targets land on the audio of second ${[for (final s in landed) s.toStringAsFixed(2)]}');
      expect(base, greaterThan(0), reason: 'no audio after the seek to 400 ms');
      for (var i = 0; i < targets.length; i++) {
        expect((landed[i] - targets[i] ~/ 1000).abs(), lessThan(0.6),
            reason: 'the seek to ${targets[i]} ms landed on the audio of second ${landed[i]}');
      }
    }, timeout: _long);

    // Waveform round 7, item 3. Frames in the middle of a file that cannot be decoded are not its end: what was
    // read up to them is shown, and is not stored as the length of the file. (Or the decoder steps over them:
    // then the file is whole.) What must not be is a file cut there and stored as complete while there is audio
    // after that place. Whether there is, the player says: loaded with no length given, it goes by the container's;
    // it is seeked past that place (where the container has anything there).
    test('an MP3 with frames that cannot be decoded in its middle is not stored as ending there', () async {
      _mrDir.createSync(recursive: true);
      final rnd = math.Random(7);
      final kinds = <String, Uint8List Function()>{
        'zeros': () => Uint8List(417),
        'ones': () => Uint8List(417)..fillRange(0, 417, 0xFF),
        'noise': () => Uint8List.fromList([for (var i = 0; i < 417; i++) rnd.nextInt(256)]),
        // a frame header as the others have, and behind it nothing a frame can hold
        'bad_frame': () => Uint8List(417)
          ..fillRange(0, 417, 0xFF)
          ..setAll(0, [0xFF, 0xFB, 0x90, 0xC4]),
        // an MPEG2 header (22.05 kHz) in an MPEG1 44.1 kHz file
        'another_format': () => Uint8List(417)..setAll(0, [0xFF, 0xF3, 0x90, 0xC4]),
      };
      for (final k in kinds.entries) {
        final frames = [for (var i = 0; i < 1000; i++) i >= 500 && i < 510 ? k.value() : mp3Frame(gain: 190)];
        final f = writeMp3('${_mrDir.path}/peaks_bad_${k.key}.mp3', frames, claimed: 1000);
        files.add(f);
        final r = await ask({'path': f.path, 'count': 160});
        final again = await ask({'path': f.path, 'count': 160});
        expect(r['error'], isNull, reason: '${k.key}: $r');
        final length = r['durationMs'] as int;
        // the audio the player finds 3 s and 7 s past the place the peaks ended at (-1: none), and its state then:
        // "none" is a player that gave up, a read failed where the file has more audio
        var container = -1;
        final after = <double>[];
        final states = <MrPlayState>[];
        for (final ms in [length + 3000, length + 7000]) {
          final loaded = await MrPlayer.instance.load(f.path);
          container = loaded.durationMs ?? -1;
          if (ms < container - 1000) {
            after.add(await peakAfterSeek(ms, waitMs: 2000));
            states.add((await MrPlayer.instance.state()).state);
          }
          await MrPlayer.instance.unload();
        }
        print('RESULT peaks bad middle (${k.key}): $length complete=${r['complete']} again cached=${again['cached']} '
            'container=$container audio after=$after player=${[for (final s in states) s.name]}');
        if (r['complete'] == true) {
          expect(after.where((p) => p > 0), isEmpty,
              reason: '${k.key}: stored as $length ms long, and there is audio after that');
          expect(states.where((s) => s != MrPlayState.paused), isEmpty,
              reason: '${k.key}: stored as $length ms long, and a read after that failed');
        } else {
          expect(again['cached'], isFalse, reason: k.key);
        }
      }
    }, timeout: _long);

    test('a float WAV with inf and NaN samples gives finite peaks, no crash', () async {
      _mrDir.createSync(recursive: true);
      // 6 s mono: 0.5 sine, with an inf, a -inf and a NaN every half second
      final s = Float32List(44100 * 6);
      for (var i = 0; i < s.length; i++) {
        s[i] = 0.5 * math.sin(2 * math.pi * 440 * i / 44100);
        if (i % 22050 == 100) s[i] = double.infinity;
        if (i % 22050 == 200) s[i] = double.negativeInfinity;
        if (i % 22050 == 300) s[i] = double.nan;
      }
      final f = writeFloatWav('${_mrDir.path}/peaks_inf.wav', s);
      files.add(f);
      final r = await ask({'path': f.path, 'count': 160});
      print('RESULT peaks inf: ${r['error'] ?? r['durationMs']}');
      expect(r['error'], isNull, reason: '$r');
      final p = r['peaks'] as Uint8List;
      expect(p.length, 160);
      // the sine, not the inf, is the loudest: every bucket holds sine peaks near the top
      expect(p.reduce(math.min), greaterThan(200), reason: '$p');
      expect((r['durationMs'] as int) - 6000, inInclusiveRange(-50, 50));
    }, timeout: _long);

    test('a path outside mr/ is bad_args', () async {
      final f = File('${_tmp.path}/peaks_outside.wav')
        ..writeAsBytesSync([
          ...wavHeader(44100, 1, 88200),
          ...Uint8List(88200),
        ]);
      try {
        expect((await ask({'path': f.path, 'count': 160}))['error'], 'bad_args');
        expect((await ask({'count': 160}))['error'], 'bad_args');
      } finally {
        f.deleteSync();
      }
    });

    test('cancel answers cancelled, or a result if it already finished', () async {
      final f = put('peaks_cancel.wav');
      final pending = ask({'path': f.path, 'count': 160});
      await peaks.invokeMethod<void>('cancel', {'key': f.path});
      final r = await pending;
      print('RESULT peaks cancel: ${r['error'] ?? 'finished first'}');
      expect(r['error'] ?? 'finished', anyOf('cancelled', 'finished'));
    }, timeout: _long);

    test('AAC (m4a) file echo pick is analysed, not cached', () async {
      if (_m4aFixture.isEmpty || !File(_m4aFixture).existsSync()) {
        print('SKIP peaks m4a: no M4A_FIXTURE ($_m4aFixture)');
        return;
      }
      final f = File('${_tmp.path}/peaks_fixture.m4a')
        ..writeAsBytesSync(File(_m4aFixture).readAsBytesSync());
      try {
        final before = pk().length;
        final sw = Stopwatch()..start();
        final r = await ask({'uri': _uri(f), 'count': 160});
        print('RESULT peaks m4a ${sw.elapsedMilliseconds}');
        expect(r['error'], isNull, reason: '$r');
        expect((r['peaks'] as Uint8List).length, 160);
        expect(r['cached'], isFalse);
        expect(pk().length, before);
      } finally {
        f.deleteSync();
      }
    });
  });

  // ---------------------------------------------------------------- reverb probe
  // What the Bluetooth monitor takes for granted about AVAudioUnitReverb and the engine graph.
  group('reverb probe', () {
    const audio = MethodChannel('com.dailightstudio.echomic/audio');

    for (final (rate, channels) in const [
      (48000, 1),
      (44100, 1),
      (48000, 2),
      (44100, 2),
    ]) {
      test('dry path and monitor graph, $rate Hz ${channels}ch', () async {
        final r = await audio.invokeMethod<Map<Object?, Object?>>(
            'debugReverbProbe',
            {'sampleRate': rate.toDouble(), 'channels': channels});
        print('RESULT reverb probe: rate=$rate channels=$channels $r');
        expect(r, isNotNull, reason: 'the offline engine failed');
        final refGain = r!['refGain'] as num;
        expect(refGain.isFinite, isTrue);
        expect(refGain, greaterThan(0));
        expect(r['dryAtZero'], isTrue);
        expect(r['wetAtZero'] as num, lessThan(0.001));
        expect(r['interpErr'] as num, lessThan(0.01));
        expect((r['table'] as List).first as num, closeTo(1, 0.01));
        expect(r['eqCancel'] as num, lessThanOrEqualTo(-80));
        expect(r['thirdBus'], isTrue);
        final cycles = (r['pullOrder'] as List).cast<List>();
        expect(cycles, isNotEmpty);
        for (final cycle in cycles) {
          final pulls = cycle.cast<List>();
          expect(pulls.map((p) => p[0]).toList(), [0, 2], reason: 'bus 0, then bus 2: $cycle');
          // same sample time and frame count
          expect(pulls[1].sublist(1), pulls[0].sublist(1), reason: '$cycle');
        }
      }, timeout: _long);
    }
  });

  // ---------------------------------------------------------------- bt monitor
  // The Bluetooth monitor on the live engine. A simulator has no Bluetooth route: debugBtMonitor forces it.
  group('bt monitor', () {
    const audio = MethodChannel('com.dailightstudio.echomic/audio');

    Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));
    Future<Map<Object?, Object?>> route() async =>
        (await audio.invokeMethod<Map<Object?, Object?>>('routeInfo'))!;
    Future<void> mode(bool on) => audio.invokeMethod<void>('setBtMonitor', {'on': on});
    Future<void> force(bool on) => audio.invokeMethod<void>('debugBtMonitor', {'force': on});
    // Read only: no 'force', so the engine does not re-evaluate the mode for the question.
    Future<bool> active() async =>
        (await audio.invokeMethod<Map<Object?, Object?>>('debugBtMonitor'))!['active'] as bool;

    test('toggles, echo changes and recordings on the live engine', () async {
      const eventChannel = EventChannel('com.dailightstudio.echomic/events');
      final records = <Map<Object?, Object?>>[];
      var engineStopped = false;
      final states = <Object?>[]; // btMonitorState of the route events
      final sub = eventChannel.receiveBroadcastStream().listen((e) {
        final m = e as Map<Object?, Object?>;
        if (m['type'] == 'record' && m['recording'] == false) records.add(m);
        if (m['type'] == 'state' && m['running'] == false) engineStopped = true;
        if (m['type'] == 'route') states.add(m['btMonitorState']);
      });
      Future<Object?> state() async => (await route())['btMonitorState'];

      // One take; `during` runs while it records.
      Future<void> take(Future<void> Function() during) async {
        final before = records.length;
        expect(await audio.invokeMethod<bool>('startRecording'), isTrue);
        await during();
        expect(records.length, before, reason: 'the take ended on its own: ${records.lastOrNull}');
        await audio.invokeMethod<void>('stopRecording');
        for (var i = 0; i < 40 && records.length == before; i++) {
          await wait(50);
        }
        expect(records.length, before + 1);
        final r = records.last;
        final path = r['path'] as String;
        cleanup.add(path);
        // The engine deletes an unreadable take and reports 'error' with 0 ms.
        expect(r['reason'], 'user', reason: '$r');
        expect(r['durationMs'] as int, greaterThan(1000), reason: '$r');
        expect(File(path).lengthSync(), greaterThan(0));
      }

      var started = false;
      try {
        // Voice processing (the built-in speaker) keeps the mode off; a Bluetooth route has none.
        await audio.invokeMethod<void>('setSpeakerAec', {'enabled': false});
        await audio.invokeMethod<void>('setReverbMix', {'mix': 0.3});
        try {
          started = await audio.invokeMethod<bool>('start') ?? false;
        } on PlatformException catch (e) {
          print('engine start threw ${e.code}: ${e.message}');
        }
        if (!started) {
          print('SKIPPED bt monitor asserts: audio engine did not start on this runner '
              '(no audio device or no microphone permission)');
          return;
        }
        await wait(2000);
        await force(true);
        for (var i = 0; i < 600 && (await route())['btMonitorSupported'] != true; i++) {
          await wait(100);
        }
        expect((await route())['btMonitorSupported'], isTrue, reason: 'the reverb probe did not pass');

        for (var i = 0; i < 10; i++) {
          await mode(i.isEven);
          await audio.invokeMethod<void>('setEchoDelay', {'delayMs': i.isEven ? 120.0 : 300.0});
          await audio.invokeMethod<void>('setEchoFeedback', {'feedback': i.isEven ? 0.35 : 0.5});
          await wait(150);
        }
        await mode(true);
        await wait(1500);
        final first = await route();
        print('RESULT bt monitor: $first');
        expect(engineStopped, isFalse);
        expect(first['latencyMs'], isNotNull, reason: 'not running');
        expect(await active(), isTrue);
        expect(first['btMonitorState'], 'on', reason: '$first');
        expect(first['btMonitorProbe'], 'ok', reason: '$first');
        await wait(2000);
        final second = await route();
        expect(second['btMonitorMisses'], first['btMonitorMisses'], reason: '$second');

        await take(() async {
          await wait(2000);
          expect(await active(), isTrue, reason: 'a take that keeps the dry voice leaves the mode on');
          expect(await state(), 'on');
        });
        await mode(false);
        await wait(500);
        expect(await state(), 'off');
        await take(() => wait(2000));
        // Started with the mode off: the take taps the limiter, so the dry voice stays until it ends.
        await take(() async {
          await wait(700);
          await mode(true);
          await wait(800);
          expect(await active(), isFalse, reason: 'held at the full voice during this take');
          expect(await state(), 'held');
          await wait(700);
        });
        await wait(500);
        expect(await active(), isTrue, reason: 'the hold ends with the take');
        expect(await state(), 'on');
        expect(states, containsAllInOrder(<Object>['held', 'on']), reason: 'pushed on each change');

        // The auto-tune hold keeps the voice in; a short one does not flip the state.
        states.clear();
        Future<void> tune(bool on) => audio.invokeMethod<void>('setAutotuneHold', {'on': on});
        await tune(true);
        await wait(100);
        await tune(false);
        await wait(700);
        expect(states, isNot(contains('tuned')));
        await tune(true);
        await wait(900);
        expect(await state(), 'tuned');
        await tune(false);
        await wait(200);
        expect(await state(), 'on');
        expect(states, containsAllInOrder(<Object>['tuned', 'on']));
        expect(engineStopped, isFalse);

        // Off while the engine is not running, and pushed again after a quick restart.
        await audio.invokeMethod<void>('stop');
        expect(await state(), 'off');
        states.clear();
        expect(await audio.invokeMethod<bool>('start'), isTrue);
        await wait(500);
        expect(states, contains('on'));
      } finally {
        await mode(false);
        await force(false);
        if (started) await audio.invokeMethod<void>('stop');
        await audio.invokeMethod<void>('setSpeakerAec', {'enabled': true});
        await sub.cancel();
      }
    }, timeout: _long);

    // What is heard and what is recorded, with the native test tone in place of the mic (a 100 ms burst every
    // 1.3 s). debugTestTone returns the mean square folded on that period in 10 ms bins: of the output since
    // the last call, or of a take.
    test('audio content: the dry voice leaves the output and stays in a take', () async {
      const eventChannel = EventChannel('com.dailightstudio.echomic/events');
      final records = <Map<Object?, Object?>>[];
      final sub = eventChannel.receiveBroadcastStream().listen((e) {
        final m = e as Map<Object?, Object?>;
        if (m['type'] == 'record' && m['recording'] == false) records.add(m);
      });
      Future<List<double>> tone({bool? on, String? file}) async {
        final r = await audio.invokeMethod<Map<Object?, Object?>>('debugTestTone', {'on': on, 'file': file});
        return (r!['bins'] as List<Object?>).cast<double>();
      }

      // Six bins inside the burst: two past its first bin above half the maximum (echoes are 10 dB down).
      int burst(List<double> bins) {
        final half = bins.isEmpty ? 0.0 : bins.reduce(math.max) / 2;
        expect(half, greaterThan(0), reason: 'silence: $bins');
        for (var i = 0; i < bins.length; i++) {
          if (bins[i] > half && bins[(i + bins.length - 1) % bins.length] <= half) return i + 2;
        }
        fail('no burst: $bins');
      }

      double level(List<double> bins, int at) {
        var sum = 0.0;
        for (var i = 0; i < 6; i++) {
          sum += bins[(at + i) % bins.length];
        }
        return 10 * math.log(sum / 6 + 1e-20) / math.ln10;
      }

      Future<List<double>> heard() async {
        await wait(2000); // the switch and the tails settle
        await tone(); // drop what came before
        await wait(3900);
        return tone();
      }

      Future<String> take() async {
        final before = records.length;
        expect(await audio.invokeMethod<bool>('startRecording'), isTrue);
        await wait(4500);
        await audio.invokeMethod<void>('stopRecording');
        for (var i = 0; i < 40 && records.length == before; i++) {
          await wait(50);
        }
        expect(records.length, before + 1);
        final r = records.last;
        final path = r['path'] as String;
        cleanup.add(path);
        expect(r['reason'], 'user', reason: '$r');
        return path;
      }

      var started = false;
      try {
        await audio.invokeMethod<void>('setSpeakerAec', {'enabled': false});
        await audio.invokeMethod<void>('setBoost', {'enabled': false});
        await audio.invokeMethod<void>('setFrequencyShift', {'enabled': false});
        // Feedback 0.3 takes the dry voice out completely; without reverb the burst's window holds it alone.
        await audio.invokeMethod<void>('setReverbMix', {'mix': 0.0});
        await audio.invokeMethod<void>('setEchoDelay', {'delayMs': 400.0});
        await audio.invokeMethod<void>('setEchoFeedback', {'feedback': 0.3});
        try {
          started = await audio.invokeMethod<bool>('start') ?? false;
        } on PlatformException catch (e) {
          print('engine start threw ${e.code}: ${e.message}');
        }
        if (!started) {
          print('SKIPPED bt audio asserts: audio engine did not start on this runner '
              '(no audio device or no microphone permission)');
          return;
        }
        await wait(2000);
        await force(true);
        for (var i = 0; i < 600 && (await route())['btMonitorSupported'] != true; i++) {
          await wait(100);
        }
        expect((await route())['btMonitorSupported'], isTrue, reason: 'the reverb probe did not pass');

        await tone(on: true);
        final off = await heard();
        final at = burst(off);
        await mode(true);
        final on = await heard();
        expect((await route())['btMonitorState'], 'on');
        await mode(false);
        final back = await heard();
        print('RESULT bt audio output: off ${level(off, at).toStringAsFixed(1)} dB, '
            'on ${level(on, at).toStringAsFixed(1)} dB, off again ${level(back, at).toStringAsFixed(1)} dB');
        expect(level(on, at), lessThanOrEqualTo(level(off, at) - 30));
        expect(on.reduce(math.max), greaterThan(off.reduce(math.max) * 0.03), reason: 'the echo is still heard');
        expect(level(back, at), closeTo(level(off, at), 1.0));

        await mode(true);
        await wait(1000);
        final withMode = await tone(file: await take());
        await mode(false);
        await wait(1000);
        final without = await tone(file: await take());
        final a = level(withMode, burst(withMode));
        final b = level(without, burst(without));
        print('RESULT bt audio takes: mode on ${a.toStringAsFixed(1)} dB, off ${b.toStringAsFixed(1)} dB');
        expect(a, closeTo(b, 1.0));
      } finally {
        if (started) await tone(on: false);
        await mode(false);
        await force(false);
        if (started) await audio.invokeMethod<void>('stop');
        await audio.invokeMethod<void>('setSpeakerAec', {'enabled': true});
        await sub.cancel();
      }
    }, timeout: _long);

    // The delay measurement: the simulator has no speaker to hear, so loopbackMs feeds the probe its own
    // chirps that much later (port uid 'debug' while forced).
    test('delay measurement: loopback, nothing heard, refused and cancelled', () async {
      const eventChannel = EventChannel('com.dailightstudio.echomic/events');
      final records = <Map<Object?, Object?>>[];
      var engineStopped = false;
      final sub = eventChannel.receiveBroadcastStream().listen((e) {
        final m = e as Map<Object?, Object?>;
        if (m['type'] == 'record' && m['recording'] == false) records.add(m);
        if (m['type'] == 'state' && m['running'] == false) engineStopped = true;
      });
      Future<Map<Object?, Object?>> measure() async =>
          (await audio.invokeMethod<Map<Object?, Object?>>('measureBtDelay'))!;
      Future<void> loopback(double ms) => audio.invokeMethod<void>('debugBtMonitor', {'loopbackMs': ms});
      Future<void> stopTake() async {
        final before = records.length;
        await audio.invokeMethod<void>('stopRecording');
        for (var i = 0; i < 40 && records.length == before; i++) {
          await wait(50);
        }
        expect(records.length, before + 1);
        final r = records.last;
        cleanup.add(r['path'] as String);
        // The engine deletes an unreadable take and reports 'error' with 0 ms.
        expect(r['reason'], 'user', reason: '$r');
        expect(r['durationMs'] as int, greaterThan(1000), reason: '$r');
      }

      var started = false;
      try {
        await audio.invokeMethod<void>('setSpeakerAec', {'enabled': false});
        try {
          started = await audio.invokeMethod<bool>('start') ?? false;
        } on PlatformException catch (e) {
          print('engine start threw ${e.code}: ${e.message}');
        }
        if (!started) {
          print('SKIPPED bt delay asserts: audio engine did not start on this runner '
              '(no audio device or no microphone permission)');
          return;
        }
        expect((await measure())['reason'], 'notBluetooth');
        await force(true);
        await wait(2000);

        await loopback(230);
        final heard = await measure();
        print('RESULT bt delay loopback: $heard');
        expect(heard['ok'], isTrue, reason: '$heard');
        expect((heard['measuredMs'] as double) - 230, inInclusiveRange(-3.0, 3.0));
        var info = await route();
        expect(info['btDelayMeasured'], isTrue);
        final extra = info['btDelayExtraMs'] as double;
        expect(extra, heard['extraMs']);
        expect((info['latencyMs'] as double) - 230, inInclusiveRange(-15.0, 15.0), reason: '$info');

        // Still used after stop and start.
        await audio.invokeMethod<void>('stop');
        await wait(500);
        engineStopped = false;
        expect(await audio.invokeMethod<bool>('start'), isTrue);
        await wait(2000);
        info = await route();
        expect(info['btDelayMeasured'], isTrue);
        expect(info['btDelayExtraMs'], extra);
        expect((info['latencyMs'] as double) - 230, inInclusiveRange(-15.0, 15.0), reason: '$info');

        await loopback(0);
        final silent = await measure();
        print('RESULT bt delay no loopback: $silent');
        expect(silent['ok'], isFalse);
        expect(silent['reason'], 'notHeard', reason: '$silent');
        expect((await route())['btDelayExtraMs'], extra);

        expect(await audio.invokeMethod<bool>('startRecording'), isTrue);
        expect((await measure())['reason'], 'recording');
        await wait(1500);
        await stopTake();

        await loopback(230);
        final running = measure();
        await wait(1000);
        expect((await measure())['reason'], 'busy');
        expect(await audio.invokeMethod<bool>('startRecording'), isTrue);
        expect((await running)['reason'], 'cancelled');
        await wait(2000);
        await stopTake();
        expect((await route())['btDelayExtraMs'], extra);

        // Switching the mode off cancels too.
        final switchedOff = measure();
        await wait(1000);
        await mode(false);
        expect((await switchedOff)['reason'], 'cancelled');
        expect((await route())['btDelayExtraMs'], extra);

        await wait(500);
        final first = await route();
        await wait(1500);
        final second = await route();
        expect(second['btMonitorMisses'], first['btMonitorMisses'], reason: '$second');
        expect(second['latencyMs'], isNotNull, reason: 'not running');
        expect(engineStopped, isFalse);
      } finally {
        await loopback(0);
        await force(false);
        if (started) await audio.invokeMethod<void>('stop');
        await audio.invokeMethod<void>('setSpeakerAec', {'enabled': true});
        await sub.cancel();
      }
    }, timeout: _long);
  });
}
