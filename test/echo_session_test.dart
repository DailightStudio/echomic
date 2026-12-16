import 'package:echomic/audio_engine.dart';
import 'package:echomic/echo_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('route captured at start survives a route change before the stop', () {
    final t0 = DateTime(2026, 12, 16, 10);
    // Live state, as the home screen holds it.
    var liveOutput = AudioOutput.other;
    var liveAec = false;

    final session = EchoSession(t0, liveOutput, liveAec);
    liveOutput = AudioOutput.wired;
    session.captureRoute(liveOutput, liveAec);

    // Unplug: the route event lands first and moves the live state to the
    // phone speaker before the engine-stop event is handled.
    liveOutput = AudioOutput.speaker;
    liveAec = true;

    expect(session.output, AudioOutput.wired);
    expect(session.speakerAec, isFalse);
    expect(liveOutput, isNot(session.output));
    expect(session.elapsed(t0.add(const Duration(seconds: 95))),
        const Duration(seconds: 95));
  });
}
