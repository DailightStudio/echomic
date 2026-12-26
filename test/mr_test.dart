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
import 'package:echomic/ui_colors.dart';
import 'package:echomic/waveform.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'consent_mock.dart';
import 'contrast.dart';

const _audio = MethodChannel('com.dailightstudio.echomic/audio');
const _peaksCh = MethodChannel('com.dailightstudio.echomic/peaks');
const _events = EventChannel('com.dailightstudio.echomic/events');
const _import = MethodChannel('com.dailightstudio.echomic/mr_import');
const _importEvents =
    EventChannel('com.dailightstudio.echomic/mr_import_events');
const _permissions = MethodChannel('flutter.baseflow.com/permissions/methods');
const _wakelock =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';

MrFile _file(String name,
        {String title = 'Song',
        int durationMs = 60000,
        int bytes = 10,
        bool decoded = false}) =>
    MrFile(
        id: name,
        file: '/mr/$name',
        title: title,
        durationMs: durationMs,
        bytes: bytes,
        decoded: decoded);

Map<String, Object> _nativeMap(MrFile f) => {
      'id': f.id,
      'file': f.file,
      'title': f.title,
      'durationMs': f.durationMs,
      'bytes': f.bytes,
      if (f.decoded) 'decoded': true,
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

    // Waveform round 6, item 2: the flag that says "this length was decoded" is stored with it.
    test('a decoded length keeps its mark through a reload and a lost index',
        () async {
      final lib = MrLibrary();
      await lib.add(_file('a.mp3', durationMs: 52244));
      expect(lib.items.single.decoded, isFalse, reason: "the container's");
      expect(await lib.setDuration('/mr/a.mp3', 26122, decoded: true), isTrue);
      expect(await lib.setDuration('/mr/a.mp3', 26122, decoded: true), isFalse);
      expect(lib.find('/mr/a.mp3')!.decoded, isTrue);
      expect(lib.find('/mr/zz.mp3'), isNull);

      final again = MrLibrary();
      await again.load();
      expect(again.items.single.durationMs, 26122);
      expect(again.items.single.decoded, isTrue);

      // The index is gone: the sidecar's copy of the length comes back with its mark.
      SharedPreferences.setMockInitialValues({});
      final fresh = MrLibrary();
      await fresh.load();
      await fresh.reconcile([
        _file('a.mp3', durationMs: 26122, decoded: true),
        _file('b.mp3', durationMs: 9000),
      ]);
      expect(fresh.find('/mr/a.mp3')!.decoded, isTrue);
      expect(fresh.find('/mr/b.mp3')!.decoded, isFalse);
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
  late List<MethodCall> peaksCalls;
  // The default reply is an error, which gives null peaks like a device without the plugin.
  late Future<Object?> Function(MethodCall) peaksReply;
  var mrSupported = true;
  var nativeFiles = <MrFile>[];
  final logged = <String, Map<String, Object>>{};
  var routeOutput = 'wired';
  var routeExtra = <String, Object?>{};
  late Future<Object?> Function() mrLoadReply;
  late Future<Object?> Function()? listReply;
  late Future<Object?> Function(MethodCall)? importReply;

  void installChannels() {
    audioCalls = [];
    importCalls = [];
    peaksCalls = [];
    engineSink = null;
    importSink = null;
    messenger.setMockMethodCallHandler(_audio, (call) async {
      audioCalls.add(call);
      switch (call.method) {
        case 'routeInfo':
          return <String, Object?>{'output': routeOutput, ...routeExtra};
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
      if (call.method == 'setDuration') return true;
      return null;
    });
    messenger.setMockMethodCallHandler(_peaksCh, (call) {
      peaksCalls.add(call);
      return peaksReply(call);
    });
    messenger.setMockMethodCallHandler(_permissions, (call) async {
      if (call.method == 'requestPermissions') {
        return {for (final id in call.arguments as List) id: 1};
      }
      return null;
    });
    messenger.setMockMessageHandler(_wakelock,
        (_) async => const StandardMessageCodec().encodeMessage(<Object?>[]));
    mockConsent();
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
    messenger.setMockMethodCallHandler(_peaksCh, null);
    messenger.setMockMethodCallHandler(_permissions, null);
    messenger.setMockMessageHandler(_wakelock, null);
    unmockConsent();
    messenger.setMockStreamHandler(_events, null);
    messenger.setMockStreamHandler(_importEvents, null);
  }

  setUp(() {
    mrSupported = true;
    nativeFiles = [];
    routeOutput = 'wired';
    routeExtra = {};
    mrLoadReply = () async => {'durationMs': 90000};
    listReply = null;
    importReply = null;
    peaksReply = (_) async => {'error': 'unreadable'};
    logged.clear();
    Analytics.logTap = (name, params) => logged[name] = params;
    SharedPreferences.setMockInitialValues({'guideShown': true});
    installChannels();
  });

  tearDown(() {
    Analytics.logTap = null;
    sessionClock = DateTime.now;
    final watch = Stopwatch()..start();
    recordClock = () => watch.elapsed;
    MrController.available = false;
    Premium.reset();
    Ads.removed.value = false;
    removeChannels();
  });

  group('MR free cap rule', () {
    const sec = Duration(seconds: 1);
    test('cut only when the MR played, the take is 60 s and not entitled', () {
      bool cut(bool mr, int s, bool ent) =>
          mrFreeCapReached(mrPlayed: mr, elapsed: sec * s, entitled: ent);
      expect(kMrFreeRecordSeconds, 60);
      expect(cut(true, 59, false), isFalse);
      expect(cut(true, 60, false), isTrue);
      expect(cut(true, 600, false), isTrue);
      expect(cut(false, 600, false), isFalse, reason: 'voice only is free');
      expect(cut(true, 600, true), isFalse, reason: 'Premium or a trial');
    });
  });

  group('MrController', () {
    List<Object?> deleted() => importCalls
        .where((c) => c.method == 'delete')
        .map((c) => (c.arguments as Map)['file'])
        .toList();

    group('a deleted MR waiting for its undo', () {
      Future<MrController> started() async {
        final c = MrController()..onMessage = (_) {};
        await c.init();
        return c;
      }

      MrItem item(MrController c, String title) =>
          c.library.items.firstWhere((i) => i.title == title);

      test('is deleted at the next start, not adopted back as a new MR',
          () async {
        nativeFiles = [_file('a.mp3'), _file('b.mp3', title: 'Other')];
        final c = await started();
        await c.deleteItem(item(c, 'Other'));
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getStringList(kMrPendingDeleteKey), ['b.mp3']);
        expect(deleted(), isEmpty, reason: 'the undo window keeps the file');

        // the app is killed here: the file is still on disk
        importCalls.clear();
        final next = await started();
        expect(next.library.items.map((i) => i.title), ['Song']);
        expect(deleted(), ['/mr/b.mp3']);
        expect(prefs.getStringList(kMrPendingDeleteKey), isNull);
        expect(prefs.getString(kMrIndexKey), isNot(contains('b.mp3')));
        next.dispose();
        c.dispose();
      });

      test('a file that cannot be deleted stays out of the library', () async {
        nativeFiles = [_file('a.mp3'), _file('b.mp3', title: 'Other')];
        SharedPreferences.setMockInitialValues({
          kMrPendingDeleteKey: ['b.mp3'],
        });
        importReply =
            (call) async => call.method == 'delete' ? false : _noReply;
        final c = await started();
        expect(c.library.items.map((i) => i.title), ['Song']);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getStringList(kMrPendingDeleteKey), ['b.mp3'],
            reason: 'tried again at the next start');
        c.dispose();
      });

      test('undo and commit both clear the pending record', () async {
        nativeFiles = [_file('a.mp3'), _file('b.mp3', title: 'Other')];
        final c = await started();
        final prefs = await SharedPreferences.getInstance();
        await c.deleteItem(item(c, 'Other'));
        await c.undoDelete();
        expect(prefs.getStringList(kMrPendingDeleteKey), isNull);
        expect(c.library.items.length, 2);

        await c.deleteItem(item(c, 'Other'));
        await c.commitDelete();
        expect(deleted(), ['/mr/b.mp3']);
        expect(prefs.getStringList(kMrPendingDeleteKey), isNull);
        c.dispose();
      });

      test('a second delete keeps both on record until each file is gone',
          () async {
        nativeFiles = [
          _file('a.mp3', title: 'One'),
          _file('b.mp3', title: 'Two'),
        ];
        final c = await started();
        final prefs = await SharedPreferences.getInstance();
        await c.deleteItem(item(c, 'One'));
        await c.deleteItem(item(c, 'Two'));
        expect(deleted(), ['/mr/a.mp3']);
        expect(prefs.getStringList(kMrPendingDeleteKey), ['b.mp3']);
        c.dispose();
      });
    });

    group('peaks of the loaded song', () {
      Map<String, Object> reply([int v = 200]) => {
            'peaks': Uint8List.fromList(List.filled(kPeakCount, v)),
            'durationMs': 90000,
            'cached': false,
          };
      List<MethodCall> sent(String m) =>
          peaksCalls.where((c) => c.method == m).toList();
      Future<void> settle() => Future<void>.delayed(Duration.zero);

      test('are set after a load and cleared (and cancelled) by close',
          () async {
        peaksReply = (_) async => reply();
        final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
        await c.init();
        expect(await c.load(_item('a.mp3')), isTrue);
        await settle();
        expect(c.peaks, hasLength(kPeakCount));
        expect(sent('peaks').single.arguments,
            {'path': '/mr/a.mp3', 'count': kPeakCount});

        await c.close();
        expect(c.peaks, isNull);
        expect(sent('cancel').single.arguments, {'key': '/mr/a.mp3'});
        c.dispose();
      });

      test('a late reply for a song that was closed is ignored', () async {
        final slow = Completer<Object?>();
        peaksReply = (_) => slow.future;
        final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
        await c.init();
        await c.load(_item('a.mp3'));
        await settle();
        await c.close();
        slow.complete(reply());
        await settle();
        expect(c.peaks, isNull);
        c.dispose();
      });

      test('a late reply for the previous song does not replace the new one',
          () async {
        final first = Completer<Object?>();
        peaksReply = (call) => (call.arguments as Map)['path'] == '/mr/a.mp3'
            ? first.future
            : Future.value(reply(7));
        final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
        await c.init();
        await c.load(_item('a.mp3'));
        await c.load(_item('b.mp3'));
        await settle();
        expect(c.peaks!.first, 7);
        first.complete(reply());
        await settle();
        expect(c.peaks!.first, 7);
        expect(sent('cancel').single.arguments, {'key': '/mr/a.mp3'});
        c.dispose();
      });

      test('an error reply leaves no peaks', () async {
        final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
        await c.init();
        expect(await c.load(_item('a.mp3')), isTrue);
        await settle();
        expect(c.peaks, isNull);
        c.dispose();
      });

      test('a load refused while recording keeps the old song and its peaks',
          () async {
        peaksReply = (_) async => reply(9);
        final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
        await c.init();
        expect(await c.load(_item('a.mp3')), isTrue);
        await settle();
        expect(c.peaks, isNotNull);
        mrLoadReply = () async => {'error': 'recording'};
        expect(await c.load(_item('b.mp3')), isFalse);
        expect(c.loaded!.file, '/mr/a.mp3');
        expect(c.peaks, isNotNull, reason: 'a.mp3 is still loaded');
        expect(sent('cancel'), isEmpty);
        c.dispose();
      });

      test('peaks keep the decoded length for the waveform scale', () async {
        peaksReply = (_) async => {...reply(), 'durationMs': 85000};
        final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
        await c.init();
        await c.load(_item('a.mp3'));
        await settle();
        expect(c.peaksDurationMs, 85000);
        await c.close();
        expect(c.peaksDurationMs, 0);
        c.dispose();
      });

      // Waveform round 5: the container's length is an estimate (an MP3's Xing header can say twice, or less
      // than, what the file holds). The length is the frames decoded, from the peaks pass or from the player.
      group('the decoded length is the length', () {
        List<Object?> told(List<MethodCall> calls, String m) =>
            [for (final c in calls.where((c) => c.method == m)) c.arguments];

        test('whole peaks replace the container length everywhere', () async {
          mrLoadReply = () async => {'durationMs': 52244};
          peaksReply = (_) async => {...reply(), 'durationMs': 26122};
          nativeFiles = [_file('a.mp3', durationMs: 52244)];
          final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
          await c.init();
          final slow = Completer<Object?>();
          final answer = peaksReply;
          peaksReply = (call) async {
            await slow.future;
            return answer(call);
          };
          await c.load(c.library.items.single);
          await settle();
          expect(c.durationMs, 52244, reason: 'provisional until decoded');
          slow.complete(null);
          await settle();
          await settle();
          expect(c.durationMs, 26122);
          expect(c.peaksDurationMs, 26122);
          expect(c.library.items.single.durationMs, 26122);
          expect(told(audioCalls, 'mrDuration'), [
            {'path': '/mr/a.mp3', 'ms': 26122}
          ]);
          expect(told(importCalls, 'setDuration'), [
            {'file': '/mr/a.mp3', 'durationMs': 26122}
          ]);
          await c.seek(40000);
          expect(told(audioCalls, 'mrSeek').last, {'ms': 26122});
          final again = MrLibrary();
          await again.load();
          expect(again.items.single.durationMs, 26122);
          expect(again.items.single.decoded, isTrue);
          c.dispose();
        });

        // Round 6, item 2: the next load answered with the container's 52 s again, and the card showed it
        // until the file had been decoded once more.
        test('a stored decoded length is the length from the load on',
            () async {
          // a native side that still answers with the container's: the card does not go by it
          mrLoadReply = () async => {'durationMs': 52244};
          nativeFiles = [_file('a.mp3', durationMs: 26122, decoded: true)];
          final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
          await c.init();
          await c.load(c.library.items.single);
          expect(told(audioCalls, 'mrLoad'), [
            {'path': '/mr/a.mp3', 'durationMs': 26122, 'decoded': true}
          ]);
          expect(c.durationMs, 26122);
          await c.seek(40000);
          expect(told(audioCalls, 'mrSeek').last, {'ms': 26122});
          c.dispose();
        });

        test('a length the import stored is not sent as decoded', () async {
          mrLoadReply = () async => {'durationMs': 52244};
          nativeFiles = [_file('a.mp3', durationMs: 50000)];
          final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
          await c.init();
          await c.load(c.library.items.single);
          expect(told(audioCalls, 'mrLoad'), [
            {'path': '/mr/a.mp3', 'durationMs': 50000}
          ]);
          expect(c.durationMs, 52244);
          c.dispose();
        });

        test('once counted, the same list entry loads with the decoded length',
            () async {
          mrLoadReply = () async => {'durationMs': 52244};
          peaksReply = (_) async => {...reply(), 'durationMs': 26122};
          nativeFiles = [_file('a.mp3', durationMs: 52244)];
          final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
          await c.init();
          final tile = c.library.items.single; // what a list row holds
          await c.load(tile);
          await settle();
          await settle();
          expect(c.durationMs, 26122);
          await c.load(tile);
          expect(told(audioCalls, 'mrLoad').last,
              {'path': '/mr/a.mp3', 'durationMs': 26122, 'decoded': true});
          expect(c.durationMs, 26122);
          c.dispose();
        });

        // Round 6, item 9: the list had the length, so the sidecar write that failed was never made again.
        test('a sidecar write that failed is made again at the next count',
            () async {
          var ok = false;
          importReply =
              (call) async => call.method == 'setDuration' ? ok : _noReply;
          nativeFiles = [_file('a.mp3', durationMs: 90000)];
          final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
          await c.init();
          await c.load(c.library.items.single);
          c.onMrEvent({'type': 'mr', 'durationMs': 66000});
          await settle();
          expect(told(importCalls, 'setDuration'), hasLength(1));
          expect(c.library.items.single.durationMs, 66000,
              reason: 'the list has the length');
          expect(c.library.items.single.decoded, isFalse,
              reason: 'not marked: the sidecar does not have it');
          // the app is restarted; the song is loaded and counted again
          final next = MrController(peaks: PeaksClient())..onMessage = (_) {};
          await next.init();
          await next.load(next.library.items.single);
          expect(told(audioCalls, 'mrLoad').last,
              {'path': '/mr/a.mp3', 'durationMs': 66000});
          ok = true;
          next.onMrEvent({'type': 'mr', 'durationMs': 66000});
          await settle();
          expect(told(importCalls, 'setDuration'), [
            {'file': '/mr/a.mp3', 'durationMs': 66000},
            {'file': '/mr/a.mp3', 'durationMs': 66000},
          ]);
          expect(next.library.items.single.decoded, isTrue);
          next.onMrEvent({'type': 'mr', 'durationMs': 66000});
          await settle();
          expect(told(importCalls, 'setDuration'), hasLength(2));
          next.dispose();
          c.dispose();
        });

        test('a container that says less is corrected upwards', () async {
          mrLoadReply = () async => {'durationMs': 58000};
          peaksReply = (_) async => {...reply(), 'durationMs': 66063};
          final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
          await c.init();
          await c.load(_item('a.mp3'));
          await settle();
          expect(c.durationMs, 66063);
          await c.seek(62000);
          expect(told(audioCalls, 'mrSeek').last, {'ms': 62000});
          c.dispose();
        });

        test('a decode that stopped early is not a length', () async {
          peaksReply =
              (_) async => {...reply(), 'durationMs': 20000, 'complete': false};
          nativeFiles = [_file('a.mp3', durationMs: 90000)];
          final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
          await c.init();
          await c.load(c.library.items.single);
          await settle();
          expect(c.peaksDurationMs, 20000);
          expect(c.durationMs, 90000);
          expect(c.library.items.single.durationMs, 90000);
          expect(told(audioCalls, 'mrDuration'), isEmpty);
          expect(told(importCalls, 'setDuration'), isEmpty);
          c.dispose();
        });

        test('the length the player found at the end of the file is taken',
            () async {
          nativeFiles = [_file('a.mp3', durationMs: 90000)];
          final c = MrController(peaks: PeaksClient())..onMessage = (_) {};
          await c.init();
          c.onMrEvent({'type': 'mr', 'durationMs': 66000});
          expect(c.durationMs, 0, reason: 'nothing is loaded');
          await c.load(c.library.items.single);
          await settle();
          expect(c.durationMs, 90000);
          var notified = 0;
          c.addListener(() => notified++);
          c.onMrEvent({'type': 'mr', 'durationMs': 66000});
          await settle();
          expect(c.durationMs, 66000);
          expect(notified, 1);
          expect(c.state, MrPlayState.paused);
          expect(c.library.items.single.durationMs, 66000);
          expect(told(importCalls, 'setDuration'), [
            {'file': '/mr/a.mp3', 'durationMs': 66000}
          ]);
          // the same length again (the peaks pass after it) stores nothing twice
          c.onMrEvent({'type': 'mr', 'durationMs': 66000});
          await settle();
          expect(told(importCalls, 'setDuration'), hasLength(1));
          c.dispose();
        });
      });

      test('a committed delete forgets the memory copy', () async {
        peaksReply = (_) async => reply();
        nativeFiles = [_file('a.mp3'), _file('b.mp3', title: 'Other')];
        final client = PeaksClient();
        final c = MrController(peaks: client)..onMessage = (_) {};
        await c.init();
        final a = c.library.items.firstWhere((i) => i.title == 'Song');
        await c.load(a);
        await settle();
        await c.load(c.library.items.firstWhere((i) => i.title == 'Other'));
        await settle();
        expect(sent('peaks'), hasLength(2));
        await c.deleteItem(a);
        await c.commitDelete();
        await client.forFile(a.file);
        expect(sent('peaks'), hasLength(3), reason: 'asked native again');
        c.dispose();
      });
    });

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

    List<Object?> deletedFiles() => importCalls
        .where((c) => c.method == 'delete')
        .map((c) => (c.arguments as Map)['file'])
        .toList();

    Future<void> loadFromRecent(WidgetTester tester) async {
      await tester.tap(find.byKey(const Key('mrAdd')));
      await tester.pumpAndSettle();
      expect(find.text('MR 파일은 이 폰 안에만 저장돼요'), findsOneWidget);
      await tester.tap(find.text('Song'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
    }

    testWidgets('the first-run tip points at the MR button where the MR exists',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      await pumpHome(tester);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(find.text('이렇게 쓰세요'), findsOneWidget);
      expect(find.textContaining('3. 아래 MR 넣기로 반주를 고르세요.'), findsOneWidget);
      expect(find.textContaining('유튜브'), findsNothing);
    });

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

      // The recents section paints nothing of its own: the only background
      // behind it is the sheet's (no darker band under the divider).
      final painted = <Color>{};
      for (final w in tester.widgetList(find.ancestor(
          of: find.text('최근 MR'),
          matching: find.byWidgetPredicate((_) => true)))) {
        final Color? c = switch (w) {
          ColoredBox() => w.color,
          DecoratedBox(decoration: final BoxDecoration d) => d.color,
          Material(type: MaterialType.canvas || MaterialType.card) => w.color,
          _ => null,
        };
        if (c != null) painted.add(c);
      }
      expect(painted.length, lessThanOrEqualTo(1), reason: '$painted');

      // swipe to delete: gone from the list at once, the file waits for the sheet to close
      await tester.drag(find.text('Other'), const Offset(-600, 0));
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(find.text('Other'), findsNothing);
      expect(find.byKey(const Key('mrUndoBar')), findsOneWidget);
      expect(deletedFiles(), isEmpty);

      // undo: the row is back and the file was never touched
      await tester.tap(find.byKey(const Key('mrUndoDelete')));
      await tester.pumpAndSettle();
      expect(find.text('Other'), findsOneWidget);
      expect(find.byKey(const Key('mrUndoBar')), findsNothing);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(deletedFiles(), isEmpty);
      final kept = await SharedPreferences.getInstance();
      expect(kept.getString(kMrIndexKey), contains('/mr/b.mp3'));

      // swipe again and close the sheet: now it is final
      await tester.drag(find.text('Other'), const Offset(-600, 0));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(5, 5)); // the scrim
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(find.byKey(const Key('mrPickFile')), findsNothing);
      expect(deletedFiles(), ['/mr/b.mp3']);
    });

    testWidgets('the more menu deletes with confirm and undo', (tester) async {
      nativeFiles = [_file('a.mp3'), _file('b.mp3', title: 'Other')];
      await pumpHome(tester);
      await tester.tap(find.byKey(const Key('mrAdd')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('mrMore:/mr/b.mp3')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('삭제'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('mrDeleteConfirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mrUndoBar')), findsOneWidget);
      expect(find.text('Other'), findsNothing);
    });

    testWidgets('a long press deletes too (no swipe needed), with undo',
        (tester) async {
      nativeFiles = [_file('a.mp3'), _file('b.mp3', title: 'Other')];
      await pumpHome(tester);
      await tester.tap(find.byKey(const Key('mrAdd')));
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Other'));
      await tester.pumpAndSettle();
      expect(find.text('이 MR을 지울까요? 바로 되돌릴 수 있어요'), findsOneWidget);
      await tester.tap(find.byKey(const Key('mrDeleteConfirm')));
      await tester.pumpAndSettle();
      expect(find.text('Other'), findsNothing);
      expect(find.text("'Other' 삭제했어요"), findsOneWidget);
      await tester.tap(find.byKey(const Key('mrUndoDelete')));
      await tester.pumpAndSettle();
      expect(find.text('Other'), findsOneWidget);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(deletedFiles(), isEmpty);

      // a cancelled dialog deletes nothing
      await tester.longPress(find.text('Other'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('취소'));
      await tester.pumpAndSettle();
      expect(find.text('Other'), findsOneWidget);
      expect(find.byKey(const Key('mrUndoBar')), findsNothing);
    });

    testWidgets('a second delete makes the first one final', (tester) async {
      nativeFiles = [
        _file('a.mp3', title: 'One'),
        _file('b.mp3', title: 'Two'),
      ];
      await pumpHome(tester);
      await tester.tap(find.byKey(const Key('mrAdd')));
      await tester.pumpAndSettle();
      await tester.drag(find.text('One'), const Offset(-600, 0));
      await tester.pumpAndSettle();
      await tester.drag(find.text('Two'), const Offset(-600, 0));
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(deletedFiles(), ['/mr/a.mp3']);
      expect(find.text("'Two' 삭제했어요"), findsOneWidget);
    });

    testWidgets('going to the background makes a pending delete final',
        (tester) async {
      nativeFiles = [_file('a.mp3'), _file('b.mp3', title: 'Other')];
      await pumpHome(tester);
      await tester.tap(find.byKey(const Key('mrAdd')));
      await tester.pumpAndSettle();
      await tester.drag(find.text('Other'), const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mrUndoBar')), findsOneWidget);
      expect(deletedFiles(), isEmpty);

      // Back to resumed only after the tree is gone: resuming the live home screen starts a store lookup.
      addTearDown(() => tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      for (final st in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(st);
      }
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(deletedFiles(), ['/mr/b.mp3']);
      // frames are off while hidden or paused: step back to inactive to draw one
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.byKey(const Key('mrUndoBar')), findsNothing,
          reason: 'nothing left to undo');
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
      // The disabled glyph must still read against its disabled fill (3:1).
      final disabled = {WidgetState.disabled};
      final style = play().style!;
      final icon = style.foregroundColor!.resolve(disabled)!;
      final fill = Color.alphaBlend(
          style.backgroundColor!.resolve(disabled)!, const Color(0xFF211E2A));
      double lum(Color c) {
        double lin(double v) => v <= 0.03928
            ? v / 12.92
            : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
      }

      final hi = math.max(lum(icon), lum(fill)),
          lo = math.min(lum(icon), lum(fill));
      expect((hi + 0.05) / (lo + 0.05), greaterThanOrEqualTo(3.0),
          reason: 'disabled play icon $icon on $fill');
      expect(find.text('MR 볼륨'), findsOneWidget);
      expect(find.text('00:00'), findsOneWidget);
      expect(find.text('01:30'), findsOneWidget);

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

    testWidgets('a playing MR holds the bluetooth delay measurement',
        (tester) async {
      SharedPreferences.setMockInitialValues(
          {'guideShown': true, 'btMonitor': true});
      routeOutput = 'bluetooth';
      routeExtra = {
        'btMonitorSupported': true,
        'btDelayMeasured': false,
        'btMonitorState': 'on',
      };
      nativeFiles = [_file('a.mp3')];
      await pumpHome(tester);
      await loadFromRecent(tester);
      await startEngine(tester);
      TextButton button() =>
          tester.widget<TextButton>(find.byKey(const Key('btDelayButton')));
      expect(button().onPressed, isNotNull);
      await tester.tap(find.byKey(const Key('mrPlay')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(find.text('녹음이나 반주를 멈춘 뒤 맞출 수 있어요'), findsOneWidget);
      expect(button().onPressed, isNull);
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

    // ---- free cap: a saved take with the MR in it stops at 60 s without Premium ----
    group('free cap', () {
      late DateTime now;
      var mono = Duration.zero; // the take's clock: never jumps
      final t0 = DateTime(2026, 12, 21, 12);

      void moveTo(int seconds) {
        now = t0.add(Duration(seconds: seconds));
        mono = Duration(seconds: seconds);
      }

      int stopCalls() =>
          audioCalls.where((c) => c.method == 'stopRecording').length;

      Future<void> send(WidgetTester tester, Map<String, Object?> e) async {
        engineSink!.success(e);
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
      }

      // An engine level event 50 ms apart carries the MR transport.
      Future<void> level(WidgetTester tester, int seconds,
          {int mrState = 2}) async {
        moveTo(seconds);
        await send(tester, {
          'type': 'level',
          'rms': 0.1,
          'mrState': mrState,
          'mrPos': seconds * 1000
        });
      }

      Future<void> playMr(WidgetTester tester) async {
        await tester.tap(find.byKey(const Key('mrPlay')));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
      }

      Future<void> startTake(WidgetTester tester,
          {bool mrPlaying = true, bool loadMr = true}) async {
        nativeFiles = [_file('a.mp3')];
        await pumpHome(tester);
        if (loadMr) await loadFromRecent(tester);
        await startEngine(tester);
        if (mrPlaying) await playMr(tester);
        moveTo(0);
        await send(tester, {'type': 'record', 'recording': true});
      }

      Future<void> nativeStop(WidgetTester tester, int ms,
          {String reason = 'user'}) async {
        await send(tester, {
          'type': 'record',
          'recording': false,
          'reason': reason,
          'durationMs': ms,
          'path': '/r.m4a',
        });
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }

      setUp(() {
        now = t0;
        mono = Duration.zero;
        sessionClock = () => now;
        recordClock = () => mono;
      });

      testWidgets('a take with the MR is stopped and saved at 60 s',
          (tester) async {
        await startTake(tester);
        await level(tester, 30);
        await level(tester, 59);
        expect(stopCalls(), 0);
        expect(find.byType(SnackBar), findsNothing);

        await level(tester, 60);
        expect(stopCalls(), 1);
        await level(tester, 61); // a second level event before the stop lands
        expect(stopCalls(), 1, reason: 'one stop, not one per event');

        await nativeStop(tester, 60400);
        expect(logged['record_stop'],
            {'reason': 'mr_free_cap', 'duration_s': 60, 'mr': 1});
        expect(find.text(kMrFreeCapMessage), findsOneWidget,
            reason: 'the saved card, no snackbar');
        expect(find.text('반주가 들어간 녹음은 무료로 60초까지 저장돼요'), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
        expect(find.text('녹음 저장됨 · 1:00'), findsOneWidget);
        expect(find.byKey(const Key('savedCard')), findsOneWidget);
        // a normal save: counts for the review prompt, not a failure
        expect(logged.containsKey('save_fail'), isFalse);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getInt('engSavedRecordings'), 1);
        // the MR keeps playing: nothing was sent to pause it
        expect(audioCalls.map((c) => c.method), isNot(contains('mrPause')));
      });

      testWidgets('the wall clock set back mid-take does not lift the cap',
          (tester) async {
        await startTake(tester);
        await level(tester, 30);
        // the user sets the clock back 2 h: only the monotonic clock moves on
        now = t0.subtract(const Duration(hours: 2));
        mono = const Duration(seconds: 59);
        await send(tester, {'type': 'level', 'rms': 0.1, 'mrState': 2});
        expect(stopCalls(), 0);
        mono = const Duration(seconds: 60);
        await send(tester, {'type': 'level', 'rms': 0.1, 'mrState': 2});
        expect(stopCalls(), 1, reason: 'capped at 60 s of the take');
      });

      testWidgets('a wall clock forward correction does not cut early',
          (tester) async {
        await startTake(tester);
        await level(tester, 10);
        now = t0.add(const Duration(hours: 3));
        await send(tester, {'type': 'level', 'rms': 0.1, 'mrState': 2});
        expect(stopCalls(), 0);
      });

      testWidgets('a user stop in flight stays a user stop at the cap',
          (tester) async {
        final semantics = tester.ensureSemantics();
        await startTake(tester);
        await level(tester, 59);
        await tester.tap(find.bySemanticsLabel('녹음 정지'));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
        expect(stopCalls(), 1, reason: 'the user stop');
        await level(tester, 61); // native has not answered yet
        expect(stopCalls(), 1, reason: 'the cap does not stop a second time');
        await nativeStop(tester, 59500);
        expect(logged['record_stop']!['reason'], 'user');
        expect(find.text(kMrFreeCapMessage), findsNothing);
        expect(find.byType(SnackBar), findsNothing);
        semantics.dispose();
      });

      testWidgets('the 프리미엄 action logs the gate and opens the sheet',
          (tester) async {
        await startTake(tester);
        await level(tester, 61);
        await nativeStop(tester, 60400);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.byKey(const Key('savedPremiumLink')));
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 500));
        expect(logged['premium_gate'], {'feature': 'mr_rec'});
        expect(find.byKey(const Key('premiumHeadline')), findsOneWidget);
        expect(find.textContaining('60초 넘게 저장하려면'), findsOneWidget);
        // this device has an MR: the perk is listed, and the trial sentence names it
        expect(find.text('반주가 들어간 녹음 60초 넘게 저장'), findsOneWidget);
      });

      testWidgets('voice only is not cut, a late MR start cuts at once',
          (tester) async {
        await startTake(tester, mrPlaying: false);
        await level(tester, 90, mrState: 1);
        expect(stopCalls(), 0);
        await playMr(tester);
        expect(stopCalls(), 0, reason: 'the next level event decides');
        await level(tester, 91);
        expect(stopCalls(), 1);
        await nativeStop(tester, 91000);
        expect(logged['record_stop']!['reason'], 'mr_free_cap');
        expect(logged['record_stop']!['mr'], 1);
      });

      testWidgets('an owner is never cut', (tester) async {
        Ads.removed.value = true;
        await startTake(tester);
        await level(tester, 61);
        await level(tester, 300);
        expect(stopCalls(), 0);
        await nativeStop(tester, 300000);
        expect(logged['record_stop']!['reason'], 'user');
        expect(find.text(kMrFreeCapMessage), findsNothing);
      });

      testWidgets('buying during the take lifts the cap', (tester) async {
        await startTake(tester);
        await level(tester, 40);
        Ads.removed.value = true;
        await level(tester, 61);
        expect(stopCalls(), 0);
      });

      testWidgets(
          'the record button counts down to the limit while the MR plays',
          (tester) async {
        final semantics = tester.ensureSemantics();
        await startTake(tester);
        await level(tester, 45);
        expect(find.text('0:45'), findsOneWidget);
        expect(find.text('/ 1:00'), findsOneWidget);
        final node = tester.getSemantics(find.bySemanticsLabel('녹음 정지'));
        expect(node.value, '0분 45초 녹음됨, 무료 녹음 15초 남음');
        await level(tester, 59);
        expect(find.text('0:59'), findsOneWidget);
        expect(tester.getSemantics(find.bySemanticsLabel('녹음 정지')).value,
            '0분 59초 녹음됨, 무료 녹음 1초 남음');
        semantics.dispose();
      });

      testWidgets('the countdown caption says how many seconds are left',
          (tester) async {
        await startTake(tester);
        await level(tester, 45);
        expect(find.text('15초 남음'), findsOneWidget);
        await level(tester, 59);
        expect(find.text('1초 남음'), findsOneWidget);
      });

      testWidgets('the saved card offers Premium after a free-cap stop only',
          (tester) async {
        await startTake(tester);
        await level(tester, 61);
        await nativeStop(tester, 60400, reason: 'mr_free_cap');
        expect(find.byKey(const Key('savedPremiumLink')), findsOneWidget);
      });

      testWidgets('the saved card has no Premium link for an owner',
          (tester) async {
        Ads.removed.value = true;
        await startTake(tester);
        await level(tester, 61);
        await nativeStop(tester, 60400, reason: 'mr_free_cap');
        expect(find.byKey(const Key('savedCard')), findsOneWidget);
        expect(find.byKey(const Key('savedPremiumLink')), findsNothing);
      });

      testWidgets('voice only (no MR loaded) shows the plain time, aloud too',
          (tester) async {
        final semantics = tester.ensureSemantics();
        await startTake(tester, mrPlaying: false, loadMr: false);
        await level(tester, 45, mrState: 0);
        expect(find.text('0:45'), findsOneWidget);
        expect(find.text('/ 1:00'), findsNothing);
        expect(tester.getSemantics(find.bySemanticsLabel('녹음 정지')).value,
            '0분 45초 녹음됨');
        semantics.dispose();
      });

      testWidgets(
          'an MR that is loaded but not played yet already shows the limit',
          (tester) async {
        final semantics = tester.ensureSemantics();
        await startTake(tester, mrPlaying: false);
        await level(tester, 10, mrState: 1);
        expect(find.text('/ 1:00'), findsOneWidget,
            reason:
                'visible before the MR is pressed: a late start cuts at once');
        expect(tester.getSemantics(find.bySemanticsLabel('녹음 정지')).value,
            '0분 10초 녹음됨, 무료 녹음 50초 남음');
        expect(stopCalls(), 0, reason: 'nothing is cut until the MR plays');
        semantics.dispose();
      });

      testWidgets('an owner sees no countdown and no free limit line',
          (tester) async {
        Ads.removed.value = true;
        await startTake(tester);
        await level(tester, 45);
        expect(find.text('0:45'), findsOneWidget);
        expect(find.text('/ 1:00'), findsNothing);
        expect(find.byKey(const Key('mrFreeCapNote')), findsNothing);
      });

      testWidgets('the MR card says the free limit before the take starts',
          (tester) async {
        nativeFiles = [_file('a.mp3')];
        await pumpHome(tester);
        expect(find.byKey(const Key('mrFreeCapNote')), findsNothing,
            reason: 'nothing loaded yet');
        await loadFromRecent(tester);
        expect(find.text('무료 녹음은 60초까지'), findsOneWidget);
      });

      testWidgets('a take that started in a trial is not cut when it ends',
          (tester) async {
        final base = DateTime(2026, 12, 21, 12);
        var wall = base;
        Premium.now = () => wall;
        var mono = Duration.zero;
        Premium.uptime = () => mono;
        addTearDown(Premium.reset);
        await Premium.load();
        await Premium.grantTrial(const Duration(minutes: 15));
        await startTake(tester);
        await level(tester, 61);
        expect(stopCalls(), 0, reason: 'trial running: entitled');
        wall = base.add(const Duration(minutes: 16));
        mono = const Duration(minutes: 16);
        await level(tester, 62);
        expect(stopCalls(), 0, reason: 'the take keeps what it started with');
        expect(find.text('/ 1:00'), findsNothing);
        await level(tester, 300);
        expect(stopCalls(), 0);
        await nativeStop(tester, 300000);
        expect(logged['record_stop']!['reason'], 'user');
        expect(find.text(kMrFreeCapMessage), findsNothing);
        Premium.reset(); // the expiry timer is not ours to leave behind
      });

      testWidgets('a take that starts after the trial ended is cut',
          (tester) async {
        final base = DateTime(2026, 12, 21, 12);
        var wall = base;
        Premium.now = () => wall;
        var mono = Duration.zero;
        Premium.uptime = () => mono;
        addTearDown(Premium.reset);
        await Premium.load();
        await Premium.grantTrial(const Duration(minutes: 15));
        wall = base.add(const Duration(minutes: 16));
        mono = const Duration(minutes: 16);
        await startTake(tester);
        await level(tester, 61);
        expect(stopCalls(), 1);
        Premium.reset();
      });
    });

    group('waveform', () {
      setUp(() => PeaksClient.instance.forget('/mr/a.mp3'));
      tearDown(() => PeaksClient.instance.forget('/mr/a.mp3'));

      // the card also holds the volume slider; the seek slider spans the 90 s song
      Finder seekSlider() =>
          find.byWidgetPredicate((w) => w is Slider && w.max == 90000);

      Finder painter() => find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is WaveformPainter);

      testWidgets('peaks draw the waveform over the one slider',
          (tester) async {
        peaksReply = (_) async => {
              'peaks': Uint8List.fromList(List.filled(kPeakCount, 100)),
              'durationMs': 90000,
              'cached': false,
            };
        nativeFiles = [_file('a.mp3')];
        await pumpHome(tester);
        await loadFromRecent(tester);
        expect(painter(), findsOneWidget);
        expect(seekSlider(), findsOneWidget);
        final sem = find.bySemanticsLabel('재생 위치');
        expect(sem, findsOneWidget);
        expect(tester.getSize(sem).height, greaterThanOrEqualTo(48));
      });

      testWidgets('the unplayed bars are 3:1 against the neon and the card',
          (tester) async {
        peaksReply = (_) async => {
              'peaks': Uint8List.fromList(List.filled(kPeakCount, 100)),
              'durationMs': 90000,
              'cached': false,
            };
        nativeFiles = [_file('a.mp3')];
        await pumpHome(tester);
        await loadFromRecent(tester);
        final p =
            tester.widget<CustomPaint>(painter()).painter! as WaveformPainter;
        expectWaveformReadable(p, [kPanel]);
      });

      testWidgets('a tap at 75% of the waveform seeks to about 75%',
          (tester) async {
        peaksReply = (_) async => {
              'peaks': Uint8List.fromList(List.filled(kPeakCount, 100)),
              'durationMs': 90000,
              'cached': false,
            };
        nativeFiles = [_file('a.mp3')];
        await pumpHome(tester);
        await loadFromRecent(tester);
        final box = tester.getRect(painter());
        await tester.tapAt(Offset(box.left + box.width * 0.75, box.center.dy));
        await tester.pump();
        final seek = audioCalls.lastWhere((c) => c.method == 'mrSeek');
        final ms = (seek.arguments as Map)['ms'] as int;
        expect(ms, closeTo(90000 * 0.75, 90000 * 0.03));
      });

      testWidgets(
          'whole peaks give the song its length: slider and bars span it',
          (tester) async {
        peaksReply = (_) async => {
              'peaks': Uint8List.fromList(List.filled(kPeakCount, 100)),
              'durationMs': 72000, // the container said 90000 ms
              'cached': false,
            };
        nativeFiles = [_file('a.mp3')];
        await pumpHome(tester);
        await loadFromRecent(tester);
        final p =
            tester.widget<CustomPaint>(painter()).painter! as WaveformPainter;
        expect(p.span, 1);
        expect(seekSlider(), findsNothing);
        expect(find.byWidgetPredicate((w) => w is Slider && w.max == 72000),
            findsOneWidget);
      });

      testWidgets('bars are scaled when the decode stopped early',
          (tester) async {
        peaksReply = (_) async => {
              'peaks': Uint8List.fromList(List.filled(kPeakCount, 100)),
              'durationMs': 72000, // the card's song is 90000 ms
              'cached': false,
              'complete': false,
            };
        nativeFiles = [_file('a.mp3')];
        await pumpHome(tester);
        await loadFromRecent(tester);
        final p =
            tester.widget<CustomPaint>(painter()).painter! as WaveformPainter;
        expect(p.span, closeTo(0.8, 1e-9));
      });

      testWidgets(
          'bars show only the first part when a partial decode is longer',
          (tester) async {
        peaksReply = (_) async => {
              'peaks': Uint8List.fromList(List.filled(kPeakCount, 100)),
              'durationMs': 108000, // the card's song is 90000 ms
              'cached': false,
              'complete': false,
            };
        nativeFiles = [_file('a.mp3')];
        await pumpHome(tester);
        await loadFromRecent(tester);
        final p =
            tester.widget<CustomPaint>(painter()).painter! as WaveformPainter;
        expect(p.span, closeTo(1.2, 1e-9));
      });

      // Partial peaks whose length is nowhere near the track's cannot be mapped to it (they were clamped to
      // a span of 20 and drawn against the wrong time): no waveform, the plain slider.
      for (final ms in [90000 * 21, 4000]) {
        testWidgets(
            'partial peaks $ms ms long for the 90 s song keep the plain slider',
            (tester) async {
          peaksReply = (_) async => {
                'peaks': Uint8List.fromList(List.filled(kPeakCount, 100)),
                'durationMs': ms,
                'cached': false,
                'complete': false,
              };
          nativeFiles = [_file('a.mp3')];
          await pumpHome(tester);
          await loadFromRecent(tester);
          expect(painter(), findsNothing);
          expect(seekSlider(), findsOneWidget);
          expect(tester.getSize(find.bySemanticsLabel('재생 위치')).height, 48);
        });
      }

      testWidgets('while the peaks are pending the plain slider shows',
          (tester) async {
        peaksReply = (_) => Completer<Object?>().future;
        nativeFiles = [_file('a.mp3')];
        await pumpHome(tester);
        await loadFromRecent(tester);
        expect(painter(), findsNothing);
        expect(seekSlider(), findsOneWidget);
        expect(tester.getSize(find.bySemanticsLabel('재생 위치')).height, 48);
      });

      testWidgets('an error reply keeps the plain slider', (tester) async {
        nativeFiles = [_file('a.mp3')];
        await pumpHome(tester);
        await loadFromRecent(tester);
        expect(painter(), findsNothing);
        expect(seekSlider(), findsOneWidget);
      });
    });

    testWidgets('a seek drag does not outlive its song', (tester) async {
      nativeFiles = [_file('a.mp3')];
      await pumpHome(tester);
      await loadFromRecent(tester);
      expect(find.text('00:00'), findsOneWidget);

      final slider = find.byType(Slider).first;
      final g = await tester.startGesture(tester.getCenter(slider));
      await g.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(find.text('00:00'), findsNothing); // thumb is mid-track

      await tester.tap(find.byKey(const Key('mrClose')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(find.byKey(const Key('mrAdd')), findsOneWidget);

      await loadFromRecent(tester);
      expect(find.text('00:00'), findsOneWidget,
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
