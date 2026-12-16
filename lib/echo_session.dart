import 'audio_engine.dart';

/// One echo session. The output route and speaker-AEC mode are fixed when the
/// session starts, so every echo_stop is logged against the route it ran on.
/// The live route state (_output/_speakerAec in the home screen) can already
/// have changed when a stop event arrives: on iOS the route-change event
/// comes before the 50 ms state poll that reports the stop, so an unplug
/// would otherwise read as speaker.
class EchoSession {
  EchoSession(this.start, this.output, this.speakerAec);

  final DateTime start;
  AudioOutput output;
  bool speakerAec;

  /// Called once the route has been read after the engine started.
  void captureRoute(AudioOutput output, bool speakerAec) {
    this.output = output;
    this.speakerAec = speakerAec;
  }

  Duration elapsed(DateTime now) => now.difference(start);
}
