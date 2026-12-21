import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:echomic/ads.dart';
import 'package:echomic/analytics.dart';
import 'package:echomic/audio_engine.dart';
import 'package:echomic/home_screen.dart';
import 'package:echomic/mr.dart';
import 'package:echomic/mr_import.dart';
import 'package:echomic/mr_player.dart';
import 'package:echomic/premium.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _audio = MethodChannel('com.dailightstudio.echomic/audio');
const _events = EventChannel('com.dailightstudio.echomic/events');
const _import = MethodChannel('com.dailightstudio.echomic/mr_import');
const _importEvents =
    EventChannel('com.dailightstudio.echomic/mr_import_events');
const _permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
const _wakelock =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';
const _ump = 'plugins.flutter.io/google_mobile_ads/ump';

MrFile _file(String name,
        {String title = 'Song', int durationMs = 60000, int bytes = 10}) =>
    MrFile(
        id: name,
        file: '/mr/$name',
        title: title,
        durationMs: durationMs,
        bytes: bytes);

Map<String, Object> _nativeMap(MrFile f) => {
      'id': f.id,
      'file': f.file,
      'title': f.title,
      'durationMs': f.durationMs,
      'bytes': f.bytes,
    };

const _noReply = Object();

MrItem _item(String name, {String title = 'Song'}) => MrItem(
    file: '/mr/$name', title: title, durationMs: 1, addedAt: 0, lastUsedAt: 0);

