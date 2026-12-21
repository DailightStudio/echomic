import 'package:echomic/analytics.dart';
import 'package:echomic/home_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _wakelockToggle =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';

// echo_stop must carry the route the session ran on, through the real
// HomeScreen event order (route event, delayed refresh, stop event).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const audio = MethodChannel('com.dailightstudio.echomic/audio');
  const events = EventChannel('com.dailightstudio.echomic/events');

  late Map<String, Object> nativeRoute;
  late MockStreamHandlerEventSink sink;
  late List<Map<String, Object>> stops;

  Map<String, Object> route(String output, {bool aec = false}) =>
      {'output': output, 'mode': aec ? 'speaker_aec' : 'raw'};

  setUp(() {
    SharedPreferences.setMockInitialValues({'guideShown': true});
    nativeRoute = route('other');
    stops = [];
    Analytics.logTap = (name, params) {
      if (name == 'echo_stop') stops.add(params);
    };
    messenger.setMockMethodCallHandler(audio, (call) async {
      if (call.method == 'routeInfo') return nativeRoute;
      if (call.method == 'start') return true;
      return null;
    });
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, s) {
        sink = s;
      }),
    );
    // Plugins the screen touches on start and stop. Consent is refused, so no
    // ad is ever requested.
    const std = StandardMethodCodec();
    messenger.setMockMessageHandler('plugins.flutter.io/google_mobile_ads/ump',
        (data) async {
      final method = const StandardMessageCodec().readValue(ReadBuffer(data!));
      return std.encodeSuccessEnvelope(
          method == 'ConsentInformation#canRequestAds' ? false : null);
    });
    messenger.setMockMessageHandler(_wakelockToggle,
        (_) async => const StandardMessageCodec().encodeMessage(<Object?>[]));
  });

  tearDown(() {
    Analytics.logTap = null;
    messenger.setMockMethodCallHandler(audio, null);
    messenger.setMockStreamHandler(events, null);
    messenger.setMockMessageHandler(
        'plugins.flutter.io/google_mobile_ads/ump', null);
    messenger.setMockMessageHandler(_wakelockToggle, null);
  });

  // Channel messages are delivered outside the fake-async clock, so let real
  // time pass before pumping the frame that handles them.
  Future<void> send(WidgetTester tester, Map<String, Object?> event) async {
    sink.success(event);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 10));
  }

  Future<void> openRunning(WidgetTester tester, Map<String, Object> at) async {
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pump();
    nativeRoute = at;
    await send(tester, {'type': 'state', 'running': true});
    await tester.pump(const Duration(milliseconds: 10));
    expect(find.text('끝내기'), findsWidgets);
  }

  testWidgets('wired session stopped by unplug logs wired, not the speaker '
      'the route event already moved to', (tester) async {
    await openRunning(tester, route('wired'));

    // Unplug: the route event lands before the stop event.
    nativeRoute = route('speaker', aec: true);
    await send(tester, {'type': 'route', ...nativeRoute});
    await send(tester, {'type': 'state', 'running': false, 'reason': 'unplug'});

    expect(stops, hasLength(1));
    expect(stops.single['reason'], 'unplug');
    expect(stops.single['output'], 'wired');
    expect(stops.single['mode'], 'raw');
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('speaker session switched to wired logs wired when the user '
      'stops it', (tester) async {
    await openRunning(tester, route('speaker', aec: true));

    // Plug in: route event, then the 700 ms refresh settles the session.
    nativeRoute = route('wired');
    await send(tester, {'type': 'route', ...nativeRoute});
    await tester.pump(const Duration(milliseconds: 800));

    await tester.tap(find.bySemanticsLabel('끝내기'));
    await tester.pump(const Duration(milliseconds: 10));
    await tester.pump(const Duration(seconds: 1));

    expect(stops, hasLength(1));
    expect(stops.single['reason'], 'user');
    expect(stops.single['output'], 'wired');
    expect(stops.single['mode'], 'raw');
  });

  testWidgets('an unplug route event that lands while an earlier refresh is '
      'due does not move the session to the speaker', (tester) async {
    await openRunning(tester, route('speaker', aec: true));
    nativeRoute = route('wired');
    await send(tester, {'type': 'route', ...nativeRoute});
    await tester.pump(const Duration(milliseconds: 800));

    // A new route event schedules a refresh 700 ms out. The unplug event
    // comes 650 ms later, so that refresh runs after it and reads the speaker
    // while the stop event is still on its way.
    await send(tester, {'type': 'route', ...nativeRoute});
    await tester.pump(const Duration(milliseconds: 640));
    nativeRoute = route('speaker', aec: true);
    await send(tester, {'type': 'route', ...nativeRoute});
    await tester.pump(const Duration(milliseconds: 100));
    await send(tester, {'type': 'state', 'running': false, 'reason': 'unplug'});

    expect(stops, hasLength(1));
    expect(stops.single['output'], 'wired');
    expect(stops.single['mode'], 'raw');
    await tester.pump(const Duration(seconds: 1));
  });
}
