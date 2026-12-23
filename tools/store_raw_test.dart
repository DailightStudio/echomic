// Renders the raw app captures behind the store screenshots (tools/store_shots.py
// frames and captions them). Writes assets/screenshots/raw/{play,ios}/*.png (idle,
// recording, autotune, styles, recordings) and the premium sheet shot,
// assets/screenshots/ios_iap.png. Run from the repo root:
//     flutter test --no-pub tools/store_raw_test.dart
// Windows only (font paths). Not part of the normal test run.
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:io';
import 'dart:ui' as ui;

import 'package:echomic/home_screen.dart';
import 'package:echomic/main.dart';
import 'package:echomic/premium_sheet.dart';
import 'package:echomic/purchases.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test/consent_mock.dart';

Future<void> font(String fam, String p) async {
  final b = File(p).readAsBytesSync();
  await (FontLoader(fam)..addFont(Future.value(ByteData.view(b.buffer))))
      .load();
}

const fams = ['Roboto', 'CupertinoSystemText', 'CupertinoSystemDisplay'];
Future<void> fonts() async {
  for (final f in fams) {
    await font(f, 'C:/Windows/Fonts/NotoSansKR-VF.ttf');
  }
  await font(
    'MaterialIcons',
    'C:/dev/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf',
  );
}

// Text with no family falls to the test font: give it the app one.
InlineSpan fix(InlineSpan s) => s is TextSpan
    ? TextSpan(
        text: s.text,
        children: s.children?.map(fix).toList(),
        style: s.style?.fontFamily == null
            ? (s.style ?? const TextStyle()).copyWith(fontFamily: 'Roboto')
            : s.style,
      )
    : s;
void fixFonts(RenderObject o) {
  if (o is RenderParagraph) {
    o.text = fix(o.text);
  }
  o.visitChildren(fixFonts);
}

// The recordings list: file name -> length in seconds.
const recordings = {
  '20261223_201412': 214,
  '20261223_195836': 187,
  '20261221_221507': 241,
  '20261220_183020': 96,
  '20261218_210544': 203,
};