double _hz(int midi) => 440 * math.pow(2, (midi - 69) / 12).toDouble();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  group('MrLibrary', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('mm:ss', () {
      expect(formatMmSs(0), '00:00');
      expect(formatMmSs(999), '00:00');
      expect(formatMmSs(65000), '01:05');
      expect(formatMmSs(75 * 60000), '75:00');
      expect(formatMmSs(-5), '00:00');
    });

    test('add sorts by last use and survives a reload', () async {
      var t = DateTime(2026, 1, 1);
      final lib = MrLibrary(now: () => t);
      await lib.add(_file('a.mp3', title: 'A'));
      t = t.add(const Duration(minutes: 1));
      await lib.add(_file('b.mp3', title: 'B'));
      expect([for (final i in lib.items) i.title], ['B', 'A']);
      t = t.add(const Duration(minutes: 1));
      await lib.touch('/mr/a.mp3');
      expect([for (final i in lib.items) i.title], ['A', 'B']);

      final again = MrLibrary();
      await again.load();
      expect([for (final i in again.items) i.title], ['A', 'B']);
      expect(again.items.first.durationMs, 60000);
    });

    test('adding a file twice keeps one entry', () async {
      final lib = MrLibrary();
      await lib.add(_file('a.mp3'));
      await lib.add(_file('a.mp3'));
      expect(lib.items, hasLength(1));
    });

    test('reconcile drops missing files, adds strays, follows a moved folder',
        () async {
      final lib = MrLibrary();
      await lib.add(_file('a.mp3', title: 'A'));
      await lib.add(_file('gone.mp3', title: 'Gone'));
      final changed = await lib.reconcile([
        MrFile(
            id: 'a',
            file: '/new/mr/a.mp3',
            title: 'A',
            durationMs: 60000,
            bytes: 10),
        _file('stray.m4a', title: 'Stray'),
      ]);
      expect(changed, isTrue);
      final byTitle = {for (final i in lib.items) i.title: i.file};
      expect(byTitle, {'A': '/new/mr/a.mp3', 'Stray': '/mr/stray.m4a'});

      final again = MrLibrary();
      await again.load();
      expect(again.items, hasLength(2));
      expect(await again.reconcile([_file('a.mp3'), _file('stray.m4a')]),
          isTrue); // path moved back
      expect(
          await again.reconcile([_file('a.mp3'), _file('stray.m4a')]), isFalse);
    });

    test('over 1 GB shows the delete hint', () async {
      final lib = MrLibrary();
      await lib.add(_file('a.mp3', bytes: kMrSizeHintBytes));
      expect(lib.overSizeHint, isFalse);
      await lib.add(_file('b.mp3', bytes: 1));
      expect(lib.overSizeHint, isTrue);
    });

    test('a corrupt index is ignored', () async {
      SharedPreferences.setMockInitialValues({kMrIndexKey: '{not json'});
      final lib = MrLibrary();
      await lib.load();
      expect(lib.items, isEmpty);
      SharedPreferences.setMockInitialValues({
        kMrIndexKey: '[{"file":"/mr/a.mp3","title":"A"}, 5, {"title":"x"}]'
      });
      await lib.load();
      expect(lib.items.single.file, '/mr/a.mp3');
    });
  });

  group('MrImport.deviceSongs on iOS', () {
    tearDown(() => messenger.setMockMethodCallHandler(_import, null));

    test('carries the imported song or the drm error', () async {
      messenger.setMockMethodCallHandler(
          _import,
          (c) async => {
                'granted': true,
                'items': [],
                'imported': {'error': 'drm'},
              });
      var d = await MrImport.instance.deviceSongs();
      expect(d.imported!.error, 'drm');
      messenger.setMockMethodCallHandler(
          _import, (c) async => {'granted': true, 'items': []});
      d = await MrImport.instance.deviceSongs();
      expect(d.granted, isTrue);
      expect(d.imported, isNull);
    });
  });

  // The app side of the channels: audio engine, MR import, both event streams.
  MockStreamHandlerEventSink? engineSink;
  MockStreamHandlerEventSink? importSink;
  late List<MethodCall> audioCalls;
  late List<MethodCall> importCalls;
  var mrSupported = true;
  var nativeFiles = <MrFile>[];
  final logged = <String, Map<String, Object>>{};
  var routeOutput = 'wired';
  late Future<Object?> Function() mrLoadReply;
  late Future<Object?> Function()? listReply;
  late Future<Object?> Function(MethodCall)? importReply;

  void installChannels() {
    audioCalls = [];
    importCalls = [];
    engineSink = null;
    importSink = null;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      audioCalls.add(call);
      switch (call.method) {
        case 'routeInfo':
          return <String, Object?>{'output': routeOutput};
        case 'start':
          return true;
        case 'mrSupported':
          return mrSupported;
        case 'mrLoad':
          return mrLoadReply();
        case 'mrPlay':
          return true;
        case 'mrUnload':
          return true;
        case 'mrState':
          return {'state': 0, 'positionMs': 0, 'durationMs': 0};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_import, (call) async {
      importCalls.add(call);
      final custom = importReply;
      if (custom != null) {
        final r = await custom(call);
        if (r != _noReply) return r;
      }
      if (call.method == 'list') {
        final custom = listReply;
        if (custom != null) return custom();
        return [for (final f in nativeFiles) _nativeMap(f)];
      }
      if (call.method == 'delete') return true;
      return null;
    });
    messenger.setMockMethodCallHandler(_permissions, (call) async {
      if (call.method == 'requestPermissions') {
        return {for (final id in call.arguments as List) id: 1};
      }
      return null;
    });
    messenger.setMockMessageHandler(_wakelock,
        (_) async => const StandardMessageCodec().encodeMessage(<Object?>[]));
    messenger.setMockMessageHandler(_ump, (data) async {
      final method = const StandardMessageCodec().readValue(ReadBuffer(data!));
      return const StandardMethodCodec().encodeSuccessEnvelope(
          method == 'ConsentInformation#canRequestAds' ? false : null);
    });
    messenger.setMockStreamHandler(_events,
        MockStreamHandler.inline(onListen: (a, s) {
      engineSink = s;
    }));
    messenger.setMockStreamHandler(_importEvents,
        MockStreamHandler.inline(onListen: (a, s) {
      importSink = s;
    }));
  }

  void removeChannels() {
    messenger.setMockMethodCallHandler(_audio, null);
    messenger.setMockMethodCallHandler(_import, null);
    messenger.setMockMethodCallHandler(_permissions, null);
    messenger.setMockMessageHandler(_wakelock, null);
    messenger.setMockMessageHandler(_ump, null);
    messenger.setMockStreamHandler(_events, null);
    messenger.setMockStreamHandler(_importEvents, null);
  }

  setUp(() {
    mrSupported = true;
    nativeFiles = [];
    routeOutput = 'wired';
    mrLoadReply = () async => {'durationMs': 90000};
    listReply = null;
    importReply = null;
    logged.clear();
    Analytics.logTap = (name, params) => logged[name] = params;
    SharedPreferences.setMockInitialValues({'guideShown': true});
    installChannels();
  });

  tearDown(() {
    Analytics.logTap = null;
    Premium.reset();
    Ads.removed.value = false;
    removeChannels();
  });

  group('MrController', () {
    test('an import event is added to the library, loaded, and logged',
        () async {
      final messages = <String>[];
      final c = MrController()..onMessage = messages.add;
      await c.init();
      expect(c.supported, isTrue);
      expect(importSink, isNotNull);

      importSink!.success({
        'type': 'imported',
        ..._nativeMap(_file('k.mp3', title: 'Kakao', durationMs: 1000)),
      });
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(c.library.items.single.title, 'Kakao');
      expect(c.loaded?.title, 'Kakao');
      expect(c.state, MrPlayState.paused);
      expect(c.durationMs, 90000);
      expect(messages, ['MR을 불러왔어요']);
      expect(audioCalls.where((m) => m.method == 'mrLoad').single.arguments,
          {'path': '/mr/k.mp3', 'durationMs': 1000});
      expect(logged['mr_import'],
          {'mr_src': 'share', 'mr_result': 'ok', 'ext': 'mp3'});
      c.dispose();
    });

    test('an import during a recording is kept but not loaded', () async {
      final c = MrController()..onMessage = (_) {};
      await c.init();
      c.setRecording(true);
      importSink!.success({'type': 'imported', ..._nativeMap(_file('r.mp3'))});
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(c.library.items, hasLength(1));
      expect(c.loaded, isNull);
      expect(audioCalls.where((m) => m.method == 'mrLoad'), isEmpty);
      expect(await c.load(c.library.items.single), isFalse);
      c.dispose();
    });

    test('import errors map to analytics results', () async {
      final c = MrController()..onMessage = (_) {};
      await c.init();
      for (final (code, result) in [
        ('drm', 'drm'),
        ('no_space', 'no_space'),
        ('permission', 'denied'),
        ('cancelled', 'cancel'),
        ('too_large', 'unreadable'),
        ('unreadable', 'unreadable'),
      ]) {
        importSink!.success({'type': 'import_error', 'code': code});
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        expect(logged['mr_import']!['mr_result'], result, reason: code);
      }
      c.dispose();
    });

    test('play needs a running session and logs mr_play once per session',
        () async {
      final c = MrController()..onMessage = (_) {};
      await c.init();
      await c.load(MrItem(
          file: '/mr/a.mp3',
          title: 'A',
          durationMs: 1,
          addedAt: 0,
          lastUsedAt: 0));
      expect(c.canPlay, isFalse);
      expect(await c.play(), isFalse);

      c.setRunning(true);
      c.onRoute(AudioOutput.wired);
      expect(await c.play(), isTrue);
      await c.pause();
      expect(await c.play(), isTrue);
      expect(logged['mr_play'], {'output': 'wired'});
      expect(c.speakerTainted, isFalse);

      c.onRoute(AudioOutput.speaker); // moved to the speaker while playing
      expect(c.speakerTainted, isTrue);
      c.setRunning(false);
      expect(c.state, MrPlayState.paused);
      c.setRunning(true); // new session starts clean
      expect(c.speakerTainted, isFalse);
      c.dispose();
    });

    test('level events carry position and state', () async {
      final c = MrController()..onMessage = (_) {};
      await c.init();
      await c.load(MrItem(
          file: '/mr/a.mp3',
          title: 'A',
          durationMs: 1,
          addedAt: 0,
          lastUsedAt: 0));
      c.onLevel({'type': 'level', 'mrPos': 4000, 'mrState': 2});
      expect(c.state, MrPlayState.playing);
      expect(c.positionMs, 4000);
      c.onLevel({'type': 'level', 'mrPos': 90000, 'mrState': 3});
      expect(c.state, MrPlayState.ended);
      c.onMrEvent({'type': 'mr', 'error': 'unsupportedRate'});
      expect(c.state, MrPlayState.error);
      expect(c.canPlay, isFalse);
      c.dispose();
    });

    test('a load that fails with anything but "recording" unloads the card',
        () async {
      final messages = <String>[];
      final c = MrController()..onMessage = messages.add;
      await c.init();
      expect(await c.load(_item('a.mp3')), isTrue);
      expect(c.loaded, isNotNull);

      mrLoadReply = () async => {'error': 'recording'};
      expect(await c.load(_item('b.mp3')), isFalse);
      expect(c.loaded?.file, '/mr/a.mp3'); // refused: native kept the song
      expect(c.state, MrPlayState.paused);

      for (final err in ['unreadable', 'unsupportedRate']) {
        mrLoadReply = () async => {'durationMs': 90000};
        expect(await c.load(_item('a.mp3')), isTrue);
        mrLoadReply = () async => {'error': err};
        expect(await c.load(_item('b.mp3')), isFalse, reason: err);
        expect(c.loaded, isNull, reason: err);
        expect(c.state, MrPlayState.none, reason: err);
        expect(c.durationMs, 0, reason: err);
      }
      c.dispose();
    });

    test('a level event without mrState while loaded means nothing is loaded',
        () async {
      final c = MrController()..onMessage = (_) {};
      await c.init();
      await c.load(_item('a.mp3'));
      c.onLevel({'type': 'level', 'mrPos': 10, 'mrState': 1});
      expect(c.loaded, isNotNull);
      c.onLevel({'type': 'level', 'rms': 0.1}); // native omits state 0
      expect(c.loaded, isNull);
      expect(c.state, MrPlayState.none);
      c.dispose();
    });

    test('a level event during a load in flight does not unload it', () async {
      final gate = Completer<Object?>();
      final c = MrController()..onMessage = (_) {};
      await c.init();
      mrLoadReply = () => gate.future;
      final f = c.load(_item('a.mp3'));
      await Future<void>.delayed(Duration.zero);
      expect(c.loading, isTrue);
      c.onLevel({'type': 'level', 'rms': 0.1});
      gate.complete({'durationMs': 5000});
      expect(await f, isTrue);
      expect(c.loaded, isNotNull);
      c.dispose();
    });

    test('a share during a user pick neither loads nor leaves importing set',
        () async {
      final pick = Completer<Object?>();
      importReply =
          (call) async => call.method == 'pick' ? pick.future : _noReply;
      final messages = <String>[];
      final c = MrController()..onMessage = messages.add;
      await c.init();
      final picking = c.pickFile();
      await Future<void>.delayed(Duration.zero);
      expect(c.importing, isTrue);

      importSink!
          .success({'type': 'imported', ..._nativeMap(_file('share.mp3'))});
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(c.library.items.single.file, '/mr/share.mp3');
      expect(c.loaded, isNull);
      expect(audioCalls.where((m) => m.method == 'mrLoad'), isEmpty);
      expect(messages.single, contains('목록에 담았어요'));
      expect(c.importing, isTrue);

      pick.complete(_nativeMap(_file('pick.mp3', title: 'Picked')));
      await picking;
      expect(c.importing, isFalse);
      expect(c.busy, isFalse);
      expect(c.loaded?.title, 'Picked');
      expect(messages.last, 'MR을 불러왔어요');
      expect(logged['mr_import']!['mr_src'], 'pick');
      c.dispose();
    });

    test('a share during a load in flight is kept and reported, not dropped',
        () async {
      final gate = Completer<Object?>();
      final messages = <String>[];
      final c = MrController()..onMessage = messages.add;
      await c.init();
      mrLoadReply = () => gate.future;
      final f = c.load(_item('a.mp3'));
      await Future<void>.delayed(Duration.zero);

      importSink!
          .success({'type': 'imported', ..._nativeMap(_file('late.mp3'))});
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(c.library.items.single.file, '/mr/late.mp3');
      expect(messages.single, contains('목록에 담았어요'));
      expect(audioCalls.where((m) => m.method == 'mrLoad'), hasLength(1));
      expect(logged['mr_import']!['mr_result'], 'ok');

      gate.complete({'durationMs': 5000});
      await f;
      expect(c.loaded?.file, '/mr/a.mp3');
      c.dispose();
    });

    test('init survives a failing listing: volume, share-in, index kept',
        () async {
      SharedPreferences.setMockInitialValues({
        'guideShown': true,
        kMrVolumeKey: 0.3,
        kMrIndexKey: jsonEncode([_item('a.mp3', title: 'Kept').toJson()]),
      });
      for (final reply in <Future<Object?> Function()>[
        () async => {'error': 'unreadable'}, // Android runOn reply
        () async => throw PlatformException(code: 'busy'),
      ]) {
        listReply = reply;
        importSink = null;
        final c = MrController()..onMessage = (_) {};
        await c.init();
        expect(c.supported, isTrue);
        expect(c.volume, closeTo(0.3, 1e-9));
        expect(importSink, isNotNull, reason: 'share-in subscribed');
        expect(c.library.items.single.title, 'Kept',
            reason: 'a failed listing must not erase the library');
        c.dispose();
      }
    });

    test('init still subscribes when the library work throws', () async {
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, kMrVolumeKey: 0.4});
      listReply = () async => [
            {'id': 'x'} // no file: MrFile.fromMap throws
          ];
      final c = MrController()..onMessage = (_) {};
      await c.init();
      expect(c.supported, isTrue);
      expect(c.volume, closeTo(0.4, 1e-9));
      expect(importSink, isNotNull);
      c.dispose();
    });

    test('supported turns true only when init is done', () async {
      final gate = Completer<Object?>();
      listReply = () => gate.future;
      final c = MrController()..onMessage = (_) {};
      final f = c.init();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(c.supported, isFalse);
      gate.complete(<Object?>[]);
      await f;
      expect(c.supported, isTrue);
      c.dispose();
    });

    test('playedInTake is true only if the MR played during the take',
        () async {
      final c = MrController()..onMessage = (_) {};
      await c.init();
      await c.load(_item('a.mp3'));
      c.setRunning(true);

      c.setRecording(true); // loaded, never played
      expect(c.playedInTake, isFalse);
      c.setRecording(false);
      expect(c.playedInTake, isFalse);

      c.setRecording(true); // starts playing mid-take (play button)
      expect(await c.play(), isTrue);
      expect(c.playedInTake, isTrue);
      c.setRecording(false);
      expect(c.playedInTake, isTrue, reason: 'readable after the stop event');

      await c.pause();
      c.setRecording(true); // new take: paused throughout
      expect(c.playedInTake, isFalse);
      c.onLevel(
          {'type': 'level', 'mrPos': 5, 'mrState': 2}); // native says playing
      expect(c.playedInTake, isTrue);
      c.setRecording(false);

      c.onLevel({'type': 'level', 'mrPos': 5, 'mrState': 2});
      c.setRecording(true); // already playing when the take starts
      expect(c.playedInTake, isTrue);
      c.dispose();
    });

    test('a failed song list is logged as unreadable, a denial as denied',
        () async {
      final c = MrController()..onMessage = (_) {};
      await c.init();
      for (final code in ['busy', 'no_activity', 'detached']) {
        importReply = (call) async => call.method == 'deviceSongs'
            ? throw PlatformException(code: code)
            : _noReply;
        logged.clear();
        final d = await c.deviceSongs();
        expect(d.failed, isTrue, reason: code);
        expect(logged['mr_import']!['mr_result'], 'unreadable', reason: code);
      }
      importReply = (call) async => call.method == 'deviceSongs'
          ? {'granted': false, 'permanentlyDenied': false, 'items': []}
          : _noReply;
      logged.clear();
      final d = await c.deviceSongs();
      expect(d.failed, isFalse);
      expect(logged['mr_import']!['mr_result'], 'denied');
      c.dispose();
    });

    test('a native MR left from before is unloaded on init', () async {
      messenger.setMockMethodCallHandler(_audio, (call) async {
        audioCalls.add(call);
        if (call.method == 'mrSupported') return true;
        if (call.method == 'mrState') {
          return {'state': 1, 'positionMs': 5, 'durationMs': 100};
        }
        return true;
      });
      final c = MrController();
      await c.init();
      expect(audioCalls.map((m) => m.method), contains('mrUnload'));
      c.dispose();
    });
  });

  group('MR card', () {
    Future<void> pumpHome(WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }

    Future<void> startEngine(WidgetTester tester) async {
      await tester.tap(find.byIcon(Icons.play_arrow_rounded));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }

    Future<void> loadFromRecent(WidgetTester tester) async {
      await tester.tap(find.byKey(const Key('mrAdd')));
      await tester.pumpAndSettle();
      expect(find.text('MR 파일은 이 폰 안에만 저장돼요'), findsNWidgets(2));
      await tester.tap(find.text('Song'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
    }

    testWidgets('hidden when the engine has no MR', (tester) async {
      mrSupported = false;
      await pumpHome(tester);
      expect(find.byKey(const Key('mrCard')), findsNothing);
      expect(find.text('MR 넣기'), findsNothing);
    });

    testWidgets('empty state offers the sheet with recent files',
        (tester) async {
      nativeFiles = [_file('a.mp3'), _file('b.mp3', title: 'Other')];
      await pumpHome(tester);
      expect(find.byKey(const Key('mrCard')), findsOneWidget);
      expect(find.text('MR 넣기'), findsOneWidget);
      await tester.tap(find.byKey(const Key('mrAdd')));
      await tester.pumpAndSettle();
      expect(find.text('파일에서 고르기'), findsOneWidget);
      expect(find.text('내 폰 노래'), findsOneWidget);
      expect(find.text('최근 MR'), findsOneWidget);
      expect(find.text('Other'), findsOneWidget);

      // swipe to delete
      await tester.drag(find.text('Other'), const Offset(-600, 0));
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(find.text('Other'), findsNothing);
      expect(
          importCalls
              .where((c) => c.method == 'delete')
              .map((c) => (c.arguments as Map)['file']),
          ['/mr/b.mp3']);
    });

    testWidgets('play is disabled until the session runs', (tester) async {
      nativeFiles = [_file('a.mp3')];
      await pumpHome(tester);
      await loadFromRecent(tester);
      expect(find.byKey(const Key('mrTitle')), findsOneWidget);
      expect(find.text('먼저 시작을 눌러 주세요'), findsOneWidget);
      IconButton play() =>
          tester.widget<IconButton>(find.byKey(const Key('mrPlay')));
      expect(play().onPressed, isNull);
      expect(find.text('MR 볼륨'), findsOneWidget);
      expect(find.text('00:00 / 01:30'), findsOneWidget);

      await startEngine(tester);
      expect(find.text('먼저 시작을 눌러 주세요'), findsNothing);
      expect(play().onPressed, isNotNull);
      await tester.tap(find.byKey(const Key('mrPlay')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(audioCalls.map((c) => c.method), contains('mrPlay'));
      expect(logged['mr_play'], {'output': 'wired'});
      expect(find.byIcon(Icons.pause), findsOneWidget);
    });

    testWidgets('load and close are disabled while recording', (tester) async {
      nativeFiles = [_file('a.mp3')];
      await pumpHome(tester);
      FilledButton add() => tester.widget<FilledButton>(find.ancestor(
          of: find.text('MR 넣기'), matching: find.byType(FilledButton)));
      expect(add().onPressed, isNotNull);
      engineSink!.success({'type': 'record', 'recording': true});
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(add().onPressed, isNull);

      engineSink!.success({
        'type': 'record',
        'recording': false,
        'reason': 'user',
        'durationMs': 3000,
        'path': '/r.m4a',
      });
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(logged['record_stop']!['mr'], 0);
      expect(add().onPressed, isNotNull);

      await loadFromRecent(tester);
      IconButton close() =>
          tester.widget<IconButton>(find.byKey(const Key('mrClose')));
      expect(close().onPressed, isNotNull);
      engineSink!.success({'type': 'record', 'recording': true});
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(close().onPressed, isNull);
      engineSink!.success({
        'type': 'record',
        'recording': false,
        'reason': 'user',
        'durationMs': 3000,
        'path': '/r.m4a',
      });
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(logged['record_stop']!['mr'], 0,
          reason: 'loaded but never played during the take');
    });

    testWidgets('record_stop mr is 1 when the MR played during the take',
        (tester) async {
      nativeFiles = [_file('a.mp3')];
      await pumpHome(tester);
      await loadFromRecent(tester);
      await startEngine(tester);
      await tester.tap(find.byKey(const Key('mrPlay')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      engineSink!.success({'type': 'record', 'recording': true});
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      engineSink!.success({
        'type': 'record',
        'recording': false,
        'reason': 'user',
        'durationMs': 3000,
        'path': '/r.m4a',
      });
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(logged['record_stop']!['mr'], 1);
    });

    testWidgets('a seek drag does not outlive its song', (tester) async {
      nativeFiles = [_file('a.mp3')];
      await pumpHome(tester);
      await loadFromRecent(tester);
      expect(find.text('00:00 / 01:30'), findsOneWidget);

      final slider = find.byType(Slider).first;
      final g = await tester.startGesture(tester.getCenter(slider));
      await g.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(find.text('00:00 / 01:30'), findsNothing); // thumb is mid-track

      await tester.tap(find.byKey(const Key('mrClose')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(find.byKey(const Key('mrAdd')), findsOneWidget);

      await loadFromRecent(tester);
      expect(find.text('00:00 / 01:30'), findsOneWidget,
          reason: 'the new song starts at 0, not at the old drag position');
      await g.up();
    });

    testWidgets('a session with the MR on the speaker gets no pitch score',
        (tester) async {
      nativeFiles = [_file('a.mp3')];
      routeOutput = 'speaker';
      await pumpHome(tester);
      await loadFromRecent(tester);
      await startEngine(tester);
      await tester.tap(find.byKey(const Key('mrPlay')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(logged['mr_play'], {'output': 'speaker'});

      for (var n = 0; n < 13; n++) {
        for (var f = 0; f < 44; f++) {
          final voiced = f < 40;
          engineSink!.success({
            'type': 'level',
            'rms': voiced ? 0.2 : 0.0,
            'hz': voiced ? _hz(60 + n % 12) : 0.0,
          });
        }
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
      await tester.pump();
      await tester.tap(find.byIcon(Icons.stop_rounded));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const Key('pitchScoreSheet')), findsNothing);
      expect(logged.containsKey('pitch_score'), isFalse);
    });
  });
}
