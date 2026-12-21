import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _ump = 'plugins.flutter.io/google_mobile_ads/ump';

/// The home screen asks for ad consent on its own. With no plugin the call fails
/// after a real platform round trip and the error lands in whichever test is
/// running then (the flaky first test of a file). Call from `setUp`: consent
/// answers "cannot request ads" and every other UMP call succeeds with null.
void mockConsent() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMessageHandler(_ump, (data) async {
    final method = const StandardMessageCodec().readValue(ReadBuffer(data!));
    return const StandardMethodCodec().encodeSuccessEnvelope(
        method == 'ConsentInformation#canRequestAds' ? false : null);
  });
}

/// Call from `tearDown`.
void unmockConsent() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMessageHandler(_ump, null);
}
