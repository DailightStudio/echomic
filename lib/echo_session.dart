import 'audio_engine.dart';

/// One echo session. It holds the output route and speaker-AEC mode the session
/// is running on, so every echo_stop is logged against that route.
/// The live route state (_output/_speakerAec in the home screen) can already
/// have changed when a stop event arrives: on iOS the route-change event
/// comes before the 50 ms state poll that reports the stop, so an unplug
/// would otherwise read as speaker.
class EchoSession {
  EchoSession(this.start, this.output, this.speakerAec);

  final DateTime start;
  AudioOutput output;
  bool speakerAec;

  /// Called with each polled route read (see _refreshRoute in the home
  /// screen), so a mid-session switch moves the session to the new route.
  void captureRoute(AudioOutput output, bool speakerAec) {
    this.output = output;
    this.speakerAec = speakerAec;
  }

  Duration elapsed(DateTime now) => now.difference(start);
}
