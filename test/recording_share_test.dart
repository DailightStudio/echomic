import 'package:echomic/recording_share.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('shareTarget', () {
    test('empty is none', () => expect(shareTarget(''), 'none'));
    test('unavailable sentinel', () {
      expect(shareTarget('dev.fluttercommunity.plus/share/unavailable'),
          'unavailable');
    });
    test('android component keeps package', () {
      expect(shareTarget('com.kakao.talk/com.kakao.talk.SomeActivity'),
          'com.kakao.talk');
    });
    test('ios activity type kept', () {
      expect(shareTarget('com.apple.UIKit.activity.Message'),
          'com.apple.UIKit.activity.Message');
    });
    test('truncated to 100', () {
      expect(shareTarget('a' * 150).length, 100);
      expect(shareTarget('${'b' * 150}/x'), 'b' * 100);
    });
  });

  test('shareText contains landing link', () {
    expect(shareText(), contains(kShareLanding));
  });
}