// Silent 48 kHz mono 16-bit PCM WAV.
Uint8List silentWav(int seconds) {
  final size = seconds * 48000 * 2;
  final wav = Uint8List(44 + size);
  final d = ByteData.sublistView(wav);
  wav.setAll(0, 'RIFF'.codeUnits);
  d.setUint32(4, 36 + size, Endian.little);
  wav.setAll(8, 'WAVEfmt '.codeUnits);
  d.setUint32(16, 16, Endian.little);
  d.setUint16(20, 1, Endian.little); // PCM
  d.setUint16(22, 1, Endian.little); // mono
  d.setUint32(24, 48000, Endian.little);
  d.setUint32(28, 48000 * 2, Endian.little);
  d.setUint16(32, 2, Endian.little);
  d.setUint16(34, 16, Endian.little);
  wav.setAll(36, 'data'.codeUnits);
  d.setUint32(40, size, Endian.little);
  return wav;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory rec;
  setUpAll(() {
    rec = Directory.systemTemp.createTempSync('echomic_shots');
    for (final e in recordings.entries) {
      File('${rec.path}/${e.key}.wav').writeAsBytesSync(silentWav(e.value));
    }
  });
  tearDownAll(() => rec.deleteSync(recursive: true));

  for (final v in ['ios', 'play']) {
    for (final shot in [
      'idle',
      'recording',
      'autotune',
      'styles',
      'recordings',
      if (v == 'ios') 'iap',
    ]) {
      testWidgets('$v $shot', (t) async {
        await t.runAsync(fonts);
        debugDefaultTargetPlatformOverride =
            v == 'ios' ? TargetPlatform.iOS : TargetPlatform.android;
        SharedPreferences.setMockInitialValues({'guideShown': true});
        MockStreamHandlerEventSink? sink;
        var mono = Duration.zero;
        recordClock = () => mono;
        final m = t.binding.defaultBinaryMessenger;
        m.setMockMethodCallHandler(
          const MethodChannel('com.dailightstudio.echomic/audio'),
          (c) async => switch (c.method) {
            'mrSupported' => v == 'play',
            'start' || 'startRecording' => true,
            // No latencyMs: an unmeasured number must not be in a store image.
            'routeInfo' => <String, Object?>{'output': 'wired'},
            'mrState' => {'state': 0, 'positionMs': 0, 'durationMs': 0},
            'recordingsDir' => rec.path,
            _ => null,
          },
        );
        m.setMockMethodCallHandler(
          const MethodChannel('com.dailightstudio.echomic/mr_import'),
          (c) async => c.method == 'list' ? <Object?>[] : null,
        );
        m.setMockMethodCallHandler(
          const MethodChannel('flutter.baseflow.com/permissions/methods'),
          (c) async => c.method == 'requestPermissions'
              ? {for (final id in c.arguments as List) id: 1}
              : null,
        );
        m.setMockMessageHandler(
          'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
          (_) async => const StandardMessageCodec().encodeMessage(<Object?>[]),
        );
        m.setMockStreamHandler(
          const EventChannel('com.dailightstudio.echomic/events'),
          MockStreamHandler.inline(
            onListen: (a, e) {
              sink = e;
            },
          ),
        );
        m.setMockStreamHandler(
          const EventChannel('com.dailightstudio.echomic/mr_import_events'),
          MockStreamHandler.inline(onListen: (a, e) {}),
        );
        m.setMockStreamHandler(
          const EventChannel('xyz.luan/audioplayers.global/events'),
          MockStreamHandler.inline(onListen: (a, e) {}),
        );
        for (final c in [
          'xyz.luan/audioplayers',
          'xyz.luan/audioplayers.global',
        ]) {
          m.setMockMethodCallHandler(MethodChannel(c), (_) async => null);
        }
        mockConsent();
        final iap = shot == 'iap';
        t.view.physicalSize =
            iap ? const Size(1320, 2868) : Size(1080, v == 'ios' ? 2267 : 1940);
        t.view.devicePixelRatio = iap ? 3 : 2.625;
        t.view.padding = iap
            ? const FakeViewPadding(top: 186, bottom: 102)
            : const FakeViewPadding(top: 120);
        addTearDown(t.view.reset);
        final key = GlobalKey();
        await t.pumpWidget(
          RepaintBoundary(key: key, child: const EchomicApp()),
        );
        await t.pump(const Duration(seconds: 1));
        Future<void> settle([int n = 10]) async {
          for (var i = 0; i < n; i++) {
            await t.pump(const Duration(milliseconds: 100));
          }
        }

        if (iap) {
          Purchases.product = ProductDetails(
            id: 'remove_ads',
            title: '프리미엄',
            description: '',
            price: '₩3,300',
            rawPrice: 3300,
            currencyCode: 'KRW',
          );
          Purchases.state.value = StoreState.ready;
          showPremiumSheet(t.element(find.byType(Scaffold).first));
        } else if (shot == 'recordings') {
          await t.tap(find.byType(IconButton).first);
          for (var i = 0; i < 40; i++) {
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
            await t.pump(const Duration(milliseconds: 50));
          }
          while (t.takeException() != null) {}
        } else if (shot == 'styles') {
          // Concert hall picked, the page scrolled so the chips and sliders lead.
          await t.tap(find.text('콘서트홀'));
          await settle();
          // The tall iOS screen has no room left to scroll the hero away: open
          // the advanced settings below the sliders (it shows no latency).
          if (v == 'ios') {
            await t.ensureVisible(find.text('고급 설정'));
            await t.tap(find.text('고급 설정'));
            await settle();
          }
          await Scrollable.ensureVisible(t.element(find.text('에코 스타일')));
        } else if (shot != 'idle') {
          await t.tap(find.text('시작').last);
          await settle();
          sink!.success({'type': 'state', 'running': true, 'recording': false});
          await settle();
          if (shot == 'recording') {
            await t.tap(find.text('녹음').last);
            await settle();
            sink!.success({'type': 'record', 'recording': true});
            await settle();
          } else {
            await t.startGesture(
              t.getCenter(find.text('오토튠').last) - const Offset(0, 30),
            );
          }
          const tune = [
            262.0,
            262.0,
            294.0,
            330.0,
            330.0,
            392.0,
            392.0,
            440.0,
            392.0,
            330.0,
          ];
          for (var i = 0; i < 100; i++) {
            if (shot == 'recording') mono = const Duration(seconds: 83);
            sink!.success({
              'type': 'level',
              'rms': 0.45 + 0.2 * (i % 3) / 3,
              'hz': tune[i ~/ 10],
            });
            await t.pump(const Duration(milliseconds: 50));
          }
        }
        await settle();
        await t.runAsync(() async {
          for (final e in find.byType(Image).evaluate()) {
            await precacheImage((e.widget as Image).image, e);
          }
        });
        await settle(3);
        fixFonts(key.currentContext!.findRenderObject()!);
        await t.pump();
        await t.runAsync(() async {
          final img = await (key.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage(pixelRatio: t.view.devicePixelRatio);
          final d = await img.toByteData(format: ui.ImageByteFormat.png);
          final out = File(
            iap
                ? 'assets/screenshots/ios_iap.png'
                : 'assets/screenshots/raw/$v/$shot.png',
          );
          out.parent.createSync(recursive: true);
          out.writeAsBytesSync(d!.buffer.asUint8List());
        });
        debugDefaultTargetPlatformOverride = null;
        await t.pumpWidget(const SizedBox());
        await t.pump(const Duration(minutes: 3));
      });
    }
  }
}
