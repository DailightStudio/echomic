import 'package:echomic/home_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('speaker mode caps echo feedback at kSpeakerMaxFeedback', () {
    expect(kSpeakerMaxFeedback, 0.35);
    expect(effectiveFeedback(0.55, true), 0.35);
    expect(effectiveFeedback(0.8, true), 0.35);
    expect(effectiveFeedback(0.2, true), 0.2);
  });

  test('earphone mode leaves echo feedback untouched', () {
    expect(effectiveFeedback(0.55, false), 0.55);
    expect(effectiveFeedback(0.8, false), 0.8);
  });
}
